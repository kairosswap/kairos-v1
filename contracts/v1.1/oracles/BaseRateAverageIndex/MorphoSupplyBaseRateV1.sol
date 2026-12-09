// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { MorphoBaseRateV1, IMorphoBlue, IAdaptiveCurveIrm } from "./MorphoBaseRateV1.sol";
import { ICumulativeRateOracle } from "../../../interfaces/External.sol";
import { IMorphoSupplyIndexSource } from "../cumulativeIndex/IMorphoSupplyIndexSource.sol";

/**
 * @title MorphoSupplyBaseRateV1
 * @notice Base-rate oracle for the SUPPLY leg of a single Morpho Blue market. Identical
 *         machinery to `MorphoBaseRateV1` — same observation ring, same closed-form
 *         mean-reversion blend — retargeted from the borrow rate to the supply rate. Only four
 *         things differ, and all four follow from one identity.
 *
 *         Morpho's supply rate is
 *
 *             supplyRate = borrowRate · u · (1 − fee)
 *
 *         where `u` is utilization and `fee` is the market's governance fee (minted as shares
 *         that dilute suppliers). Utilization therefore enters the supply rate TWICE: once
 *         through the IRM curve that sets `borrowRate`, and once as a direct multiplier. That
 *         is the whole reason this contract exists rather than pointing `MorphoBaseRateV1` at
 *         a supply index.
 *
 *         1. TARGET. The blend's long-end anchor is the rate the market pays at target
 *            utilization. On the borrow leg that is `rateAtTarget`; on the supply leg it is
 *            `rateAtTarget · TARGET_UTILIZATION · (1 − fee)` — about 11% below the borrow
 *            target at zero fee, and further below as the fee rises. A supply index blended
 *            toward the *borrow* target converges to a rate the supply leg never pays.
 *
 *         2. CLAMP. The parent clamps to `target · [1/C, C]`, which is exact on the borrow
 *            leg because the AdaptiveCurve bounds the curve multiplier `f(err)` to `[1/C, C]`.
 *            In supply space the envelope is different in both directions:
 *
 *                supplyRate = rateAtTarget · f(err(u)) · u · (1 − fee),   u ∈ [0, 1]
 *
 *            The maximum is at `u = 1`, where `f = C`, giving `supplyTarget · C / TARGET_UTILIZATION`
 *            — about 4.44× rather than 4×. The minimum is ZERO: as `u → 0` the direct
 *            utilization factor drives the supply rate to nothing, however the curve behaves.
 *            The inherited `target/C` floor is simply false here, and it binds hard at low
 *            utilization on short tenors, where the blend is nearly all spot: at `u = 20%` the
 *            honest 1-day blend is 0.152× target but the inherited floor lifts it to 0.25×,
 *            a 64% over-quote; at `u = 10%` it is 0.100× lifted to 0.25×, +150%.
 *
 *         3. SOURCE CHECKPOINTING. `CumulativeIndexSupplyMorpho` ratchets: it reports a
 *            committed checkpoint times growth since that checkpoint's anchor, and a consumer
 *            that records the live value without committing it first can still observe a
 *            decrease when a write-down nets the uncommitted growth away. This contract pokes
 *            its source inside its own `poke()`, before reading, so every value in the ring is
 *            a committed checkpoint. See `_beforeSourceRead`.
 *
 *         4. TENOR TRANSFORM. The supply index realizes only the share `k = u · (1 − fee)` of
 *            borrow interest, so the parent's plain bump of the supply rate does not bound it;
 *            the quote compounds the implied borrow rate instead. Derivation in
 *            `_ccToTenorRate`, share in `_legShare`.
 *
 *         Everything else is the parent's, unchanged and deliberately so: λ and C are still
 *         Morpho's own `ADJUSTMENT_SPEED` and `CURVE_STEEPNESS`, the tenor weights are the
 *         same closed form, and there are no fitted parameters in this contract either.
 *
 * @dev Pairs with `RawMorphoBaseRateV1` with no change to that contract: it composes a
 *      `MorphoBaseRateV1` and calls `blendedCcForTenor`, which dispatches virtually through
 *      the overrides below, so a Raw bound to this oracle quotes the supply CC rate as its
 *      lower bound exactly as it does for borrow. Deploy a second Raw pointed here.
 */
