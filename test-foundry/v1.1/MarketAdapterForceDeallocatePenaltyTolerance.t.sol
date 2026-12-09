// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "../base/OccupancyBookBase.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import { console } from "forge-std/console.sol";

/// @title MarketAdapterForceDeallocatePenaltyToleranceTest
/// @notice What a forced exit may hand the market's other LPs is the vault's forceDeallocatePenalty
///         on the same assets (the forcer pays it into the vault, which Vault V2 recognizes only
///         as interest at up to maxRate), and a zero penalty keeps the 1 ppm floor. Two leaks the floor closes in ordinary conditions are pinned to
///         reopen at exactly their size: the netting margin a netted Cumulative fill burns below
///         its reported mark (on the gas gates' calm book — a few dispersed cohorts leak well under
///         the floor; it is the occupancy that adds up), and the pro-rata claim on an undripped
///         settlement reserve. The vault sits at ~1% of the pool, so nearly all of either leak
///         lands on the co-LPs.
contract MarketAdapterForceDeallocatePenaltyToleranceTest is OccupancyBookBase {
    uint256 internal constant PPM = 1e12; // one millionth, WAD
    uint256 internal constant MAX_PENALTY = 0.02e18; // VaultV2's ceiling
    uint256 internal constant DEPOSIT = 1_000_000e6; // each vault depositor
    uint256 internal constant VAULT_ALLOCATION = 1_000_000e6;
    uint256 internal constant DRIP = 30 days;
    /// @dev `mapping(bytes32 => Types.VestingReserve) vestingReserve` in SwapCore's append-only
    ///      layout (MarketAdapterVestingReserveNav); the read-back assertion fails loudly if it moves.
    uint256 internal constant VESTING_RESERVE_SLOT = 23;
    /// @dev Regression tripwire on how far the leak basis (the fold's spread) may over-charge the
    ///      forfeit valued at the exact mark: measured 32 vs 12 ppm on the calm 36-sub-bucket fill,
    ///      where the columns that enumerate charge their whole bracket. A jump past this multiple
    ///      means the basis widened, closing exits the 2% penalty cap used to cover.
    uint256 internal constant MAX_BASIS_OVERCHARGE = 4;

    MockVaultV2 internal vault;
    KairosMarketAdapter internal adapter;
    address internal vaultOwner = makeAddr("penaltyVaultOwner");
    address internal allocator = makeAddr("penaltyAllocator");
    address internal remaining = makeAddr("penaltyRemaining"); // the depositor who stays
    address internal forcer = makeAddr("penaltyForcer"); // the depositor who forces and pays

    /// @dev A NAV-inclusive vault with two depositors, allocating half its cash right after the
    ///      seed so the position sits under the whole fill.
    function _afterSeed() internal override {
        vault = new MockVaultV2(vaultOwner, address(token));
        adapter = new KairosMarketAdapter(address(vault), address(swapCore), address(token), mkt);
        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vault.setTrackAllocations(true);
        vault.setNavInclusive(true);
        vault.addAdapter(address(adapter));
        vm.stopPrank();
        _deposit(remaining, DEPOSIT);
        _deposit(forcer, DEPOSIT);
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(mkt, uint256(0)), VAULT_ALLOCATION);
    }

    // ── The netting margin ─────────────────────────────────────────────

    /// The calm 36-sub-bucket fill burns a netting margin below its reported mark, so at the floor
    /// the exit forfeits far more than 1 ppm to the co-LPs and is refused; a penalty reopens it,
    /// and at that penalty the depositor who stays comes out whole. The threshold covers the
    /// forfeit valued at the reported mark and sits above it: the leak basis charges the fold's
    /// spread, which on the columns that enumerate rather than net is the whole bracket the exact
    /// mark sits inside of. (The reserve test below pins the basis exactly, on an idle book.)
    function test_penaltyReopensTheCalmFillAndCoversItsForfeit() public {
        uint256 assets = _nettedBook();
        assertLt(swapCore.getPoolBurnPrice(mkt), _reportedPrice(), "burn below the reported mark");
        assertFalse(swapCore.anyBucketCapBinds(mkt), "no cap binds: the leak guard is the one that fires");
        _assertRefused(0, assets);
        _assertRefused(PPM, assets); // a penalty at the floor changes nothing

        uint256 t = _thresholdPpm(assets);
        assertGt(t, 1, "the netting margin costs more than the floor");
        _assertRefused((t - 1) * PPM, assets);

        uint256 forfeitPpm = Math.mulDiv(_reportedMarkForfeit(assets), 1e6, assets, Math.Rounding.Ceil);
        console.log("calm 36 sub-buckets, vault ~1%: threshold ppm / reported-mark forfeit ppm:", t, forfeitPpm);
        assertGt(forfeitPpm, 1, "the reported-mark forfeit itself exceeds the floor");
        assertGe(t, forfeitPpm, "the penalty that opens the exit covers what it forfeits");
        assertLe(t, forfeitPpm * MAX_BASIS_OVERCHARGE, "the basis over-charges the reported forfeit past the tripwire");

        _assertRemainingDepositorWhole(t * PPM, assets);
    }

    // ── The settlement reserve ─────────────────────────────────────────

    /// A burn while the reserve is undripped destroys the position's claim on it, pro rata to the
    /// co-LP share. The floor refuses; the penalty reopens at that claim, and once the drip ends
    /// the depositor who stayed holds at least what an unforced vault would have left them.
    function test_penaltyReopensTheReserveAtExactlyTheClaimHandedOver() public {
        uint256 assets = _idleBook();
        (, uint256 total,) = swapCore.getPoolMetrics(mkt);
        _installReserve(total / 100); // 1% of the pool, all of it undripped
        _assertRefused(0, assets);

        uint256 t = _thresholdPpm(assets);
        assertApproxEqAbs(t, _reserveForfeitPpm(assets), 1, "threshold = the claim the burn hands over");
        _assertRefused((t - 1) * PPM, assets);

        uint256 snap = vm.snapshotState();
        _advanceTime(DRIP + 1);
        uint256 unforced = _redeemable(remaining);
        require(vm.revertToState(snap), "revert");

        _setPenalty(t * PPM);
        vm.prank(forcer);
        vault.forceDeallocate(address(adapter), _withdrawData(), assets, forcer);
        _advanceTime(DRIP + 1);
        assertEq(swapCore.vestingOutstanding(mkt), 0, "reserve fully dripped");
        assertGe(_redeemable(remaining), unforced, "after the drip the remaining depositor is whole");
    }

    /// The cap is the cap: a reserve whose claim exceeds 2% of the exit stays closed at the maximum
    /// penalty, and the drip reopens it as the outstanding claim falls under.
    function test_capKeepsALargeReserveClosedUntilTheDripBringsItUnder() public {
        uint256 assets = _idleBook();
        (, uint256 total,) = swapCore.getPoolMetrics(mkt);
        _installReserve(total / 20); // 5% of the pool, ~5% of the exit
        assertGt(_reserveForfeitPpm(assets), MAX_PENALTY / PPM, "precondition: the claim exceeds the cap");
        _assertRefused(MAX_PENALTY, assets);

        _advanceTime(DRIP * 5 / 6); // outstanding down to a sixth: under 1% of the exit
        assets = _halfPosition();
        assertLt(_reserveForfeitPpm(assets), MAX_PENALTY / PPM, "the drip brought the claim under the cap");
        (bool ok,) = _forced(MAX_PENALTY, assets);
        assertTrue(ok, "admitted at the cap once the claim fits it");
    }

    // ── Books ──────────────────────────────────────────────────────────

    function _deposit(address who, uint256 amount) internal {
        token.mint(who, amount);
        vm.startPrank(who);
        token.approve(address(vault), amount);
        vault.deposit(amount, who);
        vm.stopPrank();
    }

    /// @dev The seeded market with no swaps: the incumbent's 100M and the vault's 1M, vest cleared.
    function _idleBook() internal returns (uint256 assets) {
        _seed(2e18);
        _afterSeed();
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 12 hours + 1); // past the vault's profit-vest window
        assets = _halfPosition();
    }

    /// @dev A calm 36-sub-bucket fill (3 windows, one under MarketAdapterOccupancyGasBudget's
    ///      FORCED_EXIT_FIT_WINDOWS) with the projection at zero: the fair leg collapses onto the
    ///      accrued leg, so the gap guard stays out of the way and the leak guard is the one exercised.
    function _nettedBook() internal returns (uint256 assets) {
        maxSpread = false;
        _buildBook(3, CALM_NOTIONAL, 2e18);
        fixedO.setValue(0);
        assets = _halfPosition();
    }

    /// @dev Books `amount` of the pool's collateral as an undripped reserve starting now.
    function _installReserve(uint256 amount) internal {
        bytes32 base = keccak256(abi.encode(mkt, VESTING_RESERVE_SLOT));
        vm.store(address(swapCore), base, bytes32(amount));
        uint256 packed = uint256(uint64(block.timestamp)) | (uint256(uint64(block.timestamp + DRIP)) << 64);
        vm.store(address(swapCore), bytes32(uint256(base) + 1), bytes32(packed));
        assertEq(swapCore.vestingOutstanding(mkt), amount, "reserve installed");
    }

    // ── Measures ───────────────────────────────────────────────────────

    /// @dev Half the position at the burn price: a partial exit clear of every last-LP branch.
    function _halfPosition() internal view returns (uint256) {
        return Math.mulDiv(swapCore.getLpShares(mkt, address(adapter)), swapCore.getPoolBurnPrice(mkt), WAD) / 2;
    }

    function _withdrawData() internal view returns (bytes memory) {
        return abi.encode(uint8(0), mkt, uint256(0), false);
    }

    function _reportedPrice() internal view returns (uint256) {
        return swapCore.getVirtualSharePrice(mkt, Types.PriceMode.Conservative);
    }

    function _redeemable(address who) internal view returns (uint256) {
        return vault.convertToAssets(vault.balanceOf(who));
    }

    function _setPenalty(uint256 penalty) internal {
        vm.prank(vaultOwner);
        vault.setForceDeallocatePenalty(address(adapter), penalty);
    }

    /// @dev The forced exit at `penalty`, rolled back: whether it completed and the revert selector.
    function _forced(uint256 penalty, uint256 assets) internal returns (bool ok, bytes4 sel) {
        uint256 snap = vm.snapshotState();
        _setPenalty(penalty);
        vm.prank(forcer);
        try vault.forceDeallocate(address(adapter), _withdrawData(), assets, forcer) {
            ok = true;
        } catch (bytes memory r) {
            sel = bytes4(r);
        }
        require(vm.revertToState(snap), "revert");
    }

    function _assertRefused(uint256 penalty, uint256 assets) internal {
        (bool ok, bytes4 sel) = _forced(penalty, assets);
        assertFalse(ok, "the exit must be refused");
        assertEq(sel, Errors.E422.selector, "refused for the leak, not another guard");
    }

    /// @dev The smallest penalty, in ppm of the exit, that admits the forced exit (2 or more: the
    ///      caller has checked the floor refuses).
    function _thresholdPpm(uint256 assets) internal returns (uint256 lo) {
        (bool okCap,) = _forced(MAX_PENALTY, assets);
        assertTrue(okCap, "the exit must open within the 2% cap");
        lo = 2;
        uint256 hi = MAX_PENALTY / PPM;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            (bool ok,) = _forced(mid * PPM, assets);
            if (ok) hi = mid;
            else lo = mid + 1;
        }
    }

    /// @dev What the exit forfeits valued at the reported mark: the position's value before, less
    ///      the amount paid and the value after, around an allocator exit that is rolled back.
    function _reportedMarkForfeit(uint256 assets) internal returns (uint256 forfeit) {
        uint256 snap = vm.snapshotState();
        uint256 before = Math.mulDiv(swapCore.getLpShares(mkt, address(adapter)), _reportedPrice(), WAD);
        vm.prank(allocator);
        vault.deallocate(address(adapter), _withdrawData(), assets);
        uint256 after_ = Math.mulDiv(swapCore.getLpShares(mkt, address(adapter)), _reportedPrice(), WAD);
        forfeit = before > assets + after_ ? before - assets - after_ : 0;
        require(vm.revertToState(snap), "revert");
    }

    /// @dev The claim on the undripped reserve a burn hands the other LPs, in ppm of the exit:
    ///      reserve × (held/TS − (held − burned)/TS') = reserve × burned × others / (TS × TS'),
    ///      plus the ceil-burn excess, pro rata to the others.
    function _reserveForfeitPpm(uint256 assets) internal view returns (uint256) {
        uint256 price = swapCore.getPoolBurnPrice(mkt);
        (uint256 totalShares,,) = swapCore.getPoolMetrics(mkt);
        uint256 held = swapCore.getLpShares(mkt, address(adapter));
        uint256 burned = Math.mulDiv(assets, WAD, price, Math.Rounding.Ceil);
        uint256 after_ = totalShares - burned;
        uint256 others = totalShares - held;
        uint256 reserve = swapCore.vestingOutstanding(mkt);
        uint256 leak = Math.mulDiv(Math.mulDiv(reserve, burned, totalShares), others, after_);
        leak += Math.mulDiv(Math.mulDiv(burned, price, WAD) - assets, others, after_);
        return Math.mulDiv(leak, 1e6, assets, Math.Rounding.Ceil);
    }

    /// @dev At `penalty` the forced exit completes and the depositor who stays is whole: the
    ///      penalty the forcer paid covers what the exit handed the co-LPs, so their redeemable
    ///      value never falls and rises by at most that penalty.
    function _assertRemainingDepositorWhole(uint256 penalty, uint256 assets) internal {
        uint256 before = _redeemable(remaining);
        _setPenalty(penalty);
        vm.prank(forcer);
        vault.forceDeallocate(address(adapter), _withdrawData(), assets, forcer);
        uint256 after_ = _redeemable(remaining);
        assertGe(after_, before, "the remaining depositor never loses to a forced exit");
        assertLe(after_ - before, Math.mulDiv(assets, penalty, WAD, Math.Rounding.Ceil), "and gains at most the penalty");
    }
}
