// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { VirtualShareLib } from "../contracts/lib/VirtualShareLib.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice SwapCore.withdrawCollateralWithValuation — the single-valuation withdrawal the vault
///         adapter rides — burns exactly what withdrawCollateral burns, reports the remaining
///         position at the fold's reported-mark bound (the mark realAssets() reads on a point-bracketed
///         book, above it on a bracketed one), carries the same entry checks, and runs the
///         forced-exit policy on the permissionless flag. The guards' economics are pinned by the
///         adapter suites (MarketAdapterVestGuard, MarketAdapterLiquidationForceDeallocate,
///         MarketAdapterBoundedPriceForceDeallocate, MarketAdapterVestingReserveNav,
///         MarketAdapterForceDeallocateLeakBoundary); this suite pins the entry point itself, the
///         one guard whose reading changed with the fold — the liquidation gap is judged on the
///         fold's brackets (accrued lower vs fair upper), not on the exact netted marks, so a gap
///         the exact marks show but the brackets do not leaves the exit open — and the leak guard's
///         two edges through the entry: a bracketed book with a co-LP is refused, a sole LP is exempt.
contract AdapterWithdrawSingleFoldTest is BaseTest {
    uint256 internal constant LP_AMT = 1_000_000e6;
    uint256 internal constant NOTIONAL = 5_000_000e6;
    uint256 internal constant PARTIAL = 300_000e6;
    /// @dev Must match VirtualShareLib.LIQ_GAP_TOLERANCE. Deliberately a LITERAL, not a read of the
    ///      constant: every use below is a precondition (`assertGt(accruedOnly, fair + LIQ_GAP_TOL)`),
    ///      so a value that tracked the library would move with it and a drift — lowering it to 0 in
    ///      particular — would break no test. `test_liqGapToleranceIsPinned` fails on any change.
    uint256 internal constant LIQ_GAP_TOL = 1e9;

    // A 12x SpotRate market whose one bucket holds two cohorts 15 days apart: the corner
    // enumeration brackets both marks at the full aggregate-collateral width, so the exact marks
    // can gap while the brackets overlap.
    uint32 internal constant LONG_TERM = 365 days;
    uint32 internal constant LONG_INTERVAL = uint32((uint256(LONG_TERM) + 5) / 6);
    uint256 internal constant LONG_LP = 100_000_000e6;
    uint256 internal constant LONG_CO_LP = 10_000_000e6;
    uint256 internal constant LONG_NOTIONAL = 1_000_000_000e6;

    struct Burn {
        uint256 amount;
        uint256 shares;
        uint256 poolShares;
        uint256 poolCollateral;
    }

    function _seedIdle(bytes32 m) internal {
        _supplyCollateral(lp1, m, LP_AMT);
        _supplyCollateral(lp2, m, LP_AMT);
        vm.roll(block.number + 1);
    }

    function _seedActive(bytes32 m, uint256 notional) internal {
        _seedIdle(m);
        _buySwap(buyer1, m, notional);
        _advanceTime(6 hours);
    }

    /// @dev The reference burn on a snapshot, so the same state can be replayed through the new entry.
    function _viaWithdrawCollateral(bytes32 m, uint256 amount) internal returns (Burn memory b) {
        uint256 snap = vm.snapshotState();
        uint256 sharesBefore = swapCore.getLpShares(m, lp1);
        uint256 balBefore = token.balanceOf(lp1);
        vm.prank(lp1);
        b.amount = swapCore.withdrawCollateral(m, amount, lp1, lp1, 0, 0);
        assertEq(token.balanceOf(lp1) - balBefore, b.amount, "reference payout");
        b.shares = sharesBefore - swapCore.getLpShares(m, lp1);
        (b.poolShares, b.poolCollateral,) = swapCore.getPoolMetrics(m);
        require(vm.revertToState(snap), "revert");
    }

    function _viaValued(bytes32 m, uint256 amount, bool permissionless)
        internal
        returns (Burn memory b, uint256 sharesRedeemed, uint256 positionValue)
    {
        return _viaValued(m, amount, permissionless, 0);
    }

    function _viaValued(bytes32 m, uint256 amount, bool permissionless, uint256 leakTolerance)
        internal
        returns (Burn memory b, uint256 sharesRedeemed, uint256 positionValue)
    {
        uint256 sharesBefore = swapCore.getLpShares(m, lp1);
        uint256 balBefore = token.balanceOf(lp1);
        vm.prank(lp1);
        (b.amount, sharesRedeemed, positionValue) =
            swapCore.withdrawCollateralWithValuation(m, amount, 0, 0, permissionless, leakTolerance);
        assertEq(token.balanceOf(lp1) - balBefore, b.amount, "valued payout");
        b.shares = sharesBefore - swapCore.getLpShares(m, lp1);
        (b.poolShares, b.poolCollateral,) = swapCore.getPoolMetrics(m);
    }

    function _assertSameBurn(Burn memory a, Burn memory b) internal pure {
        assertEq(b.amount, a.amount, "amount paid");
        assertEq(b.shares, a.shares, "shares burned");
        assertEq(b.poolShares, a.poolShares, "pool shares after");
        assertEq(b.poolCollateral, a.poolCollateral, "pool collateral after");
    }

    /// @dev What the adapter reports as NAV: shares at the conservative virtual price.
    function _reportedValue(bytes32 m, address lp) internal view returns (uint256) {
        return Math.mulDiv(
            swapCore.getLpShares(m, lp), swapCore.getVirtualSharePrice(m, Types.PriceMode.Conservative), WAD
        );
    }

    /// @dev The exact netted marks the adapter's old gap guard compared.
    function _exactMarks(bytes32 m) internal view returns (uint256 accruedOnly, uint256 fair) {
        accruedOnly = swapCore.getVirtualSharePrice(m, Types.PriceMode.AccruedOnly);
        fair = swapCore.getVirtualSharePrice(m, Types.PriceMode.Fair);
    }

    /// Deterministic pin on the guard's dust threshold. Every other use of LIQ_GAP_TOL in this
    /// suite is a precondition, so a drift would only surface if the fuzzer happened to land a gap
    /// inside the changed band. This fails on the change itself.
    function test_liqGapToleranceIsPinned() public pure {
        assertEq(LIQ_GAP_TOL, VirtualShareLib.LIQ_GAP_TOLERANCE, "LIQ_GAP_TOLERANCE moved");
    }

    // ── One burn implementation ────────────────────────────────────────────

    function test_PartialExitBurnsExactlyWhatWithdrawCollateralBurns_idle() public {
        _seedIdle(fixedMarketId);
        Burn memory ref = _viaWithdrawCollateral(fixedMarketId, PARTIAL);
        (Burn memory got, uint256 redeemed,) = _viaValued(fixedMarketId, PARTIAL, false);
        _assertSameBurn(ref, got);
        assertEq(redeemed, got.shares, "reported burn matches the position delta");
    }

    function test_PartialExitBurnsExactlyWhatWithdrawCollateralBurns_active() public {
        _seedActive(fixedMarketId, NOTIONAL);
        Burn memory ref = _viaWithdrawCollateral(fixedMarketId, PARTIAL);
        (Burn memory got, uint256 redeemed,) = _viaValued(fixedMarketId, PARTIAL, false);
        _assertSameBurn(ref, got);
        assertEq(redeemed, got.shares, "reported burn matches the position delta");
    }

    function test_FullExitSentinelBurnsExactlyWhatWithdrawCollateralBurns_active() public {
        _seedActive(fixedMarketId, NOTIONAL);
        Burn memory ref = _viaWithdrawCollateral(fixedMarketId, type(uint256).max);
        (Burn memory got, uint256 redeemed, uint256 positionValue) =
            _viaValued(fixedMarketId, type(uint256).max, false);
        _assertSameBurn(ref, got);
        assertEq(redeemed, got.shares, "reported burn matches the position delta");
        assertEq(swapCore.getLpShares(fixedMarketId, lp1), 0, "full exit clears the position");
        assertEq(positionValue, 0, "nothing left to report");
    }

    // ── The reported post-withdraw value ─────────────────────────────────

    function test_PositionValueIsTheReportedMark_idle() public {
        _seedIdle(fixedMarketId);
        (,, uint256 positionValue) = _viaValued(fixedMarketId, PARTIAL, false);
        assertEq(
            positionValue, _reportedValue(fixedMarketId, lp1), "idle pool: the fold's value is the reported mark exactly"
        );
    }

    /// A single homogeneous cohort brackets to a point, so the fold's bound is the exact netted
    /// mark and the reported value coincides with the conservative virtual price.
    function test_PositionValueIsTheReportedMark_activeSingleCohort() public {
        _seedActive(fixedMarketId, NOTIONAL);
        (,, uint256 positionValue) = _viaValued(fixedMarketId, PARTIAL, false);
        uint256 reported = _reportedValue(fixedMarketId, lp1);
        assertGe(positionValue, reported, "the fold's bound never under-states the reported mark");
        assertApproxEqRel(positionValue, reported, 1e9, "single cohort: fold value within 1e-9 of the reported mark");
    }

    // ── Entry checks ──────────────────────────────────────────────────────

    function test_RefusesAZeroAmount() public {
        _seedIdle(fixedMarketId);
        vm.prank(lp1);
        vm.expectRevert(Errors.E400.selector);
        swapCore.withdrawCollateralWithValuation(fixedMarketId, 0, 0, 0, false, 0);
    }

    function test_RefusesTheDepositBlock() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMT);
        vm.prank(lp1);
        vm.expectRevert(Errors.E413.selector);
        swapCore.withdrawCollateralWithValuation(fixedMarketId, PARTIAL, 0, 0, false, 0);
    }

    function test_RefusesAnUnknownMarket() public {
        vm.prank(lp1);
        vm.expectRevert(Errors.E300.selector);
        swapCore.withdrawCollateralWithValuation(bytes32("nope"), PARTIAL, 0, 0, false, 0);
    }

    function test_RefusesWhileAnExpiredSwapIsUnsettled() public {
        _seedActive(fixedMarketId, NOTIONAL);
        _advanceTime(DEFAULT_SWAP_TERM);
        vm.prank(lp1);
        vm.expectRevert(Errors.E415.selector);
        swapCore.withdrawCollateralWithValuation(fixedMarketId, PARTIAL, 0, 0, false, 0);
    }

    function test_EmitsTheWithdrawEventForTheCaller() public {
        _seedIdle(fixedMarketId);
        // Idle par book: the burn is PARTIAL at WAD, so every field is known; caller and receiver
        // are the unindexed data the entry point fixes to msg.sender.
        vm.expectEmit(true, true, true, true, address(swapCore));
        emit SwapEvents.CollateralTokenWithdrawn(fixedMarketId, lp1, lp1, lp1, PARTIAL, PARTIAL, WAD, false);
        vm.prank(lp1);
        swapCore.withdrawCollateralWithValuation(fixedMarketId, PARTIAL, 0, 0, false, 0);
    }

    // ── The permissionless flag ───────────────────────────────────────────
    // The floating book keeps the gap guard open (its accrued-only mark sits below fair); the fixed
    // book's accrued-only mark sits a few ppm above fair, which the gap tests use.

    /// The buy's fees lift the burn price above the anchor inside the vest window: a permissionless
    /// exit is refused (E420) while the allocator's goes through at the capped price, and the hatch
    /// reopens once the window expires.
    function test_VestCapClosesOnlyThePermissionlessExit() public {
        _seedIdle(floatingMarketId);
        _buySwap(buyer1, floatingMarketId, NOTIONAL);
        _advanceTime(1 hours);

        Types.LpPosition memory pos = swapCore.getLpPosition(floatingMarketId, lp1);
        uint256 burn = swapCore.getPoolBurnPrice(floatingMarketId);
        assertLt(block.timestamp, pos.vestEndTimestamp, "still inside the vest window");
        assertGt(burn, pos.entryPrice + pos.entryPrice / 1e8, "the surplus must clear the dust band");

        vm.prank(lp1);
        vm.expectRevert(Errors.E420.selector);
        swapCore.withdrawCollateralWithValuation(floatingMarketId, PARTIAL, 0, 0, true, 0);

        uint256 snap = vm.snapshotState();
        Burn memory ref = _viaWithdrawCollateral(floatingMarketId, PARTIAL);
        (Burn memory got,,) = _viaValued(floatingMarketId, PARTIAL, false);
        _assertSameBurn(ref, got);
        assertEq(got.amount, PARTIAL, "the allocator's exit pays the requested amount");
        require(vm.revertToState(snap), "revert");

        vm.warp(pos.vestEndTimestamp);
        (got,,) = _viaValued(floatingMarketId, PARTIAL, true);
        assertEq(got.amount, PARTIAL, "the permissionless exit reopens after the vest");
    }

    // ── Last-LP branches and the slippage params, through the valued entry ──
    // The guards themselves are covered against withdrawCollateral elsewhere (PreviewWithdrawParity).
    // What was untested is reaching them through withdrawCollateralWithValuation: it is the only
    // entry the vault adapter uses, it is the only one that takes maxSharesToRedeem, and it is the
    // only one that can arrive with permissionless = true — where a guard's PRECEDENCE against the
    // forced-exit checks matters and is not exercised anywhere else.

    /// @dev Sole-LP seed: lp1 alone, so the last-LP branches are reachable.
    function _seedSoleLp(bytes32 m) internal {
        _supplyCollateral(lp1, m, LP_AMT);
        vm.roll(block.number + 1);
    }

    function _exitEarly(bytes32 swapId, address buyer) internal {
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });
        vm.prank(buyer);
        swapCore.exitSwapEarly(reqs, buyer);
    }

    /// The sole LP cannot exit past the locked collateral: E405 binds on the valued entry exactly as
    /// it does on withdrawCollateral, and a partial exit at the unlocked balance is admitted. Also
    /// records that the retain-one-share branch is NOT reachable for a sole LP — burning all but one
    /// share still pays out more than `totalCollateral - lockedCollateral`, so E405 fires first.
    function test_LastLpCannotExitPastLockedCollateralThroughTheValuedEntry() public {
        _seedSoleLp(fixedMarketId);
        _buySwap(buyer1, fixedMarketId, NOTIONAL / 5);
        _advanceTime(6 hours);
        vm.warp(swapCore.getLpPosition(fixedMarketId, lp1).vestEndTimestamp);

        (, uint256 total, uint256 locked) = swapCore.getPoolMetrics(fixedMarketId);
        assertGt(locked, 0, "positive control: collateral must be locked for this branch");
        uint256 available = total - locked;

        vm.prank(lp1);
        vm.expectRevert(Errors.E405.selector);
        swapCore.withdrawCollateralWithValuation(fixedMarketId, type(uint256).max, 0, 0, false, 0);

        // Same refusal on the reference entry: the shared body, not an entry-specific check.
        vm.prank(lp1);
        vm.expectRevert(Errors.E405.selector);
        swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp1, lp1, 0, 0);

        Burn memory ref = _viaWithdrawCollateral(fixedMarketId, available);
        (Burn memory got, uint256 sharesRedeemed,) = _viaValued(fixedMarketId, available, false);
        _assertSameBurn(ref, got);
        assertEq(got.amount, available, "a partial exit at the unlocked balance is admitted");
        assertGt(got.poolShares, 0, "shares remain: the sole LP never reaches the retain-one branch");
        assertEq(sharesRedeemed, got.shares, "reported burn matches the share delta");
    }

    /// A capped full exit of the sole LP on an idle pool is refused (E417) through the valued entry,
    /// and — the part no other suite reaches — a PERMISSIONLESS caller is refused by the vest guard
    /// (E420) before ever reaching it. Pins the precedence: the forced-exit checks run on the fold
    /// BEFORE the burn, so E420 shadows E417 whenever the cap clears the dust band.
    function test_LastLpCappedIdleExitRefusesThroughTheValuedEntry() public {
        _seedSoleLp(fixedMarketId);
        bytes32 s = _buySwap(buyer1, fixedMarketId, NOTIONAL / 10);
        _setOracleRate(referenceRateOracle, 0.001e18); // floating << fixed: the close pays the pool
        _advanceTime(1 hours);
        vm.roll(block.number + 1);
        _exitEarly(s, buyer1); // pool goes idle holding an LP-favourable gain, vest still running

        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, lp1);
        (, , uint256 locked) = swapCore.getPoolMetrics(fixedMarketId);
        assertEq(locked, 0, "positive control: the pool must be idle for this branch");
        assertLt(block.timestamp, pos.vestEndTimestamp, "positive control: vest window still open");
        assertGt(swapCore.getPoolBurnPrice(fixedMarketId), pos.entryPrice, "positive control: cap must bind");

        vm.prank(lp1);
        vm.expectRevert(Errors.E417.selector);
        swapCore.withdrawCollateralWithValuation(fixedMarketId, type(uint256).max, 0, 0, false, 0);

        // Permissionless: the vest guard fires first, on the fold, before the burn reaches E417.
        vm.prank(lp1);
        vm.expectRevert(Errors.E420.selector);
        swapCore.withdrawCollateralWithValuation(fixedMarketId, type(uint256).max, 0, 0, true, 0);

        // The vest guards clear at the window — but the settlement reserve the early exit booked
        // outlives it, so the full last-LP exit is still refused, now by E419. The two guards have
        // different horizons (vest window vs drip schedule) and only the reserve survives the first.
        vm.warp(pos.vestEndTimestamp);
        assertGt(swapCore.vestingOutstanding(fixedMarketId), 0, "positive control: reserve still outstanding");
        vm.prank(lp1);
        vm.expectRevert(Errors.E419.selector);
        swapCore.withdrawCollateralWithValuation(fixedMarketId, type(uint256).max, 0, 0, false, 0);

        // Once the drip lands the exit completes, through the permissionless flag as well: every
        // guard on this path is transient, none is an impairment.
        _advanceTime(31 days);
        vm.roll(block.number + 1);
        assertEq(swapCore.vestingOutstanding(fixedMarketId), 0, "positive control: reserve fully dripped");
        (Burn memory got,,) = _viaValued(fixedMarketId, type(uint256).max, true);
        assertGt(got.amount, 0, "the exit completes once the reserve has dripped in");
        assertEq(got.poolShares, 0, "idle full exit sweeps the pool");
    }

    /// minCollateralOut and maxSharesToRedeem are forwarded, not ignored. maxSharesToRedeem has no
    /// withdrawCollateralWithValuation coverage anywhere else, and it is the adapter's only
    /// share-burn bound in partial mode.
    function test_SlippageGuardsBindThroughTheValuedEntry() public {
        _seedActive(fixedMarketId, NOTIONAL);
        vm.warp(swapCore.getLpPosition(fixedMarketId, lp1).vestEndTimestamp);

        Burn memory ref = _viaWithdrawCollateral(fixedMarketId, PARTIAL);
        assertGt(ref.shares, 1, "positive control: the reference burn must move real shares");

        vm.prank(lp1);
        vm.expectRevert(Errors.E412.selector);
        swapCore.withdrawCollateralWithValuation(fixedMarketId, PARTIAL, ref.amount + 1, 0, false, 0);

        vm.prank(lp1);
        vm.expectRevert(Errors.E418.selector);
        swapCore.withdrawCollateralWithValuation(fixedMarketId, PARTIAL, 0, ref.shares - 1, false, 0);

        // At the exact bounds both admit, so the guards are boundary-correct rather than merely on.
        uint256 balBefore = token.balanceOf(lp1);
        vm.prank(lp1);
        (uint256 amount, uint256 sharesRedeemed, ) =
            swapCore.withdrawCollateralWithValuation(fixedMarketId, PARTIAL, ref.amount, ref.shares, false, 0);
        assertEq(amount, ref.amount, "exact minCollateralOut admits");
        assertEq(sharesRedeemed, ref.shares, "exact maxSharesToRedeem admits");
        assertEq(token.balanceOf(lp1) - balBefore, amount, "payout matches the reference burn");
    }

    /// With no vest surplus, no gap, no reserve and a point-bracketed book, the permissionless exit
    /// burns exactly what the allocator's does.
    function test_PermissionlessExitMatchesTheAllocatorExitWhenEveryGuardIsOpen() public {
        _seedActive(floatingMarketId, NOTIONAL);
        vm.warp(swapCore.getLpPosition(floatingMarketId, lp1).vestEndTimestamp);
        (uint256 accruedOnly, uint256 fair) = _exactMarks(floatingMarketId);
        assertLe(accruedOnly, fair, "precondition: the gap guard is open");
        assertFalse(swapCore.anyBucketCapBinds(floatingMarketId), "precondition: no cap binds");

        Burn memory ref = _viaWithdrawCollateral(floatingMarketId, PARTIAL);
        (Burn memory got,,) = _viaValued(floatingMarketId, PARTIAL, true);
        _assertSameBurn(ref, got);
    }

    /// The accrued-only leg's LOWER bound clears the fair leg's UPPER: the gap is certain, E421
    /// closes the permissionless exit only, and the allocator's still goes through.
    function test_GapGuardClosesWhenTheAccruedBracketClearsTheFairBracket() public {
        _seedActive(fixedMarketId, NOTIONAL);
        vm.warp(swapCore.getLpPosition(fixedMarketId, lp1).vestEndTimestamp);
        (uint256 accruedOnly, uint256 fair) = _exactMarks(fixedMarketId);
        assertGt(accruedOnly, fair + LIQ_GAP_TOL, "precondition: the exact marks show a gap");
        assertFalse(swapCore.anyBucketCapBinds(fixedMarketId), "precondition: signal (2) alone");

        vm.prank(lp1);
        vm.expectRevert(Errors.E421.selector);
        swapCore.withdrawCollateralWithValuation(fixedMarketId, PARTIAL, 0, 0, true, 0);

        (Burn memory got,,) = _viaValued(fixedMarketId, PARTIAL, false);
        assertEq(got.amount, PARTIAL, "the allocator's exit is exempt");
    }

    // ── Brackets vs exact marks, and the leak guard's edges ───────────────

    function _spotMarket() internal returns (bytes32 id, MockOracle fixedBase) {
        MockOracle ref = new MockOracle();
        MockOracle floatingBase = new MockOracle();
        fixedBase = new MockOracle();
        ref.setValue(0.10e18);
        fixedBase.setValue(0.10e18);
        fixedBase.setCompoundedQuote(false);
        floatingBase.setValue(0.10e18);
        (id,) = swapCore.createMarket(
            address(ref), address(fixedBase), address(floatingBase), address(token),
            12e18, LONG_TERM, 0, uint64(0.7e18), 0, true, 0, uint64(0.05e18), 12, LONG_INTERVAL,
            address(0), address(0), false, 1, Types.RateConvention.SpotRate, 0, false, address(0), 0, type(uint256).max
        );
    }

    function _buyAt(bytes32 id, MockOracle fixedBase, address buyer, int256 rate) internal {
        fixedBase.setValue(rate);
        _mintAndApprove(buyer, LONG_NOTIONAL);
        vm.prank(buyer);
        swapCore.buySwap(id, LONG_NOTIONAL, buyer, type(int256).max, 0, type(uint256).max);
    }

    function _warpDays(uint256 d) internal {
        vm.warp(block.timestamp + d * 1 days);
        vm.roll(block.number + 1);
    }

    /// @dev lp1 (and optionally lp2) fund the pool; two equal cohorts enter one band 15 days apart
    ///      at 12% and 8.1% against a 10% quote; 76 days on, the accrued-only mark sits above fair.
    function _dispersedSpotBook(bool withCoLp) internal returns (bytes32 id) {
        MockOracle fixedBase;
        (id, fixedBase) = _spotMarket();
        _supplyCollateral(lp1, id, LONG_LP);
        if (withCoLp) _supplyCollateral(lp2, id, LONG_CO_LP);
        vm.roll(block.number + 1);
        _buyAt(id, fixedBase, makeAddr("cohortA"), 0.12e18);
        _warpDays(15);
        _buyAt(id, fixedBase, makeAddr("cohortB"), 0.081e18);
        fixedBase.setValue(0.10e18);
        _warpDays(76);
    }

    /// The exact marks gap well past the tolerance — the reading the adapter's old guard compared,
    /// which would have refused — while the fold's brackets overlap, so E421 stays open. A sole LP
    /// keeps the leak guard out of the way, and the vest window expired weeks ago.
    function test_GapGuardStaysOpenWhenTheExactMarksGapButTheBracketsOverlap() public {
        bytes32 id = _dispersedSpotBook(false);
        (uint256 accruedOnly, uint256 fair) = _exactMarks(id);
        assertGt(accruedOnly, fair + LIQ_GAP_TOL, "precondition: the exact marks gap past the tolerance");
        assertFalse(swapCore.anyBucketCapBinds(id), "precondition: no cap binds");
        assertGe(block.timestamp, swapCore.getLpPosition(id, lp1).vestEndTimestamp, "precondition: vest expired");

        Burn memory ref = _viaWithdrawCollateral(id, PARTIAL);
        (Burn memory got,,) = _viaValued(id, PARTIAL, true);
        _assertSameBurn(ref, got);
        assertEq(got.amount, PARTIAL, "the permissionless exit goes through on the bracket reading");
    }

    /// Same book with a co-LP: the burn sits at the bracket's lower leg, far below the mark the
    /// position is reported at, so the permissionless exit forfeits well over 1 ppm to lp2 and E422
    /// refuses it; the allocator's exit is exempt.
    function test_LeakGuardClosesABracketedExitWithACoLpAndExemptsTheAllocator() public {
        bytes32 id = _dispersedSpotBook(true);
        assertLt(
            swapCore.getPoolBurnPrice(id),
            swapCore.getVirtualSharePrice(id, Types.PriceMode.Conservative),
            "precondition: the burn sits below the reported mark"
        );

        vm.prank(lp1);
        vm.expectRevert(Errors.E422.selector);
        swapCore.withdrawCollateralWithValuation(id, PARTIAL, 0, 0, true, 0);

        (Burn memory got,,) = _viaValued(id, PARTIAL, false);
        assertEq(got.amount, PARTIAL, "the allocator's exit is exempt");
    }

    /// The leak tolerance is the caller's to set: the same bracketed co-LP exit is refused at the
    /// 1 ppm floor (a tolerance below it changes nothing) and admitted once the tolerance covers the
    /// forfeit, at exactly the burn the allocator's exit transacts.
    function test_LeakToleranceAdmitsTheBracketedExitTheFloorRefuses() public {
        bytes32 id = _dispersedSpotBook(true);

        vm.prank(lp1);
        vm.expectRevert(Errors.E422.selector);
        swapCore.withdrawCollateralWithValuation(id, PARTIAL, 0, 0, true, WAD / 1_000_000);

        Burn memory ref = _viaWithdrawCollateral(id, PARTIAL);
        (Burn memory got,,) = _viaValued(id, PARTIAL, true, WAD);
        _assertSameBurn(ref, got);
        assertEq(got.amount, PARTIAL, "a covering tolerance admits the permissionless exit");
    }
}
