// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/HonestLpBookBase.sol";
import { CompoundUsdcBorrowRows } from "./base/CompoundUsdcBorrowRows.sol";

/// @notice The honest-LP round-trip tax ceilings of LpRoundTripTaxCeiling, at the Compound V3 USDC borrow rows'
///         leverage and on each row's geometry. Those rows run at 1.5x (USDC-COMPOUND-V3-30D / 60D / 90D), below
///         the 2x the committed ceilings are asserted at and the 3x the measurement battery also runs
///         (DbgHonestLpRoundTrip), so this file asserts the same two ceilings there: 300 bps on the dispersed
///         steady-state book, 25 bps on the calm control. They are LpRoundTripTaxCeiling's numbers, not
///         re-derived for 1.5x: if a run here exceeds one, that is a finding about the market, not a reason to
///         move the ceiling.
///
///         The book is HonestLpBookBase's steady-state one (a tranche of twelve swaps per bucket window across
///         all six netting bands, settled as they mature, an LP probing mint and burn once the age mixture is
///         full), with three things taken from the row (base/CompoundUsdcBorrowRows.sol): the leverage, the
///         term with its bucket interval, and the bucket count. Its schedule is LpRoundTripTaxCeiling's in units
///         of the bucket window: seven tranches, probes 2/15 and 10/15 of the way through the seventh window, an
///         eighth tranche, a probe 10/15 through the eighth window. At 90 days that is days 92, 100 and 115.
///         The notional per swap grows as the term shrinks, so every row's book locks the LP collateral the
///         90-day book locks and is taxed on the same footing: left at the 90-day notional, a 30-day book would
///         lock a third of it and clear the ceilings by size alone.
///
///         What stays the standard book's, and is not the row's: fixed rates spread from 1.5% to 18.5% around a
///         5% floating rate, the fee curve, the liquidation incentive, no risk premium, mock oracles. Compound's
///         own quotes sit much closer together than that, nearer the calm control than the dispersed book.
contract LpRoundTripTaxCompoundUsdcBorrow is HonestLpBookBase, CompoundUsdcBorrowRows {
    uint256 internal constant DISPERSED_CEILING_BPS = 300;
    uint256 internal constant CALM_CEILING_BPS = 25;
    /// @dev LpRoundTripTaxCeiling's sizes: per-swap notional at the 90-day term, and the pool.
    uint256 internal constant NOTIONAL_AT_90D = 40_000e6;
    uint256 internal constant LP_SUPPLY = 60_000e6;

    function _assertSteadySpreads(uint256 row, bool dispersed, uint256 capBps) internal {
        term = _rowTerm(row);
        bucketInterval = _rowBucketInterval(row);
        numBuckets = ROW_NUM_BUCKETS;
        notionalAmt = (NOTIONAL_AT_90D * TERM) / term;
        lpSupply = LP_SUPPLY;
        _seed(ROW_LEVERAGE);

        uint256 window = bucketInterval;
        assertEq(6 * window, term, "the schedule below assumes six bucket windows to the term");
        for (uint256 k = 0; k <= 6; k++) _buyTranche(SETUP + k * window, dispersed);
        uint256[3] memory probes = [
            6 * window + (2 * window) / 15,
            6 * window + (10 * window) / 15,
            7 * window + (10 * window) / 15
        ];
        for (uint256 i = 0; i < probes.length; i++) {
            if (i == 2) _buyTranche(SETUP + 7 * window, dispersed);
            (uint256 mintP, uint256 fairP, uint256 burnP) = _probeAtOffset(probes[i]);
            assertGe(mintP, burnP, "mint below burn: ordering violated");
            uint256 spreadBps = ((mintP - burnP) * 10_000) / fairP;
            emit log_named_uint(
                string.concat(_rowLabel(row), dispersed ? " dispersed" : " calm", " spread (bps of fair)"),
                spreadBps
            );
            assertLe(spreadBps, capBps, "honest-LP round-trip spread exceeds ceiling at the row's leverage");
        }
    }

    function test_steadyState_dispersed_spreadCeiling_30d() public {
        _assertSteadySpreads(0, true, DISPERSED_CEILING_BPS);
    }

    function test_steadyState_dispersed_spreadCeiling_60d() public {
        _assertSteadySpreads(1, true, DISPERSED_CEILING_BPS);
    }

    function test_steadyState_dispersed_spreadCeiling_90d() public {
        _assertSteadySpreads(2, true, DISPERSED_CEILING_BPS);
    }

    function test_steadyState_calmControl_spreadCeiling_30d() public {
        _assertSteadySpreads(0, false, CALM_CEILING_BPS);
    }

    function test_steadyState_calmControl_spreadCeiling_60d() public {
        _assertSteadySpreads(1, false, CALM_CEILING_BPS);
    }

    function test_steadyState_calmControl_spreadCeiling_90d() public {
        _assertSteadySpreads(2, false, CALM_CEILING_BPS);
    }
}
