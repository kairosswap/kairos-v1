// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import { Errors } from "../../contracts/lib/Errors.sol";
import { Types } from "../../contracts/interfaces/Types.sol";
import { MockOracle } from "../mocks/MockOracle.sol";

/// @title ExtremeValueBoundary
/// @notice Single-transaction boundary tests at the numeric edges: the uintmax/zero notional
///         gates, defense-in-depth against a magnitude-unbounded oracle corrupting bucket
///         second moments, and the SpotCompoundRate index-brick (E726). Each test is cheap,
///         so the whole contract runs in CI. Run: forge test --match-contract ExtremeValueBoundary
contract ExtremeValueBoundary is BaseTest {
    uint256 constant POOL = 100_000_000e6;

    function setUp() public override {
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, POOL);
    }

    // ── Notional gates on the default market ───────────────────────────────────

    function test_uintmaxNotional_revertsE508() public {
        _mintAndApprove(buyer1, 1_000e6);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E508.selector); // availableLiquidity is finite ⇒ liquidity gate, not overflow
        swapCore.buySwap(fixedMarketId, type(uint256).max, buyer1, type(int256).max, 0, type(uint256).max);
    }

    function test_zeroNotional_revertsE509() public {
        _mintAndApprove(buyer1, 1_000e6);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E509.selector);
        swapCore.buySwap(fixedMarketId, 0, buyer1, type(int256).max, 0, type(uint256).max);
    }

    // ── Unbounded risk-premium oracle: rejected before it can corrupt bucket moments ──

    /// @notice Only the reference oracle is magnitude-bounded (MAX_RATE_WAD). The risk-premium
    ///         slot is not — a hostile premium flows into the bucket second-moment products
    ///         (`weightedRiskPremium`/`weightedFeeTime`, Utils.sol:2059-2062). With a large
    ///         notional the checked multiply overflows, so the buy REVERTS rather than silently
    ///         writing corrupt aggregates. This proves the checked-arithmetic / SafeCast layer
    ///         is the backstop for an unbounded premium feed.
    function test_hostileRiskPremium_revertsBeforeBucketCorruption() public {
        // Dedicated near-zero-base-rate market so a colossal notional clears the liquidity gate.
        MockOracle refO = new MockOracle();
        MockOracle baseFixed = new MockOracle();
        baseFixed.setValue(1);
        baseFixed.setCompoundedQuote(true);
        MockOracle baseFloat = new MockOracle();
        baseFloat.setValue(1);
        MockOracle riskO = new MockOracle();

        (bytes32 mkt, ) = swapCore.createMarket(
            address(refO),
            address(baseFixed),
            address(baseFloat),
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
            address(riskO),
            address(riskO),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );

        // Huge pool so availableLiquidity comfortably exceeds the huge notional.
        _supplyCollateral(lp2, mkt, 1e34);

        // Premium just under the uint128 SafeCast bound so it survives the narrowing cast and
        // reaches the raw multiply, which then overflows against the large notional.
        riskO.setValue(int256(uint256(1) << 127));

        uint256 notional = 1e40;
        token.mint(buyer1, notional);
        vm.prank(buyer1);
        token.approve(address(swapCore), type(uint256).max);

        vm.prank(buyer1);
        vm.expectRevert(); // checked-arithmetic / SafeCast backstop — corrupt aggregates never written
        swapCore.buySwap(mkt, notional, buyer1, type(int256).max, 0, type(uint256).max);
    }

    // ── SpotCompoundRate index brick (E726) ────────────────────────────────────

    /// @notice A SpotCompoundRate market fed a rate at the MAX_RATE_WAD ceiling accumulates
    ///         rate*time past the expWad domain within seconds; the very next index update
    ///         reverts E726. Documents that an extreme (but in-bounds) compound rate bricks the
    ///         index — the permanent-DoS characterization keepers must avoid.
    function test_spotCompound_extremeRate_bricksIndex_E726() public {
        MockOracle refO = new MockOracle();
        refO.setValue(int256(1e27)); // spot rate == MAX_RATE_WAD (accepted; not strictly above it)
        MockOracle baseFixed = new MockOracle();
        baseFixed.setValue(0.05e18); // Spot conventions forbid a compounded attestation (no setCompoundedQuote)
        MockOracle baseFloat = new MockOracle();
        baseFloat.setValue(0.05e18);
        MockOracle riskO = new MockOracle();
        riskO.setValue(0);

        (bytes32 mkt, ) = swapCore.createMarket(
            address(refO),
            address(baseFixed),
            address(baseFloat),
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
            address(riskO),
            address(riskO),
            false,
            1,
            Types.RateConvention.SpotCompoundRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );

        // Accumulate rate*time past the expWad limit, then the next update must revert.
        _advanceTime(1000);
        vm.expectRevert(Errors.E726.selector);
        swapCore.updateMarketRateIndex(mkt);
    }
}
