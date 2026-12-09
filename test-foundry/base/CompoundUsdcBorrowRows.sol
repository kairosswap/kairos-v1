// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";

/**
 * @notice The parameters of the three Compound V3 USDC borrow rows (USDC-COMPOUND-V3-30D / 60D / 90D), for the
 *         Foundry suites that create those markets or model them: the launch sequence
 *         (v1.1/CompoundUsdcBorrowFork.t.sol, v1.1/CompoundUsdcBorrowLaunchMocked.t.sol: under v1.1/ because
 *         they import the Compound index adapter, which is outside the audit snapshot) and the LP round-trip
 *         tax ceilings (LpRoundTripTaxCompoundUsdcBorrow.t.sol).
 *
 *         The rows live in tasks/prodMarkets.config.ts (COMPOUND_V3_USDC_BORROW_30D / 60D / 90D_PARAMS), which
 *         Solidity cannot import. So the values are written once more here, and
 *         `test_rows_matchProdMarketsConfig` reads the config file and fails when the two differ: a suite that
 *         inherits this contract cannot keep testing a row that has since changed. Market parameters are
 *         immutable after creation, so a failure there means the launch is no longer the one these suites
 *         rehearsed: update the values below, rerun the suites, and rerun the fork suite against mainnet.
 *
 *         Every name carries the ROW prefix: the suites inherit other fixtures with constants of their own.
 */
