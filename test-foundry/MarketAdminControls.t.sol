// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/interfaces/Types.sol";
import "../contracts/lib/Errors.sol";

/// @title MarketAdminControlsTest
/// @notice Foundry port of test/contract/SwapCoreAdminControls.test.ts.
///         Covers the two-step market ownership transfer, terminateMarket semantics
///         (blocks new buys, still allows LP ops and settlement of pre-existing swaps),
///         and updateMarketRateIndex existence checks.
/// @dev BaseTest deploys the protocol with this test contract as the market owner,
///      so happy-path admin calls need no prank; negative cases use vm.prank.
contract MarketAdminControlsTest is BaseTest {
    uint256 internal constant SETUP_TIME = 1_700_000_000;

    uint256 internal constant LP_SUPPLY = 1_000_000e6;
    uint256 internal constant SMALL_SUPPLY = 1_000e6;
    uint256 internal constant WITHDRAW_AMOUNT = 100e6;
    uint256 internal constant NOTIONAL = 100_000e6;

    bytes32 internal constant NON_EXISTENT_MARKET_ID = keccak256("non-existent");

    // Re-declare events for vm.expectEmit (source of truth: contracts/lib/SwapEvents.sol)
    event MarketOwnershipTransferStarted(
        bytes32 indexed marketId,
        address indexed currentOwner,
        address indexed newOwner
    );
    event MarketOwnerChanged(bytes32 indexed marketId, address newOwner);
    event MarketAdminChange(bytes32 indexed marketId, string controlType, bool isPaused);

    function setUp() public override {
        vm.warp(SETUP_TIME);
        super.setUp();
    }

    // ── Market struct accessors (positional getter tuple, see Types.Market) ──

    function _marketOwnerOf(bytes32 marketId) internal view returns (address ownerAddr) {
        (, , , , , , , , , , , , , , , , , ownerAddr, , , , ) = swapCore.markets(marketId);
    }

    function _isTerminated(bytes32 marketId) internal view returns (bool terminated) {
        (, , , , , , , , , , , , , , , , terminated, , , , , ) = swapCore.markets(marketId);
    }

    // ═══════════════════════════════════════════════════════════════════
    // 1. Two-step market ownership transfer
    // ═══════════════════════════════════════════════════════════════════

    function test_transferMarketOwnership_completesTwoStepFlow() public {
        // Step 1: current owner (this test contract) initiates the transfer
        vm.expectEmit(true, true, true, true);
        emit MarketOwnershipTransferStarted(fixedMarketId, address(this), lp1);
        swapCore.transferMarketOwnership(fixedMarketId, lp1);

        // Pending recorded, but ownership unchanged until accepted
        assertEq(swapCore.pendingMarketOwner(fixedMarketId), lp1, "pending owner must be recorded");
        assertEq(_marketOwnerOf(fixedMarketId), address(this), "owner unchanged before accept");

        // Step 2: pending owner accepts
        vm.expectEmit(true, false, false, true);
        emit MarketOwnerChanged(fixedMarketId, lp1);
        vm.prank(lp1);
        swapCore.acceptMarketOwnership(fixedMarketId);

        // Ownership changed and pending cleared
        assertEq(_marketOwnerOf(fixedMarketId), lp1, "owner must change after accept");
        assertEq(swapCore.pendingMarketOwner(fixedMarketId), address(0), "pending must be cleared");
    }

    function test_RevertWhen_NonOwnerInitiatesTransfer() public {
        vm.prank(lp1);
        vm.expectRevert(Errors.E202.selector);
        swapCore.transferMarketOwnership(fixedMarketId, lp2);
    }

    function test_RevertWhen_WrongAddressAcceptsTransfer() public {
        swapCore.transferMarketOwnership(fixedMarketId, lp1);

        vm.prank(lp2);
        vm.expectRevert(Errors.E202.selector);
        swapCore.acceptMarketOwnership(fixedMarketId);
    }

    function test_RevertWhen_AcceptingWithNoPendingTransfer() public {
        vm.prank(lp1);
        vm.expectRevert(Errors.E202.selector);
        swapCore.acceptMarketOwnership(fixedMarketId);
    }

    function test_transferMarketOwnership_cancelsPendingViaZeroAddress() public {
        // Per SwapCore.transferMarketOwnership natspec: "Set newOwner to address(0) to cancel."
        swapCore.transferMarketOwnership(fixedMarketId, lp1);
        swapCore.transferMarketOwnership(fixedMarketId, address(0));

        assertEq(swapCore.pendingMarketOwner(fixedMarketId), address(0), "pending must be cancelled");

        // lp1 can no longer accept
        vm.prank(lp1);
        vm.expectRevert(Errors.E202.selector);
        swapCore.acceptMarketOwnership(fixedMarketId);
    }

    function test_transferMarketOwnership_overridesPendingTransfer() public {
        swapCore.transferMarketOwnership(fixedMarketId, lp1);
        swapCore.transferMarketOwnership(fixedMarketId, lp2);

        // lp1 can no longer accept
        vm.prank(lp1);
        vm.expectRevert(Errors.E202.selector);
        swapCore.acceptMarketOwnership(fixedMarketId);

        // lp2 can accept
        vm.prank(lp2);
        swapCore.acceptMarketOwnership(fixedMarketId);
        assertEq(_marketOwnerOf(fixedMarketId), lp2, "lp2 must be the new owner");
    }

    function test_RevertWhen_InitiatingTransferOnNonexistentMarket() public {
        vm.expectRevert(Errors.E300.selector);
        swapCore.transferMarketOwnership(NON_EXISTENT_MARKET_ID, lp2);
    }

    function test_transferMarketOwnership_oldOwnerLosesRightsAfterTransfer() public {
        swapCore.transferMarketOwnership(fixedMarketId, lp1);
        vm.prank(lp1);
        swapCore.acceptMarketOwnership(fixedMarketId);

        // Old owner (this contract) is locked out of marketOwner-gated functions
        vm.expectRevert(Errors.E202.selector);
        swapCore.terminateMarket(fixedMarketId);

        // New owner can exercise them
        vm.prank(lp1);
        swapCore.terminateMarket(fixedMarketId);
        assertTrue(_isTerminated(fixedMarketId), "new owner must be able to terminate");
    }

    // ═══════════════════════════════════════════════════════════════════
    // 2. terminateMarket
    // ═══════════════════════════════════════════════════════════════════

    function test_terminateMarket_setsFlagAndEmitsEvent() public {
        vm.expectEmit(true, false, false, true);
        emit MarketAdminChange(fixedMarketId, "terminateMarket", true);
        swapCore.terminateMarket(fixedMarketId);

        assertTrue(_isTerminated(fixedMarketId), "terminated flag must be set");
    }

    function test_RevertWhen_TerminatingAlreadyTerminatedMarket() public {
        swapCore.terminateMarket(fixedMarketId);

        vm.expectRevert(Errors.E304.selector);
        swapCore.terminateMarket(fixedMarketId);
    }

    function test_RevertWhen_NonOwnerTerminatesMarket() public {
        vm.prank(lp1);
        vm.expectRevert(Errors.E202.selector);
        swapCore.terminateMarket(fixedMarketId);
    }

    function test_terminateMarket_blocksBuySwap() public {
        _supplyCollateral(lp1, fixedMarketId, LP_SUPPLY);
        swapCore.terminateMarket(fixedMarketId);

        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E304.selector);
        swapCore.buySwap(fixedMarketId, NOTIONAL, buyer1, type(int256).max, 0, type(uint256).max);
    }

    function test_terminateMarket_allowsSupplyCollateral() public {
        swapCore.terminateMarket(fixedMarketId);

        _supplyCollateral(lp1, fixedMarketId, SMALL_SUPPLY);

        (uint256 totalShares, uint256 totalCollateral, ) = _getPoolMetrics(fixedMarketId);
        assertEq(totalCollateral, SMALL_SUPPLY, "supply must succeed on terminated market");
        assertGt(totalShares, 0, "LP shares must be minted on terminated market");
    }

    function test_terminateMarket_allowsWithdrawCollateral() public {
        _supplyCollateral(lp1, fixedMarketId, SMALL_SUPPLY);
        // Clear the 1-block deposit->withdraw lock (E413) before withdrawing
        vm.roll(block.number + 1);

        swapCore.terminateMarket(fixedMarketId);

        vm.prank(lp1);
        swapCore.withdrawCollateral(fixedMarketId, WITHDRAW_AMOUNT, lp1, lp1, 0, 0);

        assertEq(token.balanceOf(lp1), WITHDRAW_AMOUNT, "withdraw must succeed on terminated market");
        (, uint256 totalCollateral, ) = _getPoolMetrics(fixedMarketId);
        assertEq(totalCollateral, SMALL_SUPPLY - WITHDRAW_AMOUNT, "pool collateral must decrease");
    }

    function test_terminateMarket_allowsSettlementOfPreexistingSwap() public {
        _supplyCollateral(lp1, fixedMarketId, LP_SUPPLY);
        // Open the swap BEFORE terminating
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        swapCore.terminateMarket(fixedMarketId);

        // Settle at expiry via makePayment — must still work on a terminated market
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "pre-existing swap must settle on terminated market");
    }

    function test_terminateMarket_allowsEarlyExitOfPreexistingSwap() public {
        _supplyCollateral(lp1, fixedMarketId, LP_SUPPLY);
        // Open the swap BEFORE terminating
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        swapCore.terminateMarket(fixedMarketId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest(swapId, 0);
        vm.prank(buyer1);
        swapCore.exitSwapEarly(requests, buyer1);

        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "pre-existing swap must be early-exitable on terminated market");
    }

    // ═══════════════════════════════════════════════════════════════════
    // 3. updateMarketRateIndex
    // ═══════════════════════════════════════════════════════════════════

    function test_RevertWhen_UpdatingRateIndexOnNonexistentMarket() public {
        vm.expectRevert(Errors.E300.selector);
        swapCore.updateMarketRateIndex(NON_EXISTENT_MARKET_ID);
    }

    function test_updateMarketRateIndex_succeedsOnExistingMarket() public {
        _advanceTimeAndIndex(1 hours);

        swapCore.updateMarketRateIndex(fixedMarketId);

        // Snapshot recorded: index data is fresh as of now and resolvable at this timestamp
        (uint256 currentIndex, uint256 lastUpdate, , ) = swapCore.getOracleIndexData(
            address(referenceRateOracle)
        );
        assertEq(lastUpdate, block.timestamp, "index lastUpdate must be refreshed");
        assertGt(currentIndex, 0, "stored index must be non-zero");
        assertGt(
            swapCore.getIndexAt(fixedMarketId, block.timestamp),
            0,
            "getIndexAt must resolve at the snapshot time"
        );
    }
}
