// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/HonestLpBookBase.sol";

/// @notice The honest-LP round-trip tax ceilings of LpRoundTripTaxCeiling, at the leverage and on the geometry
///         of the Lido stETH staking-rate rows: WETH-LIDO-STETH-30D / -60D / -90D at 1.5x
///         (marketCreationRiskParams/lido-steth_launch_markets.md §3), and at 1.75x, the alternative that doc
///         leaves with the lead (§4.1). The committed ceilings are asserted at 2x (LpRoundTripTaxCeiling) and the
///         measurement battery also runs 3x (DbgHonestLpRoundTrip); both leverages here are below that, so this
///         file asserts the same two ceilings on each row: 300 bps on the dispersed steady-state book, 25 bps on
///         the calm control. They are LpRoundTripTaxCeiling's numbers, not re-derived for these rows: if a run
///         here exceeds one, that is a finding about the market, not a reason to move the ceiling.
///
///         The book and its schedule are LpRoundTripTaxCompoundUsdcBorrow's: HonestLpBookBase's steady-state
///         book (a tranche of twelve swaps per bucket window across all six netting bands, settled as they
///         mature, an LP probing mint and burn once the age mixture is full), in units of the row's bucket
///         window: seven tranches, probes 2/15 and 10/15 of the way through the seventh window, an eighth
///         tranche, a probe 10/15 through the eighth window. The notional per swap grows as the term shrinks,
///         so every row's book locks the LP collateral the 90-day book locks. At 1.5x the rows have the
///         Compound rows' leverage and geometry, so those six runs repeat that file's on purpose: what this
///         file adds is the 1.75x runs and `test_rows_matchProdMarketsConfig`, which ties the runs to the Lido
///         rows as they are typed.
///
///         Taken from the row: the leverage, the term with its bucket interval, the bucket count, and the
///         Cumulative convention (the base's default). NOT the row's, and so not shown here: the token (the
///         base's 6-decimal mock, where the market's is WETH at 18 decimals), fixed rates spread from 1.5% to
///         18.5% around a 5% floating rate (the staking rate is near 2.4% and its quotes sit within a few tenths
///         of a percent of each other, nearer the calm control than the dispersed book), the fee curve, the
///         liquidation incentive, no risk premium, mock oracles.
contract LpRoundTripTaxLidoSteth is HonestLpBookBase {
    uint256 internal constant DISPERSED_CEILING_BPS = 300;
    uint256 internal constant CALM_CEILING_BPS = 25;
    /// @dev LpRoundTripTaxCeiling's sizes: per-swap notional at the 90-day term, and the pool.
    uint256 internal constant NOTIONAL_AT_90D = 40_000e6;
    uint256 internal constant LP_SUPPLY = 60_000e6;

    // LIDO_STETH_30D / 60D / 90D_PARAMS in tasks/prodMarkets.config.ts (the row lands in feat/lido-steth-row;
    // `test_rows_matchProdMarketsConfig` compares once it is in the tree).
    uint256 internal constant ROW_COUNT = 3;
    uint32 internal constant ROW_NUM_BUCKETS = 8;
    string private constant ROW_CONFIG = "tasks/prodMarkets.config.ts";

    uint64 internal constant ROW_LEVERAGE = 1.5e18;
    string private constant ROW_LEVERAGE_LITERAL = '"1.5"';
    /// @dev Not a row value: the launch doc's alternative ladder.
    uint64 internal constant ALTERNATIVE_LEVERAGE = 1.75e18;

    function _rowTerm(uint256 i) internal pure returns (uint32) {
        return [uint32(30 days), 60 days, 90 days][i];
    }

    function _rowBucketInterval(uint256 i) internal pure returns (uint32) {
        return [uint32(5 days), 10 days, 15 days][i];
    }

    function _rowLabel(uint256 i) internal pure returns (string memory) {
        return ["30D", "60D", "90D"][i];
    }

    function _assertSteadySpreads(uint256 row, uint64 leverage, bool dispersed, uint256 capBps) internal {
        term = _rowTerm(row);
        bucketInterval = _rowBucketInterval(row);
        numBuckets = ROW_NUM_BUCKETS;
        notionalAmt = (NOTIONAL_AT_90D * TERM) / term;
        lpSupply = LP_SUPPLY;
        _seed(leverage);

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
                string.concat(
                    _rowLabel(row),
                    leverage == ROW_LEVERAGE ? " 1.5x" : " 1.75x",
                    dispersed ? " dispersed" : " calm",
                    " spread (bps of fair)"
                ),
                spreadBps
            );
            assertLe(spreadBps, capBps, "honest-LP round-trip spread exceeds ceiling at the row's leverage");
        }
    }

    function test_steadyState_dispersed_spreadCeiling_30d() public {
        _assertSteadySpreads(0, ROW_LEVERAGE, true, DISPERSED_CEILING_BPS);
    }

    function test_steadyState_dispersed_spreadCeiling_60d() public {
        _assertSteadySpreads(1, ROW_LEVERAGE, true, DISPERSED_CEILING_BPS);
    }

    function test_steadyState_dispersed_spreadCeiling_90d() public {
        _assertSteadySpreads(2, ROW_LEVERAGE, true, DISPERSED_CEILING_BPS);
    }

    function test_steadyState_calmControl_spreadCeiling_30d() public {
        _assertSteadySpreads(0, ROW_LEVERAGE, false, CALM_CEILING_BPS);
    }

    function test_steadyState_calmControl_spreadCeiling_60d() public {
        _assertSteadySpreads(1, ROW_LEVERAGE, false, CALM_CEILING_BPS);
    }

    function test_steadyState_calmControl_spreadCeiling_90d() public {
        _assertSteadySpreads(2, ROW_LEVERAGE, false, CALM_CEILING_BPS);
    }

    function test_steadyState_dispersed_spreadCeiling_30d_alternative175x() public {
        _assertSteadySpreads(0, ALTERNATIVE_LEVERAGE, true, DISPERSED_CEILING_BPS);
    }

    function test_steadyState_dispersed_spreadCeiling_60d_alternative175x() public {
        _assertSteadySpreads(1, ALTERNATIVE_LEVERAGE, true, DISPERSED_CEILING_BPS);
    }

    function test_steadyState_dispersed_spreadCeiling_90d_alternative175x() public {
        _assertSteadySpreads(2, ALTERNATIVE_LEVERAGE, true, DISPERSED_CEILING_BPS);
    }

    function test_steadyState_calmControl_spreadCeiling_30d_alternative175x() public {
        _assertSteadySpreads(0, ALTERNATIVE_LEVERAGE, false, CALM_CEILING_BPS);
    }

    function test_steadyState_calmControl_spreadCeiling_60d_alternative175x() public {
        _assertSteadySpreads(1, ALTERNATIVE_LEVERAGE, false, CALM_CEILING_BPS);
    }

    function test_steadyState_calmControl_spreadCeiling_90d_alternative175x() public {
        _assertSteadySpreads(2, ALTERNATIVE_LEVERAGE, false, CALM_CEILING_BPS);
    }

    /// @notice The leverage, term, bucket interval and bucket count above are the ones the rows carry. Skipped
    ///         until tasks/prodMarkets.config.ts has the LIDO_STETH_<T>D_PARAMS consts (the row workstream).
    ///         Each const must state these four fields itself (the launch doc writes all three sets out in
    ///         full): a spread that hides one fails here, which is the prompt to update this file.
    function test_rows_matchProdMarketsConfig() public {
        string memory path = string.concat(vm.projectRoot(), "/", ROW_CONFIG);
        if (!vm.exists(path)) {
            vm.skip(true, "tasks/prodMarkets.config.ts is not in this tree");
            return;
        }
        string memory config = vm.readFile(path);
        if (!vm.contains(config, "export const LIDO_STETH_30D_PARAMS: MarketRiskParams = {")) {
            vm.skip(true, "tasks/prodMarkets.config.ts has no LIDO_STETH_<T>D_PARAMS in this checkout");
            return;
        }
        for (uint256 i; i < ROW_COUNT; i++) {
            string memory name = string.concat("LIDO_STETH_", _rowLabel(i), "_PARAMS");
            string[] memory parts = vm.split(config, string.concat("export const ", name, ": MarketRiskParams = {"));
            assertEq(parts.length, 2, string.concat(name, " is not declared exactly once"));
            string memory body = vm.split(parts[1], "\n};")[0];
            _assertHas(body, name, string.concat("leverageMultiplier: ", ROW_LEVERAGE_LITERAL, ","));
            _assertHas(body, name, string.concat("swapTerm: ", vm.toString(uint256(_rowTerm(i)) / 1 days), " * DAYS,"));
            _assertHas(
                body,
                name,
                string.concat("bucketInterval: ", vm.toString(uint256(_rowBucketInterval(i)) / 1 days), " * DAYS,")
            );
            _assertHas(body, name, string.concat("numBuckets: ", vm.toString(uint256(ROW_NUM_BUCKETS)), ","));
        }
    }

    function _assertHas(string memory body, string memory name, string memory text) private pure {
        assertTrue(vm.contains(body, text), string.concat(name, " lacks: ", text));
    }
}