abstract contract CompoundUsdcBorrowRows is Test {
    uint256 internal constant ROW_COUNT = 3;

    // COMPOUND_V3_USDC_BORROW_30D_PARAMS. The 60D and 90D sets spread it and change only the term and the
    // bucket interval (`_rowTerm`, `_rowBucketInterval`).
    uint64 internal constant ROW_LEVERAGE = 1.5e18;
    uint32 internal constant ROW_NUM_BUCKETS = 8;
    uint256 internal constant ROW_UTIL_FEE_SLOPE = 0.01e18;
    uint256 internal constant ROW_KINK_UTILIZATION = 0.85e18;
    uint256 internal constant ROW_MAX_KINK_FEE = 0.3e18;
    bool internal constant ROW_EARLY_EXIT_ALLOWED = true;
    uint256 internal constant ROW_EARLY_EXIT_FEE = 0.25e18;
    uint256 internal constant ROW_LIQUIDATION_INCENTIVE = 0.02e18;
    bool internal constant ROW_LP_WHITELIST_ENABLED = false;
    uint88 internal constant ROW_MIN_COLLATERAL = 5e6; // 5 USDC
    uint64 internal constant ROW_BUY_RATE_LIMIT = 0.2e18;
    bool internal constant ROW_CAP_EARLY_EXIT_GAIN = true;

    /// @dev The stack id the rows' oracle names end in: `deploy-index-base-rate --id`, `deploy-risk-rate-oracle
    ///      --name`, and the prefix of `deploy-risk-premium-wrappers --market-suffix`.
    string internal constant ROW_STACK_ID = "compound_v3_usdc_borrow";

    string private constant ROW_CONFIG = "tasks/prodMarkets.config.ts";
    string private constant ROW_PARAMS_PREFIX = "COMPOUND_V3_USDC_BORROW_";

    function _rowTerm(uint256 i) internal pure returns (uint32) {
        return [uint32(30 days), 60 days, 90 days][i];
    }

    function _rowBucketInterval(uint256 i) internal pure returns (uint32) {
        return [uint32(5 days), 10 days, 15 days][i];
    }

    function _rowLabel(uint256 i) internal pure returns (string memory) {
        return ["30d", "60d", "90d"][i];
    }

    /// @notice The values above are the ones in tasks/prodMarkets.config.ts, and the rows are wired to the
    ///         deployments the launch tasks produce. Skipped in a checkout whose config has no Compound rows yet.
    function test_rows_matchProdMarketsConfig() public virtual {
        string memory path = string.concat(vm.projectRoot(), "/", ROW_CONFIG);
        // An export of the test suite without the deploy tasks (the bounty snapshot) has nothing to compare with.
        if (!vm.exists(path)) {
            vm.skip(true, "tasks/prodMarkets.config.ts is not in this tree");
            return;
        }
        string memory config = vm.readFile(path);
        if (!vm.contains(config, string.concat(ROW_PARAMS_PREFIX, "30D_PARAMS"))) {
            assertFalse(vm.contains(config, "USDC-COMPOUND-V3-"), "Compound rows exist without their params consts");
            vm.skip(true, "tasks/prodMarkets.config.ts has no Compound V3 USDC borrow rows in this checkout");
            return;
        }

        string memory params = _rowParamsBody(config, 0);
        assertEq(_rowLines(params), 14, "30D set: a field was added or removed");
        assertEq(_rowWad(_rowField(params, "leverageMultiplier")), ROW_LEVERAGE, "leverageMultiplier");
        assertEq(_rowSeconds(_rowField(params, "swapTerm")), _rowTerm(0), "30D swapTerm");
        assertEq(_rowSeconds(_rowField(params, "bucketInterval")), _rowBucketInterval(0), "30D bucketInterval");
        assertEq(_rowUint(_rowField(params, "numBuckets")), ROW_NUM_BUCKETS, "numBuckets");
        assertEq(_rowWad(_rowField(params, "utilFeeSlopeWad")), ROW_UTIL_FEE_SLOPE, "utilFeeSlopeWad");
        assertEq(_rowWad(_rowField(params, "kinkUtilization")), ROW_KINK_UTILIZATION, "kinkUtilization");
        assertEq(_rowWad(_rowField(params, "maxKinkFeeWad")), ROW_MAX_KINK_FEE, "maxKinkFeeWad");
        assertEq(vm.parseBool(_rowField(params, "earlyExitAllowed")), ROW_EARLY_EXIT_ALLOWED, "earlyExitAllowed");
        assertEq(_rowWad(_rowField(params, "earlyExitFee")), ROW_EARLY_EXIT_FEE, "earlyExitFee");
        assertEq(_rowWad(_rowField(params, "liquidationIncentive")), ROW_LIQUIDATION_INCENTIVE, "liquidationIncentive");
        assertEq(vm.parseBool(_rowField(params, "lpWhitelistEnabled")), ROW_LP_WHITELIST_ENABLED, "lpWhitelistEnabled");
        assertEq(_rowUint(_rowField(params, "minCollateral")), ROW_MIN_COLLATERAL, "minCollateral");
        assertEq(_rowWad(_rowField(params, "buyRateLimitWad")), ROW_BUY_RATE_LIMIT, "buyRateLimitWad");
        assertEq(vm.parseBool(_rowField(params, "capEarlyExitGain")), ROW_CAP_EARLY_EXIT_GAIN, "capEarlyExitGain");

        string memory spread = string.concat("\n  ...", ROW_PARAMS_PREFIX, "30D_PARAMS,");
        for (uint256 i = 1; i < ROW_COUNT; i++) {
            params = _rowParamsBody(config, i);
            assertTrue(vm.contains(params, spread), "60D / 90D set: no longer the 30D set with changes");
            assertEq(_rowLines(params), 3, "60D / 90D set: changes more than the term and the bucket interval");
            assertEq(_rowSeconds(_rowField(params, "swapTerm")), _rowTerm(i), "swapTerm");
            assertEq(_rowSeconds(_rowField(params, "bucketInterval")), _rowBucketInterval(i), "bucketInterval");
        }

        // The rows: each on its own params set, the Cumulative convention, real USDC, and the deployment names
        // the tasks give this stack's contracts.
        for (uint256 i; i < ROW_COUNT; i++) {
            string memory tenor = vm.toUppercase(_rowLabel(i));
            string[] memory head = vm.split(config, string.concat('id: "USDC-COMPOUND-V3-', tenor, '",'));
            assertEq(head.length, 2, "one row per tenor");
            string memory row = vm.split(head[1], "\n    },")[0];
            _assertRowHas(row, string.concat("...", ROW_PARAMS_PREFIX, tenor, "_PARAMS,"));
            _assertRowHas(row, "rateConvention: 0,");
            _assertRowHas(row, "swapToken: AaveV3Ethereum.ASSETS.USDC.UNDERLYING,");
            _assertRowHas(row, _rowName("referenceRateOracle", "CumulativeIndexBorrowCompound_", ""));
            _assertRowHas(row, _rowName("baseSwapRateOracle", "UpgradableTenorRateOracle_", ""));
            _assertRowHas(row, _rowName("floatingBaseSwapRateOracle", "UpgradableTenorRateOracle_", "_raw"));
            _assertRowHas(
                row,
                _rowName(
                    "fixedRiskPremiumOracle",
                    "UpgradableSidedPremiumOracle_",
                    string.concat("_", _rowLabel(i), "_up")
                )
            );
            _assertRowHas(
                row,
                _rowName(
                    "floatingRiskPremiumOracle",
                    "UpgradableSidedPremiumOracle_",
                    string.concat("_", _rowLabel(i), "_lo")
                )
            );
        }
    }

    // ── Reading the config ─────────────────────────────────────────────────

    /// @dev The text between the braces of `export const COMPOUND_V3_USDC_BORROW_<tenor>_PARAMS = { ... };`.
    function _rowParamsBody(string memory config, uint256 i) private pure returns (string memory) {
        string memory name = string.concat(ROW_PARAMS_PREFIX, vm.toUppercase(_rowLabel(i)), "_PARAMS");
        string[] memory parts = vm.split(config, string.concat("export const ", name, ": MarketRiskParams = {"));
        assertEq(parts.length, 2, string.concat(name, " is not declared exactly once"));
        return vm.split(parts[1], "\n};")[0];
    }

    /// @dev Lines of an object literal's body: one per field or spread.
    function _rowLines(string memory body) private pure returns (uint256) {
        return vm.split(body, "\n  ").length - 1;
    }

    /// @dev The source text of `key`'s value, up to the comma that ends it.
    function _rowField(string memory body, string memory key) private pure returns (string memory) {
        string[] memory parts = vm.split(body, string.concat("\n  ", key, ": "));
        assertEq(parts.length, 2, string.concat(key, " is not set exactly once"));
        return vm.split(parts[1], ",")[0];
    }

    function _rowName(
        string memory key,
        string memory contractPrefix,
        string memory suffix
    ) private pure returns (string memory) {
        return string.concat(key, ': "', contractPrefix, ROW_STACK_ID, suffix, '",');
    }

    function _assertRowHas(string memory row, string memory text) private pure {
        assertTrue(vm.contains(row, text), string.concat("row lacks: ", text));
    }

    /// @dev `"0.30"` or `"2"`: a decimal string, as createMarkets.ts hands to parseUnits(_, 18).
    function _rowWad(string memory literal) private pure returns (uint256) {
        string[] memory parts = vm.split(_rowUnquoted(literal), ".");
        assertLe(parts.length, 2, "not a decimal");
        uint256 whole = _rowDigits(parts[0]) * 1e18;
        if (parts.length == 1) return whole;
        uint256 decimals = bytes(parts[1]).length;
        assertLe(decimals, 18, "more than 18 decimals");
        return whole + _rowDigits(parts[1]) * 10 ** (18 - decimals);
    }

    /// @dev `8` or `"5000000"`.
    function _rowUint(string memory literal) private pure returns (uint256) {
        return _rowDigits(_rowUnquoted(literal));
    }

    /// @dev `30 * DAYS` or `6 * HOURS`.
    function _rowSeconds(string memory literal) private pure returns (uint256) {
        string[] memory parts = vm.split(literal, " * ");
        assertEq(parts.length, 2, "not <n> * DAYS or <n> * HOURS");
        bytes32 unit = keccak256(bytes(parts[1]));
        assertTrue(unit == keccak256("DAYS") || unit == keccak256("HOURS"), "not in DAYS or HOURS");
        return _rowDigits(parts[0]) * (unit == keccak256("DAYS") ? 1 days : 1 hours);
    }

    function _rowUnquoted(string memory literal) private pure returns (string memory) {
        return vm.replace(literal, '"', "");
    }

    function _rowDigits(string memory text) private pure returns (uint256 value) {
        bytes memory digits = bytes(text);
        assertGt(digits.length, 0, "empty number");
        for (uint256 i; i < digits.length; i++) {
            assertTrue(digits[i] >= "0" && digits[i] <= "9", string.concat("not a number: ", text));
            value = value * 10 + (uint8(digits[i]) - 48);
        }
    }
}
