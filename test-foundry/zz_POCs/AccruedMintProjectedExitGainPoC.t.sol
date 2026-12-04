pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import { console } from "forge-std/console.sol";
import { Errors } from "../../contracts/lib/Errors.sol";

/// @notice Regression proving the accrued-vs-fair vesting-basis finding is CLOSED.
///
/// The exploit: a pool-favorable projected remaining leg is priced into the FAIR mark but not into
/// the accrued-basis LP mint price. The old vesting hook sized the withheld jump against fair alone,
/// so this gain crystallized at a voluntary early exit with NOTHING reserved (`booked == 0`) — a JIT
/// LP depositing an instant before the exit minted at the accrued price and skimmed the gain after
/// the 12h profit vest. The differential below (attack ordering: deposit-then-exit; control ordering:
/// exit-then-deposit) measured the skim; on the vulnerable code `orderingGain > 300_000e6` and the
/// attacker's gain exactly equalled the incumbent's loss.
///
/// The fix sizes the jump against min(accrued, fair). This test asserts the POST-fix behavior:
///   1. the projected gain IS now reserved (`booked > 0`),
///   2. the ordering advantage collapses to dust (the attacker captures ~nothing),
///   3. the incumbent is not diluted by the attacker's ordering.
///
/// The reserve is drained (advance past the drip horizon) before each last-LP incumbent withdrawal:
/// on the fixed code the booked reserve otherwise trips the E419 orphan-guard mid-drip — itself a
/// consequence of the fix (no reserve existed pre-fix), but it would mask the value assertions.
contract AccruedMintProjectedExitGainPoC is BaseTest {
    event EarlyExitValueVested(bytes32 indexed marketId, bytes32 indexed swapId, uint256 amount, uint64 dripEnd);

    MockOracle internal refO;
    MockOracle internal fixedO;
    MockOracle internal floatingO;
    MockOracle internal riskO;
    bytes32 internal mkt;

    uint32 internal constant TERM = 90 days;
    uint32 internal constant NUM_BUCKETS = 25;
    uint32 internal constant BUCKET_INTERVAL = (TERM + 5) / 6;

    function setUp() public override {
        super.setUp();
        refO = new MockOracle();
        fixedO = new MockOracle();
        floatingO = new MockOracle();
        riskO = new MockOracle();

        refO.setValue(0.10e18);
        fixedO.setValue(0.10e18);
        fixedO.setCompoundedQuote(true);
        floatingO.setValue(0.10e18);
        riskO.setValue(0);

        (mkt,) = swapCore.createMarket(
            address(refO),
            address(fixedO),
            address(floatingO),
            address(token),
            3.5e18,
            TERM,
            0,
            0.9e18,
            0,
            true,
            0,
            0.02e18,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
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

        _supplyCollateral(lp1, mkt, 1_000_000e6);
    }

    function _exit(bytes32 id) internal {
        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({ swapId: id, minExitAmount: 0 });
        vm.prank(buyer1);
        swapCore.exitSwapEarly(requests, buyer1);
    }

    function _booked() internal returns (uint256 amount) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 3 && logs[i].topics[0] == EarlyExitValueVested.selector) {
                (amount,) = abi.decode(logs[i].data, (uint256, uint64));
            }
        }
    }

    function _withdrawAll(address lp) internal returns (uint256 amount) {
        vm.prank(lp);
        amount = swapCore.withdrawCollateral(mkt, type(uint256).max, lp, lp, 0, 0);
    }

    function test_jitLpCapturesProjectedGainRealizedByEarlyExit() public {
        bytes32 id = _buySwap(buyer1, mkt, 100_000_000e6);
        (uint256 buyerCollateral,,,) = _getSwapState(id);
        refO.setValue(0.05e18);
        _advanceTime(1 days);
        // The remaining floating projection moves below the fixed rate, making the
        // buyer's voluntary close crystallize a pool-favorable remaining payment.
        fixedO.setValue(0.05e18);
        swapCore.updateMarketRateIndex(mkt);

        uint256 deposit = 1_000_000e6;
        uint256 snapshot = vm.snapshotState();

        (, uint256 accruedMint) = swapCore.getPoolMintAndBurnPrice(mkt);
        uint256 fairBefore = swapCore.getVirtualSharePrice(mkt, Types.PriceMode.Fair);
        assertGt(fairBefore, accruedMint, "projected pool gain must be absent from mint price");
        vm.expectRevert(Errors.E507.selector);
        swapCore.liquidateSwap(id);

        // Attack ordering: deposit immediately before the buyer's public early-exit call.
        _supplyCollateral(lp3, mkt, deposit);
        uint256 mintedShares = swapCore.getLpShares(mkt, lp3);
        (, uint256 collateralBeforeExit,) = _getPoolMetrics(mkt);
        vm.recordLogs();
        _exit(id);
        uint256 booked = _booked();
        (, uint256 collateralAfterExit,) = _getPoolMetrics(mkt);
        uint256 priceAfterExit = swapCore.getPoolSharePrice(mkt);
        // Attacker withdraws right after the 12h profit vest — the exploit's timeline.
        _advanceTime(admin.lpProfitVestSeconds() + 1);
        vm.roll(block.number + 1);
        uint256 attackOut = _withdrawAll(lp3);
        // Drain the reserve before the last-LP incumbent exit (else E419 fires on the now-booked
        // reserve — itself a post-fix effect, but it would mask the value comparison).
        _advanceTime(TERM);
        vm.roll(block.number + 1);
        uint256 incumbentAttackOut = _withdrawAll(lp1);

        // Control ordering: the same early exit happens first, so the new LP buys the
        // already-realized gain at the idle pool's book value rather than capturing it.
        require(vm.revertToState(snapshot), "snapshot");
        _exit(id);
        _supplyCollateral(lp3, mkt, deposit);
        _advanceTime(admin.lpProfitVestSeconds() + 1);
        vm.roll(block.number + 1);
        uint256 controlOut = _withdrawAll(lp3);
        _advanceTime(TERM);
        vm.roll(block.number + 1);
        uint256 incumbentControlOut = _withdrawAll(lp1);

        // (1) The projected pool-favorable gain is now RESERVED, not credited straight to NAV.
        //     (Vulnerable code booked 0 here.) The reserve is on the order of the crystallized
        //     remaining leg — far above any fee-only sizing (fees are zero in this market).
        assertGt(booked, 300_000e6, "projected settlement gain was NOT reserved (finding not fixed)");
        // The early exit still realizes the full buyer collateral into the pool — the reserve only
        // shifts LP-side recognition timing; no tokens are withheld from totalCollateral.
        assertEq(collateralAfterExit - collateralBeforeExit, buyerCollateral, "early exit did not realize buyer collateral");

        // (2) NEITHER ordering lets the JIT depositor profit — the exploit is closed symmetrically.
        //     Attack ordering (deposit-then-exit, withdraw after the 12h vest — the exploit timeline):
        //     the crystallized gain is withheld in the reserve, which drips over the horizon rather
        //     than the 12h vest, so the attacker recovers ~its deposit. The residual is drip
        //     legitimately earned during the 12h it actually bore pool risk — it cannot be collected
        //     early, since the profit-vest window burns at min(current, entry) throughout. On the
        //     vulnerable code this withdrawal returned the deposit PLUS a >300_000e6 (>30%) skim.
        //
        //     Threshold re-based from 0.5% when PoolInternalsLib.MAX_VEST_DRIP capped the horizon at
        //     30d: a shorter horizon drips faster, so the same 12h hold collects more. Measured
        //     +0.19% uncapped (~89d) vs +0.57% at the 30d cap. 1% keeps margin over the capped value
        //     while staying ~30x below the >30% skim this test exists to catch; assertion (3) below
        //     is the one that detects the finding's actual signature (attacker gain == incumbent
        //     loss), and it is unchanged.
        assertLe(attackOut, deposit + deposit / 100, "attacker profited from the pre-exit deposit (finding not fixed)");
        //     Control ordering (exit-then-deposit): entering the reserve-live pool at raw NAV and
        //     leaving mid-drip is a loss, never a gain — the anti-skim mint pricing at work.
        assertLe(controlOut, deposit + deposit / 200, "post-exit depositor profited (finding not fixed)");

        // (3) The incumbent that bore the exposure keeps the crystallized value (forfeit == avoided
        //     loss): it recovers at least its principal in both orderings once the reserve drains,
        //     i.e. it is never diluted BELOW principal by the attacker's pre-exit deposit. (The two
        //     orderings legitimately differ in absolute amount — in the attack ordering the attacker
        //     is a genuine co-LP at the exit instant and shares the drip; in control the incumbent is
        //     alone. Neither lets the attacker profit, which is what (2) pins.)
        assertGe(incumbentAttackOut, 1_000_000e6 - 1e6, "incumbent diluted below principal (attack ordering)");
        assertGe(incumbentControlOut, 1_000_000e6 - 1e6, "incumbent diluted below principal (control ordering)");

        console.log("accrued mint / fair", accruedMint, fairBefore);
        console.log("buyer collateral realized", buyerCollateral);
        console.log("minted shares", mintedShares);
        console.log("vesting booked", booked);
        console.log("share price after exit", priceAfterExit);
        console.log("attack out / deposit", attackOut, deposit);
        console.log("control out / deposit", controlOut, deposit);
        console.log("incumbent attack / control", incumbentAttackOut, incumbentControlOut);
    }
}
