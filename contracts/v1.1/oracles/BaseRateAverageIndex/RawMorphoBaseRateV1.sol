// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { MorphoBaseRateV1 } from "./MorphoBaseRateV1.sol";
import { ITenorRateOracle, IOracleMetadata, ICompoundedTenorQuote, ISharedRingBaseRate, IPokeable } from "../../../interfaces/External.sol";
import { ERC165 } from "@openzeppelin/contracts/utils/introspection/ERC165.sol";

/**
 * @title RawMorphoBaseRateV1
 * @notice Raw (un-bumped) view over a bound `MorphoBaseRateV1` parent. It holds no ring, no source
 *         and no `poke()` of its own: every quote reads the parent's blended, IRM-clamped per-tenor
 *         CC rate via `blendedCcForTenor(T)` (`blendedCcForTenors` for a batch) and returns it
 *         directly, skipping the exact-exponential per-tenor bump `(e^(ccBlend·T/YEAR) − 1) · YEAR / T`
 *         the parent applies. Because both sides
 *         read ONE `ccBlend(T)` and the bump is convex (`e^x − 1 ≥ x`), the compounded (fixed-side)
 *         quote can never fall below this raw (floating-side) quote — the guarantee that closes the
 *         independent-ring inversion (and the transient-liquidity amplification that rode
 *         on it).
 *
 *         Charged linearly by SwapCore as `notional · rate · T / YEAR`, the CC rate is a lower bound
 *         on the growth the Morpho borrow index realizes from the same rate path under any partition
 *         into COMMITTED accruals (each applies `taylor3(r·Δt) ≥ r·Δt` to an updated principal, so
 *         `∏(1 + taylor3(r·Δtᵢ)) − 1 ≥ Σ r·Δtᵢ = r·T`); the bumped parent quote is the matching
 *         continuous-compounding upper bound. The reference adapter projects from Morpho's last
 *         checkpoint without committing it, so two snapshots inside one uncommitted stretch are
 *         Taylor projections off the same principal; their ratio is not such a product and grows
 *         slower than `r·Δt` once the checkpoint is already old at entry (`r·(entry − lastUpdate)`
 *         large). The bound therefore assumes a reference market whose accrual is committed
 *         regularly, as ordinary interactions and liquidations do on any live market; a market that
 *         can sit uncommitted at elevated rates for long is not a suitable reference.
 *         The quote stays tenor-dependent because
 *         the mean-reversion blend `w(T)` inside `ccBlend(T)` still varies with tenor — only the final
 *         compounding transform is dropped.
 *
 *         Precondition: use as the base-rate oracle for the BUY_FLOATING side of Cumulative markets
 *         only, where the buyer RECEIVES the fixed leg — quoting the lower bound keeps the pool from
 *         paying a fixed leg the reference index cannot cover; any surplus from an actively compounding
 *         source accrues to the pool. Pair it with its `parent` on the BUY_FIXED side; `createMarket`
 *         enforces the shared ring (E615).
 *
 * @dev Operational note: only the PARENT is poked. A keeper that previously poked a standalone raw
 *      twin pokes the parent instead — one ring feeds both sides.
 */
contract RawMorphoBaseRateV1 is ERC165, ITenorRateOracle, ICompoundedTenorQuote, ISharedRingBaseRate, IPokeable {
    /// @notice The compounded `MorphoBaseRateV1` whose observation ring this view reads.
    MorphoBaseRateV1 public immutable parent;

    error ZeroAddress();

    constructor(MorphoBaseRateV1 _parent) {
        if (address(_parent) == address(0)) revert ZeroAddress();
        parent = _parent;
    }

    /// @notice Forwards a permissionless keeper poke to the shared parent ring, so a poke of THIS
    ///         oracle (e.g. from the floating market's `updateMarketRateIndex` via its wrapper) keeps
    ///         the one ring that feeds both sides fresh. Advertising `IPokeable` also makes the wrapper's
    ///         poke-forward gate accept this downstream.
    function poke() external {
        parent.poke();
    }

    function decimals() external view returns (uint8) {
        return parent.decimals();
    }

    function description() external view returns (string memory) {
        return string.concat("Raw (un-bumped) view of ", parent.description());
    }

    /// @dev The blended CC rate itself, tenor-dependent only through the mean-reversion weight w(T).
    ///      `blendedCcForTenor` rejects tenorSeconds == 0 / > MAX_TENOR_SECONDS and every stale/invalid
    ///      ring state, so the view fails closed identically to the parent's `getRateByTenor`.
    function getRateByTenor(uint256 tenorSeconds) external view returns (int256 rate, bool isValid) {
        (uint256 ccWad, bool ok) = parent.blendedCcForTenor(tenorSeconds);
        if (!ok) return (0, false);
        return (int256(ccWad), true);
    }

    /// @dev One `blendedCcForTenors` call: the parent derives spot and target once for the whole batch.
    function getRates(uint256[] calldata tenorSeconds) external view returns (int256[] memory rates, bool isValid) {
        rates = new int256[](tenorSeconds.length);
        (uint256[] memory ccWad, bool ok) = parent.blendedCcForTenors(tenorSeconds);
        if (!ok) return (rates, false);
        for (uint256 i = 0; i < tenorSeconds.length; i++) {
            rates[i] = int256(ccWad[i]);
        }
        return (rates, true);
    }

    /// @notice The quote is the parent's blended continuously compounded rate without the full-tenor
    ///         exp bump, so interim valuations accrue its fixed leg straight-line. `false` attests only
    ///         that the bump is absent, not that the quote is a simple annual rate: this view is not a
    ///         SpotRate quote.
    function isCompoundedTenorQuote() external pure returns (bool) {
        return false;
    }

    /// @notice Ring identity is the parent's address: this view and its compounded parent resolve to
    ///         the SAME ring, which is exactly what `createMarket` requires of the pair (E615).
    function baseRateRing() external view returns (address) {
        return address(parent);
    }

    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC165) returns (bool) {
        return interfaceId == type(IOracleMetadata).interfaceId
            || interfaceId == type(ITenorRateOracle).interfaceId
            || interfaceId == type(ICompoundedTenorQuote).interfaceId
            || interfaceId == type(ISharedRingBaseRate).interfaceId
            || interfaceId == type(IPokeable).interfaceId
            || super.supportsInterface(interfaceId);
    }
}
