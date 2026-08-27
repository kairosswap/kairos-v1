// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Admin} from "../contracts/Admin.sol";
import {SwapCore} from "../contracts/SwapCore.sol";
import {Types} from "../contracts/interfaces/Types.sol";
import {Utils} from "../contracts/lib/Utils.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockOracle} from "./mocks/MockOracle.sol";

/// @dev DIRECT-LP burn-path witness for the mixed-maturity forced-exit vesting mispricing.
///      Same bucket-collision construction as the adapter POC, but the LP capital is supplied
///      DIRECTLY to SwapCore (no vault/adapter), and the measured quantity is `getPoolBurnPrice`
///      — the exact price `withdrawCollateral` burns at. For each rate config we compare the
///      POISONED path (exit the live swap while a matured bystander shares its bucket, then settle
///      the bystander so E415 lifts) against an identical-state CONTROL (settle the bystander first,
///      then exit) and report:
///        burn delta   = direct-LP burn-price skew         (Stack B)
///        virt delta   = adapter conservative-NAV skew      (Stack A)
///      Both paths end in the same physical pool (both swaps gone, same timestamp), so any delta is
///      purely the vesting reserve mis-size. Run on dev (mispriced) and on the fix branch.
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

    function _delta(string memory tag, uint256 poisoned, uint256 control) internal {
        if (poisoned >= control) {
            emit log_named_uint(string.concat(tag, " (poisoned ABOVE control by)"), poisoned - control);
        } else {
            emit log_named_uint(string.concat(tag, " (poisoned BELOW control by)"), control - poisoned);
        }
    }

    /// @dev Tolerance (wei of WAD share price) below which a poisoned/control gap is rounding noise.
    ///      Real dev skims in this construction are 9e14–1.1e16 — six-plus orders of magnitude above.
    uint256 internal constant SKIM_TOL = 1e9;

    struct RunResult {
        uint256 burnP;
        uint256 burnC;
        uint256 virtP;
        uint256 virtC;
        uint256 shares;
    }

    function _run(int256 exitBase, string memory tag) internal returns (RunResult memory r) {
        (bytes32 oldId, bytes32 activeId, uint256 activeEntry) = _buildCollision();

        vm.warp(activeEntry + 1 hours);
        base.setValue(exitBase);
        r.shares = core.poolShares(marketId);

        uint256 snap = vm.snapshotState();

        // POISONED: exit the live swap while the matured bystander still shares its bucket, then
        // settle the bystander so E415 lifts and a direct LP could withdraw.
        _exit(activeId);
        _settle(oldId);
        r.burnP = core.getPoolBurnPrice(marketId);
        r.virtP = core.getVirtualSharePrice(marketId, Types.PriceMode.Conservative);

        require(vm.revertToState(snap), "restore failed");

        // CONTROL: settle the bystander FIRST (bucket now homogeneous), then exit the live swap.
        _settle(oldId);
        _exit(activeId);
        r.burnC = core.getPoolBurnPrice(marketId);
        r.virtC = core.getVirtualSharePrice(marketId, Types.PriceMode.Conservative);

        emit log_string("================================================");
        emit log_string(tag);
        emit log_named_uint("direct-LP burn  poisoned ", r.burnP);
        emit log_named_uint("direct-LP burn  control  ", r.burnC);
        _delta("direct-LP burn delta", r.burnP, r.burnC);
        // Token impact if the whole pool withdrew at the poisoned vs honest burn price.
        if (r.burnP >= r.burnC) {
            emit log_named_uint("burn token impact (LP over-extracts)", ((r.burnP - r.burnC) * r.shares) / 1e18);
        } else {
            emit log_named_uint("burn token impact (LP shortchanged) ", ((r.burnC - r.burnP) * r.shares) / 1e18);
        }
        emit log_named_uint("adapter virt-cons poisoned", r.virtP);
        emit log_named_uint("adapter virt-cons control ", r.virtC);
        _delta("adapter virt-cons delta", r.virtP, r.virtC);

        assertGt(r.burnP, 0, "burn price sane");
        assertGt(r.burnC, 0, "control burn price sane");
    }

    // ─────────────────────────────────────────────────────────────────────────────────────────
    // CORE REGRESSION — the fail-closed gate can only OVER-reserve, so a mixed-maturity forced
    // exit can never price the direct-LP burn (Stack B) or the adapter conservative NAV (Stack A)
    // ABOVE its honest, bystander-settled-first control. Above-control == under-reservation == a
    // withdrawing LP over-extracts from the LPs who stay (a skim).
    //
    // dev-fails / branch-passes: reverting PoolInternalsLib.vestSettlementJump to the ungated
    // measurement makes _baseFlat and _baseLow fail here — measured poisoned-above-control:
    //   base 0.05e18 : +9.09e14/share  (~45,439 tokens on this 50M pool)
    //   base 0.001e18: +1.15e16/share  (~574,089 tokens)
    // The POC's base=1e18 config lands in the benign over-reserve direction on dev too, so it is
    // NOT the skim witness — _baseFlat / _baseLow are.
    // ─────────────────────────────────────────────────────────────────────────────────────────

    function _assertNoSkim(RunResult memory r) internal {
        assertLe(r.burnP, r.burnC + SKIM_TOL, "REGRESSION: mixed-maturity exit inflates direct-LP burn above honest");
        assertLe(r.virtP, r.virtC + SKIM_TOL, "REGRESSION: mixed-maturity exit inflates adapter conservative NAV above honest");
    }

    function test_noSkim_baseHigh() public {
        _assertNoSkim(_run(1e18, "no-skim: base -> 1e18 at exit (POC config; benign over-reserve on dev)"));
    }

    function test_noSkim_baseFlat() public {
        _assertNoSkim(_run(0.05e18, "no-skim: base flat 0.05e18 at exit (dev skim witness)"));
    }

    function test_noSkim_baseLow() public {
        _assertNoSkim(_run(0.001e18, "no-skim: base -> 0.001e18 at exit (dev skim witness)"));
    }

    // ─────────────────────────────────────────────────────────────────────────────────────────
    // CHARACTERIZATION — the fail-closed reserve withholds ~the forced-exited swap's own pool
    // backing, so the transient exiting-LP haircut is LINEAR in that swap's notional. Measured on
    // this 50M pool (poisoned-below-control, i.e. the pool-favorable direction):
    //   notional 20B (~400x pool) -> 6.000% | 2B -> 0.600% | 200M -> 0.060% | 20M -> 0.006%
    // The 6% in the POC is purely its ~400x-oversized swap; at sane utilization it is basis points.
    // Each case still satisfies the no-skim invariant (poisoned <= control).
    // ─────────────────────────────────────────────────────────────────────────────────────────

    function test_haircutScaling_20B() public {
        // notionalAmt defaults to 20B (NOTIONAL) — the POC's ~400x-oversized swap.
        _assertNoSkim(_run(0.05e18, "haircut scaling: notional 20B (~400x pool)"));
    }

    function test_haircutScaling_2B() public {
        notionalAmt = 2_000_000_000e6;
        _assertNoSkim(_run(0.05e18, "haircut scaling: notional 2B (~40x pool)"));
    }

    function test_haircutScaling_200M() public {
        notionalAmt = 200_000_000e6;
        _assertNoSkim(_run(0.05e18, "haircut scaling: notional 200M (~4x pool)"));
    }

    function test_haircutScaling_20M() public {
        notionalAmt = 20_000_000e6;
        RunResult memory r = _run(0.05e18, "haircut scaling: notional 20M (~0.4x pool)");
        _assertNoSkim(r);
        // At sub-pool notional the fail-closed haircut is basis points, not the POC's 6%.
        assertLt(r.burnC - r.burnP, 1e15, "sane-notional haircut should be < 0.1% of share price");
    }
}
