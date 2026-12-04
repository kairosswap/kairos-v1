// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Admin} from "../contracts/Admin.sol";
import {SwapCore} from "../contracts/SwapCore.sol";
import {Types} from "../contracts/interfaces/Types.sol";
import {Utils} from "../contracts/lib/Utils.sol";
import {Errors} from "../contracts/lib/Errors.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockOracle} from "./mocks/MockOracle.sol";

/// @dev DIRECT-LP burn-path witness for the mixed-maturity forced-exit vesting mispricing.
///      Same bucket-collision construction as the adapter POC, but the LP capital is supplied
///      DIRECTLY to SwapCore (no vault/adapter), and the measured quantity is `getPoolBurnPrice`
///      — the exact price `withdrawCollateral` burns at. It compared the POISONED path (exit the
///      live swap while a matured bystander shares its bucket, then settle the bystander so E415
///      lifts) against an identical-state CONTROL (settle the bystander first, then exit); both end
///      in the same physical pool at the same timestamp, so any delta was purely the vesting reserve
///      mis-size.
///
///      The POISONED path no longer exists: exitSwapEarly now carries the E415 expired-unsettled
///      gate, so the mispriced state cannot be entered from the early-exit path. Each case asserts
///      that refusal and then exercises the forced-honest ordering. The mispricing survives only via
///      liquidation, which cannot be gated without making underwater positions unliquidatable — see
///      VestMixedMaturityBucket arm (4), where it is bounded by the MAX_VEST_DRIP drip cap instead.
contract MixedMaturityDirectLpBurnHarness is SwapCore {
    constructor(address admin_) SwapCore(admin_) {}

    function getSwapPosition(bytes32 swapId) external view returns (Types.SwapPosition memory) {
        return swapPositions[swapId];
    }

    function bucketAt(bytes32 marketId, uint256 bucketId) external view returns (Types.Bucket memory) {
        return buckets[marketId][bucketId];
    }

    function poolShares(bytes32 marketId) external view returns (uint256) {
        return markets[marketId].pool.totalShares;
    }
}

struct MMBurnMarketInput {
    address referenceRateOracle;
    address fixedBaseSwapRateOracle;
    address floatingBaseSwapRateOracle;
    address swapToken;
    uint64 leverageMultiplier;
    uint32 swapTerm;
    uint256 utilFeeSlopeWad;
    uint256 kinkUtilization;
    uint256 maxKinkFeeWad;
    bool earlyExitAllowed;
    uint256 earlyExitFee;
    uint256 liquidationIncentive;
    uint32 numBuckets;
    uint32 bucketInterval;
    address fixedRiskPremiumOracle;
    address floatingRiskPremiumOracle;
    bool lpWhitelistEnabled;
    uint88 minCollateral;
    Types.RateConvention rateConvention;
    uint256 deadline;
}

library MMBurnCreateMarket {
    function create(SwapCore core, MMBurnMarketInput memory input)
        internal
        returns (bytes32 fixedMarketId, bytes32 floatingMarketId)
    {
        return core.createMarket(
            input.referenceRateOracle,
            input.fixedBaseSwapRateOracle,
            input.floatingBaseSwapRateOracle,
            input.swapToken,
            input.leverageMultiplier,
            input.swapTerm,
            input.utilFeeSlopeWad,
            input.kinkUtilization,
            input.maxKinkFeeWad,
            input.earlyExitAllowed,
            input.earlyExitFee,
            input.liquidationIncentive,
            input.numBuckets,
            input.bucketInterval,
            input.fixedRiskPremiumOracle,
            input.floatingRiskPremiumOracle,
            input.lpWhitelistEnabled,
            input.minCollateral,
            input.rateConvention,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            type(uint256).max,
            input.deadline
        );
    }
}

