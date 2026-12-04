// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "./base/BaseTest.sol";
import "../contracts/interfaces/Types.sol";
import "./mocks/MockOracle.sol";
// Named import: pull in only `Views`, not the inline `ISwapCore` it declares (which would
// collide with the ISwapCore that BaseTest -> SwapCore already brings into scope).
import { Views } from "../contracts/lib/Views.sol";

/// @title RequiredTenorsForOracle
/// @notice Coverage for the governance read-side helpers added to SwapCore so that a
///         `BaseTimelockedOracle.activateTenorBucketsChange` (a 3-day timelocked change) can be
///         checked against the tenors live markets still require from the base-rate oracle
///         before it shortens its curve. Shortening below `maxRequiredTenorForBaseRateOracle`
///         would make the oracle's `getRates` fail closed for the affected tenors and revert
///         every base-rate read for those markets (E611), freezing LP share-price / supply /
///         withdraw / NAV.
contract RequiredTenorsForOracleTest is BaseTest {
    // BaseTest.setUp() creates one market pair on `baseSwapRateOracle` at DEFAULT_SWAP_TERM (1d).
    // `baseSwapRateOracle` (the default) is referred to as oracle X throughout.

    uint32 internal constant TWO_DAYS = 2 * DEFAULT_SWAP_TERM; // 172800
    uint32 internal constant TWO_DAYS_BUCKET = 2 * DEFAULT_BUCKET_INTERVAL; // 7200

    Views internal views;

    function setUp() public override {
        super.setUp();
        views = new Views(address(swapCore));
    }

    /// @dev Create a market pair wired to `base` as the base-rate oracle. Mirrors BaseTest's
    ///      createMarket call but lets each test vary the base oracle / term / bucket config.
    function _createPairOn(
        MockOracle base,
        uint32 swapTerm,
        uint32 bucketInterval,
        uint32 numBuckets
    ) internal returns (bytes32 fixedId, bytes32 floatingId) {
        // The quote-semantics gate forbids one oracle on both slots of a Cumulative pair,
        // so `base` takes the fixed slot and a fresh un-attested twin takes the floating
        // slot — each pair contributes ONE market to `base`'s required-tenor set.
        MockOracle floatTwin = new MockOracle();
        floatTwin.setValue(DEFAULT_BASE_RATE);
        (fixedId, floatingId) = swapCore.createMarket(
            address(referenceRateOracle),
            address(base), // fixedBaseSwapRateOracle
            address(floatTwin), // floatingBaseSwapRateOracle
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            swapTerm,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            numBuckets,
            bucketInterval,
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

    function _freshBaseOracle() internal returns (MockOracle o) {
        o = new MockOracle();
        o.setValue(DEFAULT_BASE_RATE);
        o.setCompoundedQuote(true); // fixed-slot oracle: the gate requires the attestation (E613)
    }

    function _sum(uint256[] memory a) internal pure returns (uint256 s) {
        for (uint256 i = 0; i < a.length; i++) s += a[i];
    }

    function _count(uint256[] memory a, uint256 v) internal pure returns (uint256 c) {
        for (uint256 i = 0; i < a.length; i++) if (a[i] == v) c++;
    }

    // ─────────────────────────────────────────────────────────────────────
    // Matching + filtering
    // ─────────────────────────────────────────────────────────────────────

    function test_matchesByOracleAndReturnsSwapTerms() public {
        // Second pair on X at a longer term, plus a pair on a different oracle Y.
        _createPairOn(baseSwapRateOracle, TWO_DAYS, TWO_DAYS_BUCKET, DEFAULT_NUM_BUCKETS);
        MockOracle oracleY = _freshBaseOracle();
        _createPairOn(oracleY, DEFAULT_SWAP_TERM, DEFAULT_BUCKET_INTERVAL, DEFAULT_NUM_BUCKETS);

        // X backs one (fixed) market per pair: default pair (1d) + second pair (2d).
        uint256[] memory x = views.requiredTenorsForBaseRateOracle(address(baseSwapRateOracle));
        assertEq(x.length, 2, "X count");
        assertEq(_count(x, DEFAULT_SWAP_TERM), 1, "X has one 1d");
        assertEq(_count(x, TWO_DAYS), 1, "X has one 2d");

        // Y: one pair's fixed market (1d).
        uint256[] memory y = views.requiredTenorsForBaseRateOracle(address(oracleY));
        assertEq(y.length, 1, "Y count");
        assertEq(_count(y, DEFAULT_SWAP_TERM), 1, "Y has one 1d");

        // Unknown oracle: nothing.
        uint256[] memory z = views.requiredTenorsForBaseRateOracle(address(0xBEEF));
        assertEq(z.length, 0, "unknown oracle empty");
    }

    // ─────────────────────────────────────────────────────────────────────
    // max() picks the largest constraining term
    // ─────────────────────────────────────────────────────────────────────

    function test_maxRequiredTenorPicksLargest() public {
        _createPairOn(baseSwapRateOracle, TWO_DAYS, TWO_DAYS_BUCKET, DEFAULT_NUM_BUCKETS);
        MockOracle oracleY = _freshBaseOracle();
        _createPairOn(oracleY, DEFAULT_SWAP_TERM, DEFAULT_BUCKET_INTERVAL, DEFAULT_NUM_BUCKETS);

        assertEq(views.maxRequiredTenorForBaseRateOracle(address(baseSwapRateOracle)), TWO_DAYS, "max X");
        assertEq(views.maxRequiredTenorForBaseRateOracle(address(oracleY)), DEFAULT_SWAP_TERM, "max Y");
        assertEq(views.maxRequiredTenorForBaseRateOracle(address(0xBEEF)), 0, "max unknown == 0");
    }

    // ─────────────────────────────────────────────────────────────────────
    // Terminated + fully wound down (no locked collateral) stops constraining
    // ─────────────────────────────────────────────────────────────────────

    function test_excludesTerminatedFullyWoundDownMarkets() public {
        // X has the default 1d pair plus a 2d pair; none has any exposure.
        _createPairOn(baseSwapRateOracle, TWO_DAYS, TWO_DAYS_BUCKET, DEFAULT_NUM_BUCKETS);

        assertEq(views.maxRequiredTenorForBaseRateOracle(address(baseSwapRateOracle)), TWO_DAYS, "before");

        // Terminate both idle 1d markets — they no longer constrain the oracle.
        swapCore.terminateMarket(fixedMarketId);
        swapCore.terminateMarket(floatingMarketId);

        uint256[] memory x = views.requiredTenorsForBaseRateOracle(address(baseSwapRateOracle));
        assertEq(x.length, 1, "only the 2d pair's fixed market remains");
        assertEq(_count(x, TWO_DAYS), 1, "it is 2d");
        assertEq(views.maxRequiredTenorForBaseRateOracle(address(baseSwapRateOracle)), TWO_DAYS, "max still 2d");
    }

    // ─────────────────────────────────────────────────────────────────────
    // Terminated WITH live exposure (locked collateral) keeps constraining
    // ─────────────────────────────────────────────────────────────────────

    function test_keepsTerminatedMarketWithLiveExposure() public {
        // Open real exposure on the default fixed market, then terminate BOTH sides.
        // The fixed side has locked collateral (still needs MtM at its remaining tenor) and
        // must stay; the floating side is idle and must drop.
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        _mintAndApprove(buyer1, 1_000_000e6);
        vm.prank(buyer1);
        swapCore.buySwap(fixedMarketId, 100_000e6, buyer1, type(int256).max, type(uint256).max, type(uint256).max);

        // Sanity: the buy locked LP collateral on the fixed market.
        (, , uint256 lockedFixed) = swapCore.getPoolMetrics(fixedMarketId);
        assertGt(lockedFixed, 0, "fixed has locked collateral");

        swapCore.terminateMarket(fixedMarketId); // terminated but exposed
        swapCore.terminateMarket(floatingMarketId); // terminated and idle

        uint256[] memory x = views.requiredTenorsForBaseRateOracle(address(baseSwapRateOracle));
        assertEq(x.length, 1, "only the exposed terminated market remains");
        assertEq(x[0], DEFAULT_SWAP_TERM, "its swapTerm");
        assertEq(
            views.maxRequiredTenorForBaseRateOracle(address(baseSwapRateOracle)),
            DEFAULT_SWAP_TERM,
            "max reflects exposed terminated market"
        );
    }

    // ─────────────────────────────────────────────────────────────────────
    // Pagination equals a full scan
    // ─────────────────────────────────────────────────────────────────────

    function test_paginationCoversAllMarketsInChunks() public {
        _createPairOn(baseSwapRateOracle, TWO_DAYS, TWO_DAYS_BUCKET, DEFAULT_NUM_BUCKETS);
        MockOracle oracleY = _freshBaseOracle();
        _createPairOn(oracleY, DEFAULT_SWAP_TERM, DEFAULT_BUCKET_INTERVAL, DEFAULT_NUM_BUCKETS);

        uint256[] memory full = views.requiredTenorsForBaseRateOracle(address(baseSwapRateOracle));

        // Walk allMarketIds one index at a time and accumulate matches.
        uint256 total = swapCore.getAllMarketIds().length;
        uint256 seen;
        uint256 offset;
        uint256 accCount;
        uint256 accSum;
        while (offset < total) {
            (uint256[] memory chunk, uint256 next) =
                views.requiredTenorsForBaseRateOracle(address(baseSwapRateOracle), offset, 1);
            for (uint256 i = 0; i < chunk.length; i++) {
                accCount++;
                accSum += chunk[i];
            }
            assertEq(next, offset + 1, "advances by limit");
            offset = next;
            seen++;
        }

        assertEq(seen, total, "scanned every market index");
        assertEq(accCount, full.length, "paginated count == full count");
        assertEq(accSum, _sum(full), "paginated sum == full sum");
    }

    function test_paginationOffsetPastEndReturnsEmpty() public {
        uint256 total = swapCore.getAllMarketIds().length;
        (uint256[] memory chunk, uint256 next) =
            views.requiredTenorsForBaseRateOracle(address(baseSwapRateOracle), total + 5, 10);
        assertEq(chunk.length, 0, "empty past end");
        assertEq(next, total, "next clamps to length");
    }

    function test_paginationZeroLimitScansToEnd() public {
        _createPairOn(baseSwapRateOracle, TWO_DAYS, TWO_DAYS_BUCKET, DEFAULT_NUM_BUCKETS);

        (uint256[] memory chunk, uint256 next) =
            views.requiredTenorsForBaseRateOracle(address(baseSwapRateOracle), 0, 0);
        uint256[] memory full = views.requiredTenorsForBaseRateOracle(address(baseSwapRateOracle));
        assertEq(chunk.length, full.length, "limit 0 == full scan");
        assertEq(next, swapCore.getAllMarketIds().length, "next == length");
    }

    function test_paginationHugeLimitClampsWithoutOverflow() public {
        // offset + limit would overflow uint256 for a very large `limit`; the helper must clamp to
        // allMarketIds.length instead of reverting. Default setUp has one pair (2 markets) on
        // baseSwapRateOracle, so allMarketIds[0] is a live, matching market.
        uint256 n = swapCore.getAllMarketIds().length;
        uint256[] memory full = views.requiredTenorsForBaseRateOracle(address(baseSwapRateOracle));

        // offset 0: 0 + max does not overflow, but must still clamp to n and equal a full scan.
        (uint256[] memory all, uint256 next0) =
            views.requiredTenorsForBaseRateOracle(address(baseSwapRateOracle), 0, type(uint256).max);
        assertEq(next0, n, "offset 0, huge limit -> next == n");
        assertEq(all.length, full.length, "offset 0, huge limit == full scan");

        // offset 1: 1 + max WOULD overflow if summed; must clamp to n and scan [1, n).
        (uint256[] memory fromOne, uint256 next1) =
            views.requiredTenorsForBaseRateOracle(address(baseSwapRateOracle), 1, type(uint256).max);
        assertEq(next1, n, "offset 1, huge limit -> next == n");
        assertEq(fromOne.length, full.length - 1, "scans [1, n): one fewer than full");
    }
}
