// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IPokeable } from "../../../interfaces/External.sol";
import { IMorphoSupplyIndexSource } from "./IMorphoSupplyIndexSource.sol";
import { AbstractCumulativeIndexMorpho, Market, MarketParams, IIrm } from "./AbstractCumulativeIndexMorpho.sol";

/// @title CumulativeIndexSupplyMorpho
/// @notice Adapter that exposes Morpho Blue's supply-side interest accrual as a cumulative
///         oracle. The ratio totalSupplyAssets / totalSupplyShares grows as interest accrues,
///         but it is a TOTAL-RETURN measure: bad-debt socialization reduces totalSupplyAssets
///         while totalSupplyShares stay outstanding, so the raw ratio also carries principal
///         losses. This adapter reports the interest component only.
/// @dev Construction: the index is a checkpoint (`committedIndex`) times the live growth of
///      the share ratio since its anchor (`refRatio`) — never the raw ratio level:
///
///          index = refRatio < ratio ? committedIndex * ratio / refRatio : committedIndex
///
///      `poke()` crystallizes that live value into the checkpoint and re-anchors. On a
///      material ratio decrease it re-anchors WITHOUT lowering the checkpoint, so the loss
///      leaves the index and the next interval measures true growth against the post-loss
///      ratio. Before the first poke the checkpoint is unseeded and the adapter reports the
///      raw ratio; `createMarket` pokes every oracle slot, so no market ever opens against an
///      unseeded reading.
///
///      Monotonicity is ACROSS POKES, not across arbitrary reads. Between pokes the reported
///      index includes growth the checkpoint has not yet absorbed, and a write-down nets that
///      uncommitted growth away — so a consumer that recorded a live value WITHOUT
///      checkpointing the source first can still observe a decrease, bounded by one poke
///      interval of interest. Both `RateIndexLib.update()` and `IndexBaseRateV1.poke()` record
///      without checkpointing and are therefore exposed. Poke the source before recording its
///      value. `MorphoSupplyBaseRateV1` does exactly that — it pokes this adapter before every
///      read of it, in its own `poke()` and once in its constructor before the seed — so every
///      value in its ring, the seed included, is a committed checkpoint and its high-water
///      clamp is unreachable rather than merely rare. Regression coverage:
///      `test_review_*` in `test-foundry/v1.1/MorphoSupplyRatchet.t.sol`; cadence sizing in
///      `docs/morpho-supply-oracle.md`.
///
///      Semantics: an interest-rate swap references the interest rate, not total return.
///      Morpho's supply rate is `borrowRate * utilization * (1 - fee)`; a write-down moves
///      the rate by a fraction of a basis point while moving principal by percent, so
///      excluding the loss keeps the reported rate accurate rather than approximating it.
///      Credit losses are not transferable through this oracle and are not priced by the
///      swap. Downstream, the raw share ratio remains available via `liveShareRatio()` for
///      monitoring and reconciliation.
///
///      Cost of the ratchet: interest accruing inside the single poke interval that contains a
///      write-down is netted against the loss and not recorded. Nothing is discarded absent a
///      material loss — only the re-anchor branch drops growth, and it needs a fall past
///      `REBASE_TOLERANCE_WAD`. Un-poked, the index holds at its last checkpoint: flat, never
///      below it.
///
///      A supply stack points BOTH legs here — the reference slot reads this adapter directly,
///      the base-rate slot reads it through `MorphoSupplyBaseRateV1`'s TWAR — so the discarded
///      interval reaches the floating leg and the fixed quote alike, in proportion to
///      (poke interval / TWAR window). On the fixed leg the effect is further damped: that
///      oracle blends the trailing average toward the IRM target, so a discarded interval only
///      moves the quote by the tenor's spot weight. Sizing the cadence against tenor, and the
///      keeper that shortens the discard, are in `docs/morpho-supply-oracle.md`.
///
///      Read-invariance (`IPokeable`): `poke()` renormalizes `committedIndex` and `refRatio`
///      by the same factor, so `committedIndex / refRatio` — and therefore the reported index
///      — is unchanged at the poke. `_computeIndex()` is the single source of both the read
///      and the committed value; `poke()` ASSIGNS what the view computes rather than
///      recomputing it, which is what makes the pre/post reads bit-identical. `poke()` must
///      never advance Morpho's own accrual (`accrueInterest`): that would move the live ratio
///      inside the poke and step the read.
///
///      Rounding direction: ordinary Morpho supply-side rounding is supplier-favorable.
///      `supply()` mints shares rounded down, `withdraw()` burns shares rounded up / returns
///      assets rounded down, and the residue stays in totalSupplyAssets for the remaining
///      suppliers. Deposit/withdraw churn therefore biases the ratio upward, not downward —
///      this index does not accumulate the downward share-math drift the borrow index does.
///      Sub-`REBASE_TOLERANCE_WAD` decreases (forward-projection residue against the ratio
///      Morpho realises on its next accrual) are treated as rounding: the anchor is held, so
///      repeated pokes cannot walk it down and manufacture growth.
///
///      Exposure floors: readings below minAssets/minShares report isValid=false and leave the
///      checkpoint untouched. They guard the dust window, where supplier-favorable rounding can
///      jerk the ratio upward with no interest accrued; the ratchet does not blunt such a jerk.
///      Known limitation: after a full unwind, fresh supply restarts Morpho's share price at
///      baseline × (residual assets + 1), which reads as growth. Reference only Morpho markets
///      deep enough that a full unwind is implausible.
contract CumulativeIndexSupplyMorpho is AbstractCumulativeIndexMorpho, IPokeable, IMorphoSupplyIndexSource {
    /// @notice Relative decrease below which a ratio move is treated as rounding, not loss.
    /// @dev 1e-6, matching `IndexBaseRateV1.ROLLBACK_TOLERANCE_WAD`.
    uint256 public constant REBASE_TOLERANCE_WAD = 1e12;

    /// @notice Crystallized index level. Only ever moves up.
    uint256 public committedIndex;

    /// @notice Share ratio the checkpoint was taken at. Growth is measured from here.
    /// @dev Zero means unseeded: the adapter reports the raw ratio and the ratchet is
    ///      dormant. The first `poke()` that reads a valid non-zero ratio seeds both fields
    ///      at that ratio, which leaves the reported index unchanged (see `poke`).
    ///      Seeding is deferred rather than done in the constructor so deployment never
    ///      depends on the market being readable at that instant; `createMarket` pokes every
    ///      oracle slot, so an adapter is seeded no later than the first market using it.
    uint256 public refRatio;

    /// @notice A poke seeded the checkpoint, or rolled live growth into it and re-anchored.
    event IndexCommitted(uint256 committedIndex, uint256 refRatio);

    /// @notice A poke saw a material ratio decrease: the checkpoint held and the anchor moved
    ///         down to the post-loss ratio, so the loss is excluded from the index.
    event SupplyLossAbsorbed(uint256 committedIndex, uint256 previousRefRatio, uint256 newRefRatio);

    constructor(
        address _morpho,
        bytes32 _marketId,
        uint256 _minAssets,
        uint256 _minShares,
        string memory description_
    ) AbstractCumulativeIndexMorpho(_morpho, _marketId, _minAssets, _minShares, description_) {}

    /// @dev Adds `IPokeable` and `IMorphoSupplyIndexSource` to the interfaces the base already
    ///      advertises. `OraclePokeLib` probes the former live, once per spacing window, so
    ///      the hot path picks the ratchet up within one window of the advertisement going
    ///      live. The latter is probed once at base-rate-oracle construction: it is a TYPE
    ///      marker (this is the supply leg), not a capability marker, and it is what keeps a
    ///      supply source out of `MorphoBaseRateV1` now that ratcheting has removed the
    ///      rollbacks its high-water guard used to detect. See `IMorphoSupplyIndexSource`.
    function supportsInterface(bytes4 interfaceId) public view override returns (bool) {
        return interfaceId == type(IPokeable).interfaceId
            || interfaceId == type(IMorphoSupplyIndexSource).interfaceId
            || super.supportsInterface(interfaceId);
    }

    /// @notice Live index: the checkpoint times growth of the share ratio since its anchor —
    ///         the exact value `poke()` would crystallize now.
    /// @dev Never zero on a valid read. Once seeded the checkpoint is a positive lower bound
    ///      and the growth branch only multiplies by a factor above one, so a ratio collapse
    ///      holds the checkpoint rather than being reported as the level. Before seeding the
    ///      raw ratio is reported and can truncate to zero, which `_computeIndex` floors at 1
    ///      (M-79) exactly as the pre-ratchet adapter did.
    function getCumulativeIndex() external view returns (uint256 cumulativeIndex, bool isValid) {
        return _computeIndex();
    }

    /// @notice Value-continuous re-anchor: rolls live growth into the checkpoint, or on a
    ///         material decrease holds the checkpoint and re-anchors to the post-loss ratio.
    /// @dev Never reverts and never changes the reported index (see read-invariance above).
    ///      An invalid or zero ratio leaves all state untouched — a below-floor or unreadable
    ///      side is an epoch boundary, not a measurement, and re-anchoring to it would
    ///      division-by-zero the next growth read.
    ///
    ///      Deliberately UNTHROTTLED. `Admin.pokeMinSpacingSec` gates `OraclePokeLib`'s
    ///      opportunistic pokes, not direct calls, which is what lets a keeper checkpoint on
    ///      demand; `OraclePokeLib` already dedups per block, so no gate is needed here.
    ///      Adding a spacing check would silently cap every caller at the protocol cadence.
    function poke() external override(IPokeable, IMorphoSupplyIndexSource) {
        (uint256 ratio, bool ok) = _liveRatio();
        if (!ok || ratio == 0) return;

        uint256 ref = refRatio;
        if (ref == 0) {
            // Seed. The unseeded read was the raw ratio, and a checkpoint anchored at its own
            // ratio reports that same ratio — so this is value-continuous like every other poke.
            committedIndex = ratio;
            refRatio = ratio;
            emit IndexCommitted(ratio, ratio);
        } else if (ratio > ref) {
            uint256 committed = Math.mulDiv(committedIndex, ratio, ref);
            committedIndex = committed;
            refRatio = ratio;
            emit IndexCommitted(committed, ratio);
        } else if (ref - ratio > Math.mulDiv(ref, REBASE_TOLERANCE_WAD, WAD)) {
            refRatio = ratio;
            emit SupplyLossAbsorbed(committedIndex, ref, ratio);
        }
        // Otherwise the move is rounding-scale or nil: hold both, so the anchor cannot be
        // walked down a wei at a time.
    }

    /// @notice Raw Morpho supply share ratio (RAY), projection included — the total-return
    ///         measure this adapter strips losses out of. Monitoring only; not the index.
    function liveShareRatio() external view returns (uint256 ratio, bool isValid) {
        return _liveRatio();
    }

    /// @dev Single source of truth for both the read and the value `poke()` commits.
    function _computeIndex() private view returns (uint256, bool) {
        (uint256 ratio, bool ok) = _liveRatio();
        if (!ok) return (0, false);
        uint256 ref = refRatio;
        if (ref == 0) {
            // Unseeded: report the raw ratio. Severe bad-debt socialization can strand
            // above-floor dust assets against enough shares to truncate the quotient to zero;
            // that is a live reading of an existing market, so floor it at 1 with isValid=true
            // rather than freezing every settlement-critical path on E606 (M-79). Once seeded,
            // the checkpoint is a positive lower bound and this floor is unreachable.
            return (ratio > 0 ? ratio : 1, true);
        }
        uint256 committed = committedIndex;
        if (ratio > ref) return (Math.mulDiv(committed, ratio, ref), true);
        return (committed, true);
    }

    /// @dev Current supply share ratio in RAY, projected forward when Morpho is stale.
    ///      Returns ok=false for a non-existent market, a below-floor supply side, or a
    ///      projection that cannot be computed — never a stale or dust-dominated ratio.
    function _liveRatio() private view returns (uint256, bool) {
        try morpho.market(marketId) returns (Market memory m) {
            if (m.lastUpdate == 0) return (0, false); // non-existent market

            uint256 supplyAssets = uint256(m.totalSupplyAssets);
            uint256 supplyShares = uint256(m.totalSupplyShares);

            // Below-floor supply side: the ratio is virtual-offset/dust-dominated and no
            // longer measures interest accrual — fail closed (epoch boundary, not data).
            if (_belowExposureFloor(supplyAssets, supplyShares)) return (0, false);

            // Project forward if stale — interest derives from borrow assets. If projection
            // fails, surface that to the caller; do NOT fall back to a stale ratio.
            uint256 elapsed = block.timestamp - uint256(m.lastUpdate);
            if (elapsed > 0 && uint256(m.totalBorrowAssets) > 0) {
                bool ok;
                (supplyAssets, supplyShares, ok) = _tryProject(supplyAssets, supplyShares, m, elapsed);
                if (!ok) return (0, false);
            }

            // Value of one share in assets, scaled by 1e27. Starts at ~1e21 because of
            // Morpho's VIRTUAL_SHARES (1e6); scale cancels in RateIndexLib's ratio math.
            return ((supplyAssets + VIRTUAL_ASSETS) * 1e27 / (supplyShares + VIRTUAL_SHARES), true);
        } catch {
            return (0, false);
        }
    }

    /// @dev Projects the supply side forward using Morpho's _accrueInterest logic:
    ///      1. Compute interest from borrow assets via Taylor series
    ///      2. Add all interest to supply assets
    ///      3. If fee > 0, compute protocol fee shares that dilute supply shareholders
    ///      Returns (projectedSupplyAssets, projectedSupplyShares, true) on success.
    ///      Returns (supplyAssets, supplyShares, true) when params.irm == address(0) — no
    ///      IRM means no accrual, so the unprojected values are the current values.
    ///      Returns (0, 0, false) when idToMarketParams or borrowRateView reverts — the
    ///      current ratio is unknowable and callers must treat the reading as invalid.
    function _tryProject(
        uint256 supplyAssets,
        uint256 supplyShares,
        Market memory m,
        uint256 elapsed
    ) private view returns (uint256, uint256, bool) {
        try morpho.idToMarketParams(marketId) returns (MarketParams memory params) {
            if (params.irm == address(0)) return (supplyAssets, supplyShares, true);
            try IIrm(params.irm).borrowRateView(params, m) returns (uint256 rate) {
                // Step 1: Compute interest (same formula as borrow adapter)
                uint256 interest = uint256(m.totalBorrowAssets) * _wTaylorCompounded(rate * elapsed) / WAD;

                // Step 2: All interest accrues to supply assets
                supplyAssets += interest;

                // Step 3: Fee dilution — protocol mints fee shares, diluting supply shareholders
                uint256 fee = uint256(m.fee);
                if (fee > 0 && interest > 0) {
                    uint256 feeAmount = interest * fee / WAD;
                    // Morpho's toSharesDown: feeAmount * (totalShares + VIRTUAL_SHARES) / (totalAssets - feeAmount + VIRTUAL_ASSETS)
                    // supplyAssets already includes interest, so denominator = supplyAssets - feeAmount + VIRTUAL_ASSETS
                    uint256 feeShares = feeAmount * (supplyShares + VIRTUAL_SHARES)
                        / (supplyAssets - feeAmount + VIRTUAL_ASSETS);
                    supplyShares += feeShares;
                }

                return (supplyAssets, supplyShares, true);
            } catch {
                return (0, 0, false); // IRM failed — projection unknowable
            }
        } catch {
            return (0, 0, false); // idToMarketParams failed — projection unknowable
        }
    }
}
