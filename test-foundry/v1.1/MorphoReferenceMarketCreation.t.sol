// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/lib/Errors.sol";
import "../../contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexBorrowMorpho.sol";
import { Market, MarketParams } from "../../contracts/v1.1/oracles/cumulativeIndex/AbstractCumulativeIndexMorpho.sol";

/// @notice End-to-end proof for the finding: a Kairos market can no longer be created when its
///         Morpho reference oracle points at an UNCREATED Morpho market. Creation must fail
///         closed (E606) at rateIndex.initialize instead of publishing a market over a phantom,
///         permanently-flat 0% reference index.
///
///         Uses the in-scope `CumulativeIndexBorrowMorpho` reference oracle, which reports
///         `isValid=false` when the underlying Morpho market has `lastUpdate == 0`
///         (non-existent market). A `LocalMockMorpho` typed against the adapter's own structs is
///         used because `contracts/mocks/MockMorpho.sol` uses compatible-but-distinct types.

contract WorkingIrm {
    function borrowRateView(MarketParams memory, Market memory) external pure returns (uint256) {
        return 1e16;
    }
}

contract LocalMockMorpho {
    mapping(bytes32 => Market) public markets;
    mapping(bytes32 => MarketParams) public marketParamsMap;

    function setMarket(bytes32 marketId, Market memory m) external {
        markets[marketId] = m;
    }

    function setMarketParams(bytes32 marketId, MarketParams memory p) external {
        marketParamsMap[marketId] = p;
    }

    function market(bytes32 id) external view returns (Market memory) {
        return markets[id];
    }

    function idToMarketParams(bytes32 id) external view returns (MarketParams memory) {
        return marketParamsMap[id];
    }
}

contract MorphoReferenceMarketCreationTest is BaseTest {
    bytes32 internal constant MARKET_ID = bytes32(uint256(0xBEEF));

    function _createWithMorphoReference(CumulativeIndexBorrowMorpho morphoOracle) internal {
        // Reuse BaseTest's healthy base-rate + risk oracles; only the reference oracle (and its
        // Cumulative convention) is under test here.
        swapCore.createMarket(
            address(morphoOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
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

    function test_createMarket_revertsWhenMorphoMarketUncreated() public {
        LocalMockMorpho morpho = new LocalMockMorpho();
        // Market never created → market(MARKET_ID).lastUpdate == 0 → oracle reports isValid=false.
        CumulativeIndexBorrowMorpho oracle =
            new CumulativeIndexBorrowMorpho(address(morpho), MARKET_ID, 1, 1e6, "Morpho ref");

        vm.expectRevert(Errors.E606.selector);
        _createWithMorphoReference(oracle);
    }

    function test_createMarket_succeedsWhenMorphoMarketCreated() public {
        LocalMockMorpho morpho = new LocalMockMorpho();
        WorkingIrm irm = new WorkingIrm();

        // A real, created market: nonzero lastUpdate (current block, no staleness) + a live IRM.
        morpho.setMarket(
            MARKET_ID,
            Market({
                totalSupplyAssets: 1_000_000e18,
                totalSupplyShares: 1_000_000e24,
                totalBorrowAssets: 500_000e18,
                totalBorrowShares: 500_000e24,
                lastUpdate: uint128(block.timestamp),
                fee: 0
            })
        );
        morpho.setMarketParams(
            MARKET_ID,
            MarketParams({
                loanToken: address(0xCAFE),
                collateralToken: address(0xBEEF),
                oracle: address(0xFADE),
                irm: address(irm),
                lltv: 0.8e18
            })
        );

        CumulativeIndexBorrowMorpho oracle =
            new CumulativeIndexBorrowMorpho(address(morpho), MARKET_ID, 1, 1e6, "Morpho ref");

        // Should NOT revert — sanity control that the gate only blocks uncreated markets.
        _createWithMorphoReference(oracle);
    }
}
