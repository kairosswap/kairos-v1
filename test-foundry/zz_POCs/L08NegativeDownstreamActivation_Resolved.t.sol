// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import { Errors } from "../../contracts/lib/Errors.sol";
import { BaseUpgradableOracleWrapper } from "../../contracts/oracles/wrappers/BaseUpgradableOracleWrapper.sol";
import { UpgradableTenorRateOracle } from "../../contracts/oracles/wrappers/UpgradableTenorRateOracle.sol";

/// @notice End-to-end resolution of audit L-08 ("Wrapper activation accepts unusable rates")
///         against a live wrapper-fronted Cumulative market pair with open positions.
///
///         The finding: `UpgradableTenorRateOracle._validateDownstreamHealth` verified
///         interface, validity, and batch consistency of a replacement downstream — but never
///         the SIGN of its quotes. A fully compatible downstream returning (-0.05e18, true)
///         passed activation after the 3-day timelock, after which every projected-rate
///         consumer of the market (fair LP share price, LP value, deposits, withdrawals,
///         early exits, NAV views) reverted E512 until yet another replacement delay elapsed.
///
///         The fix binds each tenor wrapper to an immutable `rateConvention` profile:
///         Cumulative-profile wrappers reject negative probes at activation (this file, §1)
///         and invalidate negative reads at runtime, so an in-place flip degrades to the
///         emergency-cutoff surface (E611, §2-§3) instead of forwarding poison, and the
///         documented cutoff → replace → recover runbook restores the market (§4).
contract L08NegativeDownstreamActivationResolvedTest is BaseTest {
    uint32 internal constant TERM = uint32(30 days);
    uint256 internal constant LP_AMOUNT = 1_000_000e6;
    uint256 internal constant NOTIONAL = 100_000e6;
    int256 internal constant NEG_RATE = -0.05e18; // the finding's -5% PoC rate

    MockOracle internal ref;
    MockOracle internal fixedDs;
    MockOracle internal floatDs;
    UpgradableTenorRateOracle internal fixedWrapper;
    UpgradableTenorRateOracle internal floatWrapper;
    bytes32 internal fixedMkt;
    bytes32 internal floatMkt;

    function setUp() public override {
        super.setUp();

        // Wrapper-fronted Cumulative pair: reference stays a raw first-party-style oracle
        // (Cumulative references are never wrapper-fronted); the two base-rate slots are
        // Cumulative-profile tenor wrappers over sign-settable downstreams. Fixed slot
        // attests compounded (E613), floating stays raw (E614).
        ref = new MockOracle();
        ref.setValue(DEFAULT_REF_RATE);
        fixedDs = new MockOracle();
        fixedDs.setValue(DEFAULT_BASE_RATE);
        fixedDs.setCompoundedQuote(true);
        floatDs = new MockOracle();
        floatDs.setValue(DEFAULT_BASE_RATE);

        fixedWrapper = new UpgradableTenorRateOracle(TERM, Types.RateConvention.Cumulative, address(fixedDs), address(this));
        floatWrapper = new UpgradableTenorRateOracle(TERM, Types.RateConvention.Cumulative, address(floatDs), address(this));

        (fixedMkt, floatMkt) = swapCore.createMarket(
            address(ref),
            address(fixedWrapper),
            address(floatWrapper),
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            // E729: interval >= TERM/MAX_ACTIVE_WINDOWS; 61 buckets over 5-day intervals
            // (the proven 30-day-term config from the CAND-001 POCs).
            61,
            5 days,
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

    function _buy(address buyer, bytes32 marketId, uint256 notional) internal returns (bytes32) {
        token.mint(buyer, notional);
        vm.prank(buyer);
        token.approve(address(swapCore), notional);
        vm.prank(buyer);
        return swapCore.buySwap(marketId, notional, buyer, type(int256).max, 0, type(uint256).max);
    }

    function test_L08_negativeDownstreamActivation_resolved() public {
        // Absolute warp targets: under via-IR the optimizer may CSE repeated
        // `block.timestamp` reads within one test frame, so `vm.warp(block.timestamp + x)`
        // twice in a row can reuse the pre-warp value.
        uint256 t0 = block.timestamp;

        // ── Live market with open positions on both directions ─────────────────────
        _supplyCollateral(lp1, fixedMkt, LP_AMOUNT);
        _supplyCollateral(lp1, floatMkt, LP_AMOUNT);
        bytes32 fixedSwapId = _buy(buyer1, fixedMkt, NOTIONAL);
        bytes32 floatSwapId = _buy(buyer2, floatMkt, NOTIONAL);
        assertTrue(fixedSwapId != bytes32(0) && floatSwapId != bytes32(0));

        // ── §1 The finding's exploit no longer works ───────────────────────────────
        // Interface-compatible, isValid=true downstream at -5%: pre-fix it activated after
        // the 3-day timelock and bricked every projected view with E512. Now activation
        // reverts and the healthy downstream stays active.
        MockOracle negCandidate = new MockOracle();
        negCandidate.setValue(NEG_RATE);
        negCandidate.setCompoundedQuote(true); // matches the frozen quote type (check (C))

        fixedWrapper.queueDownstream(address(negCandidate));
        vm.warp(t0 + 3 days);
        vm.expectRevert(
            abi.encodeWithSelector(
                BaseUpgradableOracleWrapper.NegativeDownstreamRate.selector, uint256(TERM), NEG_RATE
            )
        );
        fixedWrapper.activateDownstream();

        assertEq(fixedWrapper.downstream(), address(fixedDs), "healthy downstream still active");
        assertGt(swapCore.getPoolSharePrice(fixedMkt), 0, "share price healthy after blocked activation");
        assertGt(swapCore.getLpValue(fixedMkt, lp1), 0, "LP value healthy after blocked activation");
        fixedWrapper.cancelPendingDownstream();

        // ── §2 Residual case: the LIVE downstream flips negative in place ──────────
        // The runtime guard invalidates the read, so pricing consumers surface E611
        // (invalid oracle — the same class as the emergency cutoff) instead of pricing
        // off a negative curve or reverting E512 deep inside settlement math.
        fixedDs.setValue(NEG_RATE);

        vm.expectRevert(Errors.E611.selector);
        swapCore.getPoolSharePrice(fixedMkt);

        token.mint(lp2, LP_AMOUNT);
        vm.prank(lp2);
        token.approve(address(swapCore), LP_AMOUNT);
        vm.prank(lp2);
        vm.expectRevert(Errors.E611.selector);
        swapCore.supplyCollateral(fixedMkt, LP_AMOUNT, lp2, 0);

        // ── §3 Cutoff parity: engaging the cutoff presents the same surface ────────
        fixedWrapper.engageEmergencyCutoff();
        vm.expectRevert(Errors.E611.selector);
        swapCore.getPoolSharePrice(fixedMkt);

        // ── §4 Recovery runbook: healthy replacement after another 3-day delay ─────
        MockOracle healthy = new MockOracle();
        healthy.setValue(DEFAULT_BASE_RATE);
        healthy.setCompoundedQuote(true);

        fixedWrapper.queueDownstream(address(healthy));
        vm.warp(t0 + 6 days);
        fixedWrapper.releaseEmergencyCutoff();
        fixedWrapper.activateDownstream();

        // Existing positions' views recover…
        assertGt(swapCore.getPoolSharePrice(fixedMkt), 0, "share price recovered");
        assertGt(swapCore.getLpValue(fixedMkt, lp1), 0, "LP value recovered");

        // …the open position can exit early…
        swapCore.updateMarketRateIndex(fixedMkt);
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: fixedSwapId, minExitAmount: 0 });
        vm.prank(buyer1);
        swapCore.exitSwapEarly(reqs, buyer1);

        // …and the LP can withdraw (roll a block past the deposit↔withdraw same-block lock).
        vm.roll(block.number + 1);
        vm.prank(lp1);
        uint256 withdrawn = swapCore.withdrawCollateral(fixedMkt, 1_000e6, lp1, lp1, 0, type(uint256).max);
        assertGt(withdrawn, 0, "LP withdrawal live again");
    }
}
