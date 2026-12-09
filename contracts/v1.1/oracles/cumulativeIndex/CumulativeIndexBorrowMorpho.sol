// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { AbstractCumulativeIndexMorpho, Market, MarketParams, IIrm } from "./AbstractCumulativeIndexMorpho.sol";

/// @title CumulativeIndexBorrowMorpho
/// @notice Adapter that exposes Morpho Blue's borrow share exchange rate as a cumulative oracle.
///         The ratio totalBorrowAssets / totalBorrowShares naturally grows as interest accrues,
///         making it a cumulative borrow index.
/// @dev Projects the index forward using Morpho's own interest formula (3-term Taylor series)
///      when stale. If the projection cannot be computed (IRM or params call reverts), reports
///      isValid=false so settlement-critical callers reject the data rather than silently
///      using a stale share ratio.
///
///      Known limitation: Morpho rounds borrow-share minting up and repay-share burning down.
///      This asymmetric rounding can cause the share-price index to decrease by sub-wei amounts
///      per operation, even when the borrow rate is non-negative. Over 1 year of hourly
///      borrow/repay churn, measured drift is ~0.000000094% — negligible for swap settlement.
///      This approach is still more accurate than a SpotCompoundRate alternative, which
///      introduces sampling error that scales with update frequency and rate volatility.
///
///      Exposure floors: the borrow-side ratio is not a lifetime accumulator —
///      a fully repaid borrow side resets it to the virtual-offset baseline, and dust-level
///      totals make it sensitive to per-operation rounding residue. Readings where the raw
///      borrow side sits below the configured minAssets/minShares therefore report
///      isValid=false (see AbstractCumulativeIndexMorpho.minAssets).
contract CumulativeIndexBorrowMorpho is AbstractCumulativeIndexMorpho {
    constructor(
        address _morpho,
        bytes32 _marketId,
        uint256 _minAssets,
        uint256 _minShares,
        string memory description_
    ) AbstractCumulativeIndexMorpho(_morpho, _marketId, _minAssets, _minShares, description_) {}

    function getCumulativeIndex() external view returns (uint256 cumulativeIndex, bool isValid) {
        try morpho.market(marketId) returns (Market memory m) {
            if (m.lastUpdate == 0) return (0, false); // non-existent market

            uint256 borrowAssets = uint256(m.totalBorrowAssets);
            uint256 borrowShares = uint256(m.totalBorrowShares);

            // Below-floor borrow side: the share ratio is virtual-offset/dust-dominated and
            // no longer measures interest accrual — fail closed (epoch boundary, not data).
            if (_belowExposureFloor(borrowAssets, borrowShares)) return (0, false);

            // Project forward if stale. If projection fails, surface that to the caller
            // — do NOT return a stale share ratio with isValid=true.
            uint256 elapsed = block.timestamp - uint256(m.lastUpdate);
            if (elapsed > 0 && borrowAssets > 0) {
                bool ok;
                (borrowAssets, ok) = _tryProject(borrowAssets, m, elapsed);
                if (!ok) return (0, false);
            }

            // Borrow exchange rate: value of one share in assets, scaled by 1e27.
            // Starts at ~1e21 due to Morpho's VIRTUAL_SHARES (1e6). This does not affect
            // RateIndexLib correctness — rate derivation uses index ratios, so scale cancels.
            uint256 index = (borrowAssets + VIRTUAL_ASSETS) * 1e27
                / (borrowShares + VIRTUAL_SHARES);
            return (index, index > 0);
        } catch {
            return (0, false);
        }
    }

    /// @dev Attempts to project totalBorrowAssets forward using the IRM rate + Taylor series.
    ///      Returns (projected, true) on success.
    ///      Returns (borrowAssets, true) when params.irm == address(0) — no IRM means no
    ///      accrual, so the unprojected value is the current value (genuinely valid).
    ///      Returns (0, false) when idToMarketParams or borrowRateView reverts — the current
    ///      index is unknowable and callers must treat the reading as invalid.
    function _tryProject(
        uint256 borrowAssets,
        Market memory m,
        uint256 elapsed
    ) private view returns (uint256, bool) {
        try morpho.idToMarketParams(marketId) returns (MarketParams memory params) {
            if (params.irm == address(0)) return (borrowAssets, true);
            try IIrm(params.irm).borrowRateView(params, m) returns (uint256 rate) {
                // Replicate Morpho's _accrueInterest: interest = assets * wTaylorCompounded(rate * elapsed)
                uint256 interest = borrowAssets * _wTaylorCompounded(rate * elapsed) / WAD;
                return (borrowAssets + interest, true);
            } catch {
                return (0, false); // IRM failed — projection unknowable
            }
        } catch {
            return (0, false); // idToMarketParams failed — projection unknowable
        }
    }
}
