// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";
import "../contracts/interfaces/External.sol";
import "./mocks/MockOracle.sol";
import {ERC165} from "@openzeppelin/contracts/utils/introspection/ERC165.sol";

/// @notice Base-rate oracle that fully implements getRateByTenor but is broken in different
///         ways on the batch getRates() interface that production accounting relies on.
contract BrokenBatchOracle is ERC165, IRateOracle, ITenorRateOracle, ICumulativeRateOracle {
    enum Mode { Reverts, InvalidFlag, ShortArray, LongArray, Healthy }
    Mode public mode;
    // Attest a compounded-equivalent quote so the fixed slot's quote-semantics gate
    // (E613) passes and these tests keep pinning the batch probe specifically.
    bool public compoundedQuote;
    int256 private constant FLAT_RATE = 0.05e18;
    uint256 private _cumulativeIndex = 1e27;
    uint256 private _anchorTs;

    constructor(Mode m, bool _compoundedQuote) {
        mode = m;
        compoundedQuote = _compoundedQuote;
        _anchorTs = block.timestamp;
    }

    function isCompoundedTenorQuote() external view returns (bool) {
        return compoundedQuote;
    }

    function setMode(Mode m) external {
        mode = m;
    }

    function decimals() external pure returns (uint8) { return 18; }

    function description() external pure returns (string memory) { return "BrokenBatchOracle"; }

    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC165) returns (bool) {
        return interfaceId == type(IRateOracle).interfaceId
            || interfaceId == type(ITenorRateOracle).interfaceId
            || interfaceId == type(ICumulativeRateOracle).interfaceId
            || super.supportsInterface(interfaceId);
    }

    // Single-tenor path works in all modes — that's the point of the finding.
    function getRateByTenor(uint256) external pure returns (int256, bool) {
        return (FLAT_RATE, true);
    }

    function getRate() external pure returns (int256, bool) {
        return (FLAT_RATE, true);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, FLAT_RATE, block.timestamp, block.timestamp, 1);
    }

    function getCumulativeIndex() external view returns (uint256, bool) {
        uint256 elapsed = block.timestamp - _anchorTs;
        if (elapsed == 0) return (_cumulativeIndex, true);
        return (_cumulativeIndex + uint256(FLAT_RATE) * elapsed / SwapFormulas.SECONDS_IN_YEAR, true);
    }

    // The broken/healthy variants of the batch interface.
    function getRates(uint256[] calldata tenors)
        external view
        returns (int256[] memory rates, bool isValid)
    {
        if (mode == Mode.Reverts) {
            revert("BrokenBatchOracle: getRates reverts");
        }
        if (mode == Mode.InvalidFlag) {
            rates = new int256[](tenors.length);
            return (rates, false);
        }
        if (mode == Mode.ShortArray) {
            uint256 n = tenors.length == 0 ? 0 : tenors.length - 1;
            rates = new int256[](n);
            for (uint256 i = 0; i < n; i++) rates[i] = FLAT_RATE;
            return (rates, true);
        }
        if (mode == Mode.LongArray) {
            rates = new int256[](tenors.length + 1);
            for (uint256 i = 0; i < rates.length; i++) rates[i] = FLAT_RATE;
            return (rates, true);
        }
        // Healthy
        rates = new int256[](tenors.length);
        for (uint256 i = 0; i < tenors.length; i++) rates[i] = FLAT_RATE;
        return (rates, true);
    }
}

/// @title CreateMarketBatchOracleProbeTest
/// @notice Asserts that the new getRates() probe in _initializeMarket rejects base-rate
///         oracles that pass getRateByTenor but break the batch interface that
///         production share-price / NAV accounting relies on. The finding's DoS surface
///         only opens if such an oracle slips through market creation; the probe shuts it.
contract CreateMarketBatchOracleProbeTest is BaseTest {
    /// @dev Re-uses the BaseTest setUp's healthy market. Each test below creates an
    ///      additional market pair with a BrokenBatchOracle in the configured mode.
    function _tryCreate(BrokenBatchOracle fixedBase, BrokenBatchOracle floatingBase) internal {
        swapCore.createMarket(
            address(referenceRateOracle),
            address(fixedBase), // fixedBaseSwapRateOracle
            address(floatingBase), // floatingBaseSwapRateOracle
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    function test_createMarket_revertsWhenGetRatesReverts() public {
        BrokenBatchOracle bad = new BrokenBatchOracle(BrokenBatchOracle.Mode.Reverts, true);
        BrokenBatchOracle floatingTwin = new BrokenBatchOracle(BrokenBatchOracle.Mode.Healthy, false);
        vm.expectRevert(Errors.E600.selector);
        _tryCreate(bad, floatingTwin);
    }

    function test_createMarket_revertsWhenGetRatesReturnsInvalid() public {
        BrokenBatchOracle bad = new BrokenBatchOracle(BrokenBatchOracle.Mode.InvalidFlag, true);
        BrokenBatchOracle floatingTwin = new BrokenBatchOracle(BrokenBatchOracle.Mode.Healthy, false);
        vm.expectRevert(Errors.E603.selector);
        _tryCreate(bad, floatingTwin);
    }

    function test_createMarket_revertsWhenGetRatesReturnsShortArray() public {
        BrokenBatchOracle bad = new BrokenBatchOracle(BrokenBatchOracle.Mode.ShortArray, true);
        BrokenBatchOracle floatingTwin = new BrokenBatchOracle(BrokenBatchOracle.Mode.Healthy, false);
        vm.expectRevert(Errors.E603.selector);
        _tryCreate(bad, floatingTwin);
    }

    function test_createMarket_revertsWhenGetRatesReturnsLongArray() public {
        BrokenBatchOracle bad = new BrokenBatchOracle(BrokenBatchOracle.Mode.LongArray, true);
        BrokenBatchOracle floatingTwin = new BrokenBatchOracle(BrokenBatchOracle.Mode.Healthy, false);
        vm.expectRevert(Errors.E603.selector);
        _tryCreate(bad, floatingTwin);
    }

    /// @dev Sanity: a base oracle whose batch interface is healthy still creates fine.
    function test_createMarket_succeedsWithHealthyBatchOracle() public {
        BrokenBatchOracle good = new BrokenBatchOracle(BrokenBatchOracle.Mode.Healthy, true);
        BrokenBatchOracle floatingTwin = new BrokenBatchOracle(BrokenBatchOracle.Mode.Healthy, false);
        _tryCreate(good, floatingTwin); // no expectRevert
    }

    /// @dev Regression for the reference-oracle reuse gap: RateIndexLib.initialize() reads
    ///      the reference oracle only on first use and is idempotent thereafter, so before
    ///      the per-creation reference probe was added a later market could reuse a
    ///      now-unhealthy reference oracle and be recorded while unusable. BaseTest.setUp
    ///      already created a market on `referenceRateOracle` (initializing it), so this
    ///      exercises the reuse path specifically — base/risk slots stay healthy so the
    ///      revert can only come from the reference probe.
    function test_createMarket_revertsWhenReusedReferenceOracleUnhealthy() public {
        referenceRateOracle.setShouldRevert(true); // getCumulativeIndex() now reverts
        BrokenBatchOracle goodBase = new BrokenBatchOracle(BrokenBatchOracle.Mode.Healthy, true);
        BrokenBatchOracle floatingTwin = new BrokenBatchOracle(BrokenBatchOracle.Mode.Healthy, false);
        vm.expectRevert(Errors.E606.selector);
        _tryCreate(goodBase, floatingTwin);
    }
}
