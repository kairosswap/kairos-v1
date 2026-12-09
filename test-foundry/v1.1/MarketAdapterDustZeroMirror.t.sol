// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title MarketAdapterDustZeroMirrorTest
/// @notice The one way the LP adapter would report zero while still holding exposure: a partial exit
///         that leaves a residual worth under one base unit. Left alone that zeroes the vault's
///         `caps[id].allocation`, and Morpho's deallocateInternal then refuses every later
///         deallocate (ZeroAllocation) — the dust could not be burned and a donation could not be
///         swept, recoverable only by a fresh allocate, which a curator who has wound the absolute
///         cap to zero cannot make. `KairosMarketAdapter._reportAllocation`'s dust anchor closes
///         that: while shares are held, a zero revaluation reports 1 base unit instead.
///         On a below-par pool the largest partial (fullValue - 1) leaves floor((1 + frac) / p)
///         shares, one share for p in (0.5, 1), and one share is worth zero units there — so this
///         suite reaches the state through both the allocator and the permissionless path.
///         Pins: the anchor holds the reporting channel open on both paths, a later allocate still
///         re-marks off its own fold rather than sticking at the anchor, the anchor releases with
///         the last share, and the anchor's other half — the zero-mirror no-op that lets a sweep
///         commit at a zero mirror when nothing is held at all.
contract MarketAdapterDustZeroMirrorTest is BaseTest {
    MockVaultV2 internal vault;
    KairosMarketAdapter internal adapter;

    address internal vaultOwner = makeAddr("zeroMirrorVaultOwner");
    address internal allocator = makeAddr("zeroMirrorAllocator");
    address internal stranger = makeAddr("zeroMirrorStranger");

    uint256 internal constant ALLOC = 1_000e6;
    // Locks ~10% of a 5M pool at 5%/1d/0.95x; the buyer wins the full backing.
    uint256 internal constant NOTIONAL = 3_500_000_000e6;

    function setUp() public override {
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, 5_000_000e6);

        vault = new MockVaultV2(vaultOwner, address(token));
        adapter = new KairosMarketAdapter(address(vault), address(swapCore), address(token), fixedMarketId);
        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vault.setTrackAllocations(true); // models caps[id].allocation and the ZeroAllocation guard
        vault.addAdapter(address(adapter));
        vm.stopPrank();

        token.mint(address(vault), 10 * ALLOC);
        vm.prank(allocator);
        vault.allocate(address(adapter), _allocateData(), ALLOC);
    }

    /// An allocator partial exit sized to leave a zero-valued residual keeps the reporting channel
    /// open: the dust anchor holds the mirror at 1, so the dust can still be burned and a donation
    /// can still be swept without needing a fresh allocate first.
    function test_allocatorPartialAnchorsTheMirrorAndKeepsDeallocateOpen() public {
        (uint256 amount, uint256 residual) = _loseAndStage();
        bytes32 id = adapter.adapterId();

        vm.prank(allocator);
        vault.deallocate(address(adapter), _partialData(), amount);
        _assertAnchoredMirrorWithDust(residual);

        // A donation lands and is sweepable — this is the path the zero mirror used to close.
        token.mint(address(adapter), 5e6);
        uint256 vaultBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.deallocate(address(adapter), _sweepData(), 0);
        assertEq(token.balanceOf(address(vault)) - vaultBefore, 5e6, "the donation is swept, not stranded");

        // And the full exit clears without the recovery allocate the brick used to require.
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(allocator);
        vault.deallocate(address(adapter), _fullData(), 0);
        assertEq(swapCore.getLpShares(fixedMarketId, address(adapter)), 0, "position closed");
        assertEq(vault.allocation(id), 0, "the anchor releases with the last share");
    }

    /// The anchor is a floor, not a freeze: a later allocate still re-marks the mirror to the whole
    /// position after the mint off the supply's own fold — the exact mark on this idle pool.
    function test_allocateReMarksTheAnchoredMirrorToThePostMintValue() public {
        (uint256 amount,) = _loseAndStage();
        bytes32 id = adapter.adapterId();
        vm.prank(allocator);
        vault.deallocate(address(adapter), _partialData(), amount);
        assertEq(vault.allocation(id), 1, "anchored mirror");

        vm.prank(allocator);
        vault.allocate(address(adapter), _allocateData(), 10e6);
        assertEq(vault.allocation(id), adapter.realAssets(), "the mirror is the post-mint position, re-marked");
        assertGt(vault.allocation(id), 1, "re-marked well above the anchor");
        assertEq(adapter.lastReportedAllocation(), vault.allocation(id), "adapter in lockstep");
    }

    /// The permissionless path reaches the same state: an idle below-par pool binds no vest cap,
    /// opens no liquidation gap, and the one-unit rounding leak sits inside the 1 ppm allowance.
    /// A stranger can therefore drive the position to dust — but no longer to a bricked mirror.
    function test_forcedPartialByAStrangerAnchorsRatherThanBricks() public {
        (uint256 amount, uint256 residual) = _loseAndStage();

        vm.prank(stranger);
        vault.forceDeallocate(address(adapter), _partialData(), amount, stranger);
        _assertAnchoredMirrorWithDust(residual);

        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(allocator);
        vault.deallocate(address(adapter), _fullData(), 0);
        assertEq(swapCore.getLpShares(fixedMarketId, address(adapter)), 0, "the allocator can still close it");
    }

    /// The zero-mirror no-op, the anchor's other half. At a zero mirror with NOTHING held — a clean
    /// full exit, then a donation — the vault rejects any report, so the adapter returns an empty
    /// ids array and the sweep commits anyway. Without it the donation would be unsweepable.
    function test_donationAfterACleanFullExitIsStillSweepable() public {
        bytes32 id = adapter.adapterId();
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(allocator);
        vault.deallocate(address(adapter), _fullData(), 0);
        assertEq(vault.allocation(id), 0, "positive control: mirror at zero with nothing held");
        assertEq(swapCore.getLpShares(fixedMarketId, address(adapter)), 0, "positive control: no shares held");

        token.mint(address(adapter), 5e6);
        uint256 vaultBefore = token.balanceOf(address(vault));
        vm.prank(allocator);
        vault.deallocate(address(adapter), _sweepData(), 0);
        assertEq(token.balanceOf(address(vault)) - vaultBefore, 5e6, "the donation is swept at a zero mirror");
        assertEq(vault.allocation(id), 0, "the mirror is left untouched, still in lockstep");
    }

    /// @dev The pool takes a ~10% loss, then a top-up is sized so that withdrawing fullValue - 1
    ///      leaves a residual whose value floors to zero. Returns that partial amount and the
    ///      residual share count.
    function _loseAndStage() internal returns (uint256 amount, uint256 residual) {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        referenceRateOracle.setValue(DEFAULT_REF_RATE * 30);
        _advanceTime(DEFAULT_SWAP_TERM + 1);
        swapCore.updateMarketRateIndex(fixedMarketId);
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        swapCore.makePayment(ids);
        vm.roll(vm.getBlockNumber() + 1);

        uint256 price = swapCore.getPoolBurnPrice(fixedMarketId);
        assertLt(price, 1e18, "pool below par");
        assertGt(price, 0.5e18, "a one-share residual is worth zero units only above half par");

        // The top-up must mint enough shares to clear the allocate leak guard against the 5M co-LP.
        uint256 sharesNow = swapCore.getLpShares(fixedMarketId, address(adapter));
        uint256 topUp;
        uint256 sharesAfter;
        for (uint256 n = 1_100; n < 20_000; n++) {
            uint256 a = Math.mulDiv(n, price, 1e18, Math.Rounding.Ceil);
            uint256 s = sharesNow + Math.mulDiv(a, 1e18, price);
            uint256 fullValue = Math.mulDiv(s, price, 1e18);
            uint256 burn = Math.mulDiv(fullValue - 1, 1e18, price, Math.Rounding.Ceil);
            if (burn >= s) continue;
            uint256 r = s - burn;
            if (Math.mulDiv(r, price, 1e18) == 0) {
                topUp = a;
                sharesAfter = s;
                amount = fullValue - 1;
                residual = r;
                break;
            }
        }
        require(topUp != 0, "no dust configuration found");

        vm.prank(allocator);
        vault.allocate(address(adapter), _allocateData(), topUp);
        assertEq(swapCore.getLpShares(fixedMarketId, address(adapter)), sharesAfter, "top-up minted as predicted");
        // The allocate re-marks the mirror off the supply's fold (the exact mark on an idle pool),
        // so the loss is recognized before the exit.
        assertEq(vault.allocation(adapter.adapterId()), adapter.realAssets(), "mirror at the post-mint value");
        assertLt(vault.allocation(adapter.adapterId()), ALLOC + topUp, "the loss is recognized");
        vm.roll(vm.getBlockNumber() + 1);
    }

    /// @dev The state the dust anchor exists for: the fold's post-withdraw value floors to zero
    ///      while shares are still held, so the report is anchored at 1 base unit rather than 0.
    function _assertAnchoredMirrorWithDust(uint256 residual) internal view {
        uint256 held = swapCore.getLpShares(fixedMarketId, address(adapter));
        assertEq(held, residual, "residual as predicted");
        assertGt(held, 0, "dust shares still held");
        assertEq(adapter.realAssets(), 0, "the dust values to zero units");
        assertEq(adapter.lastReportedAllocation(), 1, "anchored: a zero revaluation reports 1 while shares are held");
        assertEq(vault.allocation(adapter.adapterId()), 1, "the vault mirror is anchored in lockstep");
    }

    function _allocateData() internal view returns (bytes memory) {
        return abi.encode(fixedMarketId, uint256(0));
    }

    function _partialData() internal view returns (bytes memory) {
        return abi.encode(uint8(0), fixedMarketId, uint256(0), false);
    }

    function _fullData() internal view returns (bytes memory) {
        return abi.encode(uint8(0), fixedMarketId, uint256(0), true);
    }

    function _sweepData() internal pure returns (bytes memory) {
        return abi.encode(uint8(1));
    }
}