contract MixedMaturityDirectLpBurnTest is Test {
    uint32 internal constant TERM = 1 days;
    uint32 internal constant INTERVAL = 4 hours;
    uint32 internal constant NUM_BUCKETS = 7; // 7 * 4h == 28h > 24h => modulo reuse one cycle later
    uint256 internal constant NOTIONAL = 20_000_000_000e6;
    uint256 internal constant LP_SUPPLY = 50_000_000e6;

    MixedMaturityDirectLpBurnHarness internal core;
    MockERC20 internal token;
    MockOracle internal ref;
    MockOracle internal base;
    MockOracle internal floatBase;
    MockOracle internal risk;
    bytes32 internal marketId;

    address internal lp = makeAddr("directLp");
    address internal oldBuyer = makeAddr("oldBuyer");
    address internal activeBuyer = makeAddr("activeBuyer");

    uint256 internal notionalAmt = NOTIONAL;

    function setUp() public {
        Admin admin = new Admin(address(0), 0, address(0), 0);
        core = new MixedMaturityDirectLpBurnHarness(address(admin));
        token = new MockERC20("Test USDC", "tUSDC", 6);
        ref = new MockOracle();
        base = new MockOracle();
        floatBase = new MockOracle();
        risk = new MockOracle();

        ref.setValue(0);
        base.setValue(0.05e18);
        base.setCompoundedQuote(true);
        floatBase.setValue(0.05e18);
        risk.setValue(0);

        MMBurnMarketInput memory input;
        input.referenceRateOracle = address(ref);
        input.fixedBaseSwapRateOracle = address(base);
        input.floatingBaseSwapRateOracle = address(floatBase);
        input.swapToken = address(token);
        input.leverageMultiplier = 0.95e18;
        input.swapTerm = TERM;
        input.utilFeeSlopeWad = 0.01e18;
        input.kinkUtilization = 0.7e18;
        input.maxKinkFeeWad = 0.05e18;
        input.earlyExitAllowed = true;
        input.earlyExitFee = 0;
        input.liquidationIncentive = 0.05e18;
        input.numBuckets = NUM_BUCKETS;
        input.bucketInterval = INTERVAL;
        input.fixedRiskPremiumOracle = address(risk);
        input.floatingRiskPremiumOracle = address(risk);
        input.minCollateral = 1;
        input.rateConvention = Types.RateConvention.Cumulative;
        input.deadline = type(uint256).max;
        (marketId,) = MMBurnCreateMarket.create(SwapCore(address(core)), input);

        // Direct LP supplies pool capital straight to SwapCore — no vault, no adapter.
        token.mintOwner(lp, LP_SUPPLY);
        vm.startPrank(lp);
        token.approve(address(core), type(uint256).max);
        core.supplyCollateral(marketId, LP_SUPPLY, lp, 0);
        vm.stopPrank();

        token.mintOwner(oldBuyer, 20_000_000e6);
        token.mintOwner(activeBuyer, 20_000_000e6);
        vm.prank(oldBuyer);
        token.approve(address(core), type(uint256).max);
        vm.prank(activeBuyer);
        token.approve(address(core), type(uint256).max);

        uint256 rem = block.timestamp % INTERVAL;
        if (rem != 0) vm.warp(block.timestamp + INTERVAL - rem);
    }

    function _buy(address who) internal returns (bytes32) {
        vm.prank(who);
        return core.buySwap(marketId, notionalAmt, who, type(int256).max, 0, type(uint256).max);
    }

    function _exit(bytes32 sid) internal {
        Types.ExitRequest[] memory req = new Types.ExitRequest[](1);
        req[0] = Types.ExitRequest(sid, 0);
        vm.prank(activeBuyer);
        core.exitSwapEarly(req, activeBuyer);
    }

    function _settle(bytes32 sid) internal {
        bytes32[] memory batch = new bytes32[](1);
        batch[0] = sid;
        core.makePayment(batch);
    }

    function _entryAndRate(bytes32 sid) internal view returns (uint256 entry, int256 rate_) {
        Types.SwapPosition memory p = core.getSwapPosition(sid);
        return (p.entryTimestamp, p.baseRate);
    }

    function _buildCollision() internal returns (bytes32 oldId, bytes32 activeId, uint256 activeEntry) {
        oldId = _buy(oldBuyer);
        (uint256 oldEntry, int256 oldRate) = _entryAndRate(oldId);

        // Snapshot a real maturity index but deliberately leave the old swap unsettled.
        vm.warp(oldEntry + TERM);
        core.updateMarketRateIndex(marketId);

        // One full physical bucket cycle later, a fresh position reuses the old swap's bucket slot.
        vm.warp(oldEntry + uint256(NUM_BUCKETS) * INTERVAL);
        activeId = _buy(activeBuyer);
        (uint256 entry, int256 activeRate) = _entryAndRate(activeId);
        activeEntry = entry;
        uint256 oldBucket = Utils.getBucketId(oldEntry, oldRate, INTERVAL, NUM_BUCKETS, Types.RateConvention.Cumulative);
        uint256 activeBucket =
            Utils.getBucketId(activeEntry, activeRate, INTERVAL, NUM_BUCKETS, Types.RateConvention.Cumulative);
        assertEq(activeBucket, oldBucket, "expired and live epochs collide modulo the cycle");
        assertEq(core.bucketAt(marketId, oldBucket).lpNotional, 2 * notionalAmt);
    }

    struct RunResult {
        uint256 burnC;
        uint256 virtC;
    }

    function _run(int256 exitBase, string memory tag) internal returns (RunResult memory r) {
        (bytes32 oldId, bytes32 activeId, uint256 activeEntry) = _buildCollision();

        vm.warp(activeEntry + 1 hours);
        base.setValue(exitBase);

        // The POISONED ordering is no longer reachable. exitSwapEarly carries the same E415
        // expired-unsettled gate as the LP paths, so the live swap cannot be exited while the matured
        // bystander shares its bucket — the mispriced state this file was built to measure cannot be
        // entered from the early-exit path at all. The no-skim property is now structural rather than
        // a measured inequality, which is why there is no poisoned arm left to compare against.
        Types.ExitRequest[] memory req = new Types.ExitRequest[](1);
        req[0] = Types.ExitRequest(activeId, 0);
        vm.prank(activeBuyer);
        vm.expectRevert(Errors.E415.selector);
        core.exitSwapEarly(req, activeBuyer);

        // CONTROL: settle the bystander FIRST (bucket now homogeneous), then exit the live swap. The
        // gate forces every caller onto exactly this ordering.
        _settle(oldId);
        _exit(activeId);
        r.burnC = core.getPoolBurnPrice(marketId);
        r.virtC = core.getVirtualSharePrice(marketId, Types.PriceMode.Conservative);

        emit log_string("================================================");
        emit log_string(tag);
        emit log_named_uint("direct-LP burn   (forced honest ordering)", r.burnC);
        emit log_named_uint("adapter virt-cons(forced honest ordering)", r.virtC);

        assertGt(r.burnC, 0, "burn price sane");
        assertGt(r.virtC, 0, "adapter conservative NAV sane");
    }

    // ─────────────────────────────────────────────────────────────────────────────────────────
    // CORE REGRESSION — a mixed-maturity forced exit could price the direct-LP burn (Stack B) or the
    // adapter conservative NAV (Stack A) ABOVE its honest, bystander-settled-first control.
    // Above-control == under-reservation == a withdrawing LP over-extracts from the LPs who stay.
    //
    // This was previously enforced by measurement: the fail-closed homogeneity gate made the
    // poisoned arm over-reserve rather than under-reserve, and these tests asserted
    // poisoned <= control. Ungating PoolInternalsLib.vestSettlementJump made _baseFlat and _baseLow
    // fail, at poisoned-above-control of +9.09e14/share (~45,439 tokens on this 50M pool) at
    // base 0.05e18 and +1.15e16/share (~574,089 tokens) at base 0.001e18.
    //
    // It is now enforced by construction: the E415 gate on exitSwapEarly makes the poisoned ordering
    // revert, so there is no mispriced burn to compare. Each case below asserts the refusal and then
    // exercises the forced-honest ordering across the rate configs that used to be skim witnesses.
    // ─────────────────────────────────────────────────────────────────────────────────────────

    function test_noSkim_baseHigh() public {
        _run(1e18, "no-skim: base -> 1e18 at exit (POC config; benign over-reserve when ungated)");
    }

    function test_noSkim_baseFlat() public {
        _run(0.05e18, "no-skim: base flat 0.05e18 at exit (skim witness when ungated)");
    }

    function test_noSkim_baseLow() public {
        _run(0.001e18, "no-skim: base -> 0.001e18 at exit (skim witness when ungated)");
    }

    // ─────────────────────────────────────────────────────────────────────────────────────────
    // NOTIONAL SCALING — the fail-closed reserve withheld ~the forced-exited swap's own pool
    // backing, making the transient exiting-LP haircut LINEAR in that swap's notional. Measured on
    // this 50M pool when the poisoned ordering was still reachable:
    //   notional 20B (~400x pool) -> 6.000% | 2B -> 0.600% | 200M -> 0.060% | 20M -> 0.006%
    // The haircut is gone from this path with the poisoned ordering closed — it survives only on the
    // liquidation route, which cannot be gated (VestMixedMaturityBucket arm (4)). These cases now pin
    // that the gate holds at every notional scale, including swaps far larger than the pool.
    // ─────────────────────────────────────────────────────────────────────────────────────────

    function test_haircutScaling_20B() public {
        // notionalAmt defaults to 20B (NOTIONAL) — the POC's ~400x-oversized swap.
        _run(0.05e18, "notional scaling: 20B (~400x pool)");
    }

    function test_haircutScaling_2B() public {
        notionalAmt = 2_000_000_000e6;
        _run(0.05e18, "notional scaling: 2B (~40x pool)");
    }

    function test_haircutScaling_200M() public {
        notionalAmt = 200_000_000e6;
        _run(0.05e18, "notional scaling: 200M (~4x pool)");
    }

    function test_haircutScaling_20M() public {
        notionalAmt = 20_000_000e6;
        _run(0.05e18, "notional scaling: 20M (~0.4x pool)");
    }
}