contract MorphoSupplyBaseRateV1 is MorphoBaseRateV1 {
    /// @notice Floor applied to the blended supply CC rate, replacing the parent's
    ///         `target/C`. The true supply floor is zero; this exists only so a zero CC rate
    ///         cannot divide by zero in `_applyTenorBump`'s `maxTenor` guard.
    /// @dev One wei, deliberately not an economic floor. `SwapFormulas.effectiveRate` floors
    ///      the rate at `MIN_RATE` for capacity and backing sizing, but settlement pays the
    ///      fixed leg straight from the stored quote, so any floor above the blend is paid out:
    ///      in a dormant market the raw BUY_FLOATING quote would collect it against a flat
    ///      supply index. At one wei the compounded quote is a couple of wei: `_ccToTenorRate`
    ///      rounds the implied borrow rate and the share-scaled result up, and the exponent
    ///      rounds to zero in between.
    uint256 public constant MIN_SUPPLY_CC_WAD = 1;

    /**
     * @param _source           Cumulative SUPPLY-index source — must be a
     *                          `CumulativeIndexSupplyMorpho` for `_marketId`, enforced by the
     *                          parent constructor via `_requiresSupplyIndexSource`.
     * @param _morpho           Morpho Blue core.
     * @param _irm              Morpho AdaptiveCurveIrm bound to `_marketId`.
     * @param _marketId         Morpho market identifier.
     * @param _twarWindowSec    Trailing window in seconds. 24h, matching the borrow ring —
     *                          Morpho's AdaptiveCurve adapts on a 24h basis and both Morpho
     *                          markets must strike the same window.
     * @param _minSpacingSec    Min seconds between ring-slot advances. 4h, matching borrow.
     * @param _seedTimestamp    Seed observation timestamp.
     * @param _seedRayIndex     Seed observation supply index (RAY). Must be on the source's
     *                          ratcheted scale — see the deploy task's seeding logic.
     * @param desc_             Human-readable description.
     */
    constructor(
        ICumulativeRateOracle _source,
        address _morpho,
        IAdaptiveCurveIrm _irm,
        bytes32 _marketId,
        uint256 _twarWindowSec,
        uint256 _minSpacingSec,
        uint64 _seedTimestamp,
        uint192 _seedRayIndex,
        string memory desc_
    )
        MorphoBaseRateV1(
            _source,
            _morpho,
            _irm,
            _marketId,
            _twarWindowSec,
            _minSpacingSec,
            _seedTimestamp,
            _seedRayIndex,
            desc_
        )
    {}

    // ============ Leg binding ============

    /// @inheritdoc MorphoBaseRateV1
    /// @dev Inverts the parent's requirement: this oracle takes the supply adapter and rejects
    ///      a borrow one, so the two contracts reject each other's sources. `pure` and literal
    ///      — see the parent constructor for why that is what makes the virtual call safe there.
    function _requiresSupplyIndexSource() internal pure override returns (bool) {
        return true;
    }

    /// @inheritdoc MorphoBaseRateV1
    /// @dev Commits the source's checkpoint before the ring records it. Without this the ring
    ///      would store a live reading carrying growth the source has not committed, and a
    ///      write-down inside the same interval would net that growth away — a decrease the
    ///      parent's high-water clamp absorbs silently, leaving the ring reading flat while
    ///      the source has genuinely moved. With it, every stored value is a committed
    ///      checkpoint, the checkpoint only ever rises, and the clamp is unreachable on this
    ///      ring rather than merely rare.
    ///
    ///      The source's `poke()` is permissionless, never reverts, and is read-invariant (it
    ///      renormalizes checkpoint and anchor by the same factor), so this cannot change what
    ///      the subsequent read returns — it only moves the value from uncommitted to
    ///      committed. Safe inside the parent's `nonReentrant` frame: the callee is the bound
    ///      immutable source, and a re-entrant call back into `poke()` hits the guard.
    ///
    ///      Also runs once from the parent's constructor, before the seed observation. That
    ///      call is not optional: the seed is the initial high-water, and `_realizedSpotCc`
    ///      fails closed — returns `isValid=false`, it does not clamp — on a live read
    ///      materially below the head. An uncommitted seed would therefore go dark on the
    ///      first write-down and STAY dark until the index regrew past it, because the poke
    ///      clamp ratchets the head up and `TooEarly` bars a ring poke for a full
    ///      `minSpacingSec` anyway. Reads only `source`, which the parent assigns before
    ///      calling this; see the parent's constructor-safety note.
    function _beforeSourceRead() internal override {
        IMorphoSupplyIndexSource(address(source)).poke();
    }

    // ============ Supply retarget ============

    /// @inheritdoc MorphoBaseRateV1
    /// @dev Scales the parent's borrow target into supply space by the identity in the
    ///      contract docstring, evaluated at target utilization:
    ///
    ///          supplyTargetCc = borrowTargetCc · TARGET_UTILIZATION · (1 − fee)
    ///
    ///      The fee is read live rather than captured at construction because Morpho
    ///      governance can change it on a live market. Hardcoding the zero-fee case would
    ///      leave the anchor 33% high at Morpho's 25% `MAX_FEE` while the realized spot rate —
    ///      which is measured from the supply index and so already carries the dilution —
    ///      stayed correct, pulling every long-tenor quote toward a rate the market does not pay.
    ///
    ///      Second `morpho.market` read of the call: the parent's `_projectRateAtTarget` has
    ///      already loaded the struct, so the account and its slots are warm. Threading the fee
    ///      out of the parent instead would mean changing two internal signatures on an
    ///      in-scope contract to save a warm read, which is not a trade worth making.
    ///
    ///      Domain safety is inherited, not re-argued: the scale factor is at most
    ///      `TARGET_UTILIZATION < 1`, so `supplyTargetCc < borrowTargetCc`, and every bound
    ///      the parent establishes on the borrow target holds a fortiori. The `fee >= WAD`
    ///      rejection is what keeps `WAD - feeWad` from underflowing and reverting this view;
    ///      the parent's contract with its callers is that it fails closed, never reverts.
    ///      Morpho caps the fee at 25%, but this contract does not rely on Morpho's parameter
    ///      bounds for domain safety — the same posture the parent takes on `rateAtTarget`.
    function _targetCc() internal view override returns (uint256 targetCcWad, bool ok) {
        (uint256 borrowTargetCcWad, bool borrowOk) = super._targetCc();
        if (!borrowOk) return (0, false);

        uint256 feeWad;
        try morpho.market(marketId) returns (IMorphoBlue.Market memory m) {
            feeWad = uint256(m.fee);
        } catch {
            return (0, false);
        }
        if (feeWad >= WAD) return (0, false);

        // borrowTargetCc ≤ MAX_EXP_INPUT_WAD / C = 22.5e18 (bounded by the parent), so the
        // numerator is ≤ 22.5e18 · 0.9e18 · 1e18 ≈ 2.0e55 — far inside uint256.
        return ((borrowTargetCcWad * TARGET_UTILIZATION_WAD * (WAD - feeWad)) / (WAD * WAD), true);
    }

    /// @inheritdoc MorphoBaseRateV1
    /// @dev `k = TARGET_UTILIZATION · (1 − fee)`. Morpho credits suppliers all borrow interest
    ///      and then mints the fee as shares, which dilutes the share ratio by exactly
    ///      `(1 − fee)`; utilization is taken at target, the level the blend anchors to.
    ///
    ///      Live utilization is deliberately NOT read. It can be moved inside the quoting
    ///      transaction (a flash-funded Morpho borrow), and this quote also prices LP
    ///      valuation, so a live share would be a lever on both. It is not needed for the
    ///      bound either: above target the target share is the conservative side, and below
    ///      target the AdaptiveCurve borrow rate sits under the target rate, so the blend's
    ///      target component already lifts the quote over what the live state can realize.
    ///
    ///      Rounds the share down, which rounds the quote up (the pool's side).
    ///
    ///      Fails closed where `_targetCc` does (unreadable market, `fee >= WAD`), and on a fee
    ///      within a few wei of `WAD` where the share rounds to zero. Failing here rather than
    ///      in the transform keeps the raw quote, which checks this flag, failing alongside.
    function _legShare() internal view override returns (uint256 shareWad, bool ok) {
        uint256 feeWad;
        try morpho.market(marketId) returns (IMorphoBlue.Market memory m) {
            feeWad = uint256(m.fee);
        } catch {
            return (0, false);
        }
        if (feeWad >= WAD) return (0, false);
        shareWad = (TARGET_UTILIZATION_WAD * (WAD - feeWad)) / WAD;
        return (shareWad, shareWad > 0);
    }

    /// @inheritdoc MorphoBaseRateV1
    /// @dev Same blend, supply envelope. Derivation is in the contract docstring; the band is
    ///
    ///          [MIN_SUPPLY_CC_WAD, targetCc · C / TARGET_UTILIZATION]
    ///
    ///      against the parent's `targetCc · [1/C, C]`.
    ///
    ///      THE CLAMP ORDER IS LOAD-BEARING and is the one place this diverges from the parent
    ///      structurally rather than numerically. The parent applies the lower bound first and
    ///      the upper second, so the upper wins if the two ever cross — which on the borrow leg
    ///      they cannot, since `target/C < target·C` for any positive target. Here they can:
    ///      the floor is an absolute constant while the ceiling is proportional to a target
    ///      that shrinks with the fee, and at the minimum target it rounds to zero once `1 − fee`
    ///      drops below ~1e-15. Applying the ceiling first and the floor second makes the FLOOR win on an
    ///      inverted band, which is the only safe direction: the parent's order would return
    ///      zero here and `_applyTenorBump` divides by the clamped rate to compute `maxTenor`,
    ///      turning a degenerate market parameter into a panic on a view that is supposed to
    ///      fail closed.
    ///
    ///      That the `fee >= WAD` guard in `_targetCc` does NOT subsume this is the point: a
    ///      fee one wei short of 100% passes that guard and still zeroes the target.
    ///
    ///      Upper-bound domain check: `targetCc · C / TARGET_UTILIZATION` expands to
    ///      `borrowTargetCc · C · (1 − fee) ≤ borrowTargetCc · C ≤ MAX_EXP_INPUT_WAD`, the
    ///      bound the parent already establishes — so the supply ceiling introduces no new
    ///      overflow surface and no new `expWad` domain risk.
    function _blendAndClamp(uint256 wWad, uint256 spotCcWad, uint256 targetCcWad)
        internal
        pure
        override
        returns (uint256)
    {
        uint256 ccBlend = (wWad * spotCcWad + (WAD - wWad) * targetCcWad) / WAD;
        uint256 upperWad = (targetCcWad * CURVE_STEEPNESS * WAD) / TARGET_UTILIZATION_WAD;
        if (ccBlend > upperWad) ccBlend = upperWad;
        if (ccBlend < MIN_SUPPLY_CC_WAD) ccBlend = MIN_SUPPLY_CC_WAD;
        return ccBlend;
    }
}
