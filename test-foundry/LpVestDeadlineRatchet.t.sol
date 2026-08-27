// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/interfaces/Types.sol";
import "../contracts/lib/Views.sol";

/// @title LpVestDeadlineRatchetTest
/// @notice Finding M-20 — "Top-ups can shorten active LP profit vests".
///
///         `supplyCollateral` stamps `vestEndTimestamp = now + admin.lpProfitVestSeconds()`.
///         `lpProfitVestSeconds` is read live and is timelock-adjustable in BOTH directions,
///         so before the fix a dust top-up made after a legitimate duration DECREASE replaced
///         the deadline protecting an LP's whole aggregate position with an earlier one. Once
///         that short deadline passed, `withdrawCollateral` no longer applied the entry-price
///         cap and the LP could pull still-protected profit out of the co-LPs' claim.
///
///         The fix ratchets the deadline forward only for a still-vesting nonzero position:
///         `vestEnd = max(vestEnd, now + lpProfitVestSeconds())`. These tests pin both halves —
///         the old protection survives a top-up, and a new window still gets the live duration.
contract LpVestDeadlineRatchetTest is BaseTest {
    // Fixed origin so multi-warp tests reason from a stable base (see LpProfitVest.t.sol).
    uint256 internal constant SETUP_TIME = 1_900_000_000;

    uint256 internal constant TIMELOCK = 3 days;
    uint256 internal constant LONG_VEST = 7 days;
    uint256 internal constant MID_VEST = 4 days;
    uint256 internal constant SHORT_VEST = 1 hours;

    uint256 internal constant LP_AMOUNT = 1_000_000e6;
    uint256 internal constant DUST_TOP_UP = 1e6;
    uint256 internal constant NOTIONAL = 100_000e6;

    Views internal views_;

    function setUp() public override {
        vm.warp(SETUP_TIME);
        super.setUp();
        views_ = new Views(address(swapCore));
    }

    // ── Helpers ─────────────────────────────────────────────────────────────

    /// @notice Queue + activate a new vest duration (3-day Admin timelock).
    function _setLpProfitVestSeconds(uint256 newValue) internal {
        admin.queueLpProfitVestSeconds(newValue);
        vm.warp(block.timestamp + TIMELOCK);
        admin.activateLpProfitVestSeconds();
    }

    // ════════════════════════════════════════════════════════════════════════
    // 1. The deadline never moves backward
    // ════════════════════════════════════════════════════════════════════════

    /// @notice M-20 regression: a mid-vest top-up made after a duration DECREASE
    ///         must not pull the active deadline in.
    function test_m20_topUpAfterDecrease_cannotShortenActiveVest() public {
        _setLpProfitVestSeconds(LONG_VEST);

        // Queue the decrease, then deposit while the long duration is still live so
        // the position carries the old, longer deadline into the policy change.
        admin.queueLpProfitVestSeconds(SHORT_VEST);
        uint256 activationTime = admin.pendingLpProfitVestSecondsActivationTime();
        vm.warp(activationTime - 1 hours);

        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        uint64 oldVestEnd = swapCore.getLpPosition(fixedMarketId, lp1).vestEndTimestamp;
        assertEq(oldVestEnd, block.timestamp + LONG_VEST, "sanity: position carries the 7d deadline");

        // Activation alone must not rewrite the stored deadline.
        vm.warp(activationTime);
        admin.activateLpProfitVestSeconds();
        assertEq(admin.lpProfitVestSeconds(), SHORT_VEST, "sanity: short duration is live");
        assertEq(
            swapCore.getLpPosition(fixedMarketId, lp1).vestEndTimestamp,
            oldVestEnd,
            "activation must leave the stored deadline alone"
        );

        // The exploit primitive: a one-USDC top-up of the vesting position.
        _supplyCollateral(lp1, fixedMarketId, DUST_TOP_UP);

        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, lp1);
        assertEq(pos.vestEndTimestamp, oldVestEnd, "top-up must not shorten the active vest");
        assertGt(pos.vestEndTimestamp, block.timestamp + SHORT_VEST, "deadline must beat the shortened window");
    }

    /// @notice The ratchet is one-directional, not frozen: a mid-vest top-up after a
    ///         duration INCREASE still extends to the full new window.
    function test_topUpAfterIncrease_extendsToFullNewWindow() public {
        _setLpProfitVestSeconds(MID_VEST);

        // Deposit under the 4d duration, then activate 7d while that vest is still
        // running (the 3d timelock is shorter than the 4d window).
        admin.queueLpProfitVestSeconds(LONG_VEST);
        uint256 activationTime = admin.pendingLpProfitVestSecondsActivationTime();

        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        uint64 oldVestEnd = swapCore.getLpPosition(fixedMarketId, lp1).vestEndTimestamp;

        vm.warp(activationTime);
        admin.activateLpProfitVestSeconds();
        assertGt(oldVestEnd, block.timestamp, "sanity: original vest still active at activation");

        _supplyCollateral(lp1, fixedMarketId, DUST_TOP_UP);

        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, lp1);
        assertEq(pos.vestEndTimestamp, block.timestamp + LONG_VEST, "top-up gets the full new window");
        assertGt(pos.vestEndTimestamp, oldVestEnd, "deadline extends");
    }

    /// @notice A shortened duration still applies to windows that open AFTER it —
    ///         the fix is not a blanket freeze on the parameter.
    function test_decreaseAppliesToNewWindowAfterVestExpiry() public {
        _setLpProfitVestSeconds(LONG_VEST);
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        uint64 oldVestEnd = swapCore.getLpPosition(fixedMarketId, lp1).vestEndTimestamp;

        _setLpProfitVestSeconds(SHORT_VEST);

        // Let the old window lapse: the position is no longer protected, so the next
        // deposit legitimately opens a fresh window under the live (short) duration.
        vm.warp(uint256(oldVestEnd) + 1);
        vm.roll(block.number + 1);
        _supplyCollateral(lp1, fixedMarketId, DUST_TOP_UP);

        assertEq(
            swapCore.getLpPosition(fixedMarketId, lp1).vestEndTimestamp,
            block.timestamp + SHORT_VEST,
            "expired vest refreshes to the live short duration"
        );
    }

    /// @notice Same for a position that fully exited: the stale deadline is not carried
    ///         forward onto fresh capital, which anchors at today's price instead.
    function test_decreaseAppliesToNewWindowAfterFullExit() public {
        _setLpProfitVestSeconds(LONG_VEST);
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        uint64 oldVestEnd = swapCore.getLpPosition(fixedMarketId, lp1).vestEndTimestamp;

        vm.roll(block.number + 1);
        vm.prank(lp1);
        swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp1, lp1, 0, 0);
        assertEq(swapCore.getLpShares(fixedMarketId, lp1), 0, "sanity: fully exited");

        _setLpProfitVestSeconds(SHORT_VEST);
        assertGt(oldVestEnd, block.timestamp, "sanity: stale deadline still in the future");

        vm.roll(block.number + 1);
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);

        assertEq(
            swapCore.getLpPosition(fixedMarketId, lp1).vestEndTimestamp,
            block.timestamp + SHORT_VEST,
            "zero-share position opens a fresh window at the live duration"
        );
    }

    // ════════════════════════════════════════════════════════════════════════
    // 2. Economic consequence: protected profit stays protected
    // ════════════════════════════════════════════════════════════════════════

    /// @notice End-to-end M-20: after the decrease + dust top-up, the LP reaches the
    ///         would-be shortened deadline with a favorable mark — and the cap still
    ///         binds, so it cannot realize more than its principal out of the co-LP's
    ///         claim. Before the fix the cap was inactive here and the surplus was
    ///         withdrawable.
    function test_m20_shortenedDeadlineDoesNotReleaseProtectedProfit() public {
        _setLpProfitVestSeconds(LONG_VEST);

        admin.queueLpProfitVestSeconds(SHORT_VEST);
        uint256 activationTime = admin.pendingLpProfitVestSecondsActivationTime();

        // Open positions and the swap shortly before activation, so nothing expires
        // while we wait out the timelock (expired-unsettled swaps freeze LP ops, E415).
        vm.warp(activationTime - 1 hours);
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _supplyCollateral(lp2, fixedMarketId, LP_AMOUNT);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);

        uint64 oldVestEnd = swapCore.getLpPosition(fixedMarketId, lp1).vestEndTimestamp;

        vm.warp(activationTime);
        admin.activateLpProfitVestSeconds();

        // Attacker's move: dust top-up intended to restamp the aggregate deadline.
        _supplyCollateral(lp1, fixedMarketId, DUST_TOP_UP);
        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, lp1);
        assertEq(pos.vestEndTimestamp, oldVestEnd, "deadline held at the original 7d stamp");

        // Favorable mark for the BUY_FIXED pool (lower reference rate => LP pays less
        // floating), realized right at the shortened deadline the attacker was aiming for.
        _setOracleRate(referenceRateOracle, 0.001e18);
        vm.warp(activationTime + SHORT_VEST);
        vm.roll(block.number + 1);

        assertLt(block.timestamp, oldVestEnd, "the original vest is still running");
        assertGt(swapCore.getPoolBurnPrice(fixedMarketId), pos.entryPrice, "fixture has protected LP profit");

        (, , bool capActive) = views_.getLpVestState(fixedMarketId, lp1);
        assertTrue(capActive, "cap must still bind past the would-be shortened deadline");

        // Partial exit (lp2 is a co-LP and a swap is open, so stay clear of the
        // last-LP and available-collateral guards).
        vm.prank(lp1);
        uint256 received = swapCore.withdrawCollateral(fixedMarketId, 50_000e6, lp1, lp1, 0, 0);

        // Everything lp1 can realize — what it just took out plus what its remaining
        // shares are worth — is still floored at its own contributed principal. The
        // co-LP's protected surplus is untouched (allow 1 wei of burn-rounding dust).
        uint256 realizable = received + swapCore.getLpValue(fixedMarketId, lp1);
        assertLe(realizable, LP_AMOUNT + DUST_TOP_UP + 1, "cap still floors lp1 at its principal");
    }
}
