// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/interfaces/Types.sol";
import "../contracts/interfaces/External.sol";
import "../contracts/lib/Errors.sol";
import "./mocks/MockLPContract.sol";

/// @title OperatorAuthorizationTest
/// @notice Foundry port of the three Hardhat suites covering SwapCore's operator-authorization
///         surface (Morpho-style full-control `setAuthorization`):
///           - test/contract/WithdrawalReceiver.test.ts        → Section A
///           - test/contract/SwapTransferAuthorization.test.ts → Section B
///           - test/contract/SwapTransfer.test.ts              → Section C
///
///         DESIGN DECISION under test (intentional, not a regression): setAuthorization grants
///         an operator FULL financial control over the authorized account's positions —
///         withdrawal proceeds may be routed to any non-zero receiver, and swap positions may
///         be reassigned to any non-zero newOwner (self, third party, or back to the owner).
///         The per-call restrictions (old errors E207/E208) were removed deliberately for
///         bundler/marketplace integrations and symmetry between withdrawCollateral and
///         transferSwapPosition. Users needing per-action constraints should authorize a
///         purpose-built wrapper contract instead.
///
///         Gate under test (`_isSenderAuthorized`): msg.sender == onBehalfOf ||
///         isAuthorized[onBehalfOf][msg.sender], with failures reverting E206. Zero-address
///         receiver/newOwner reverts E103. transferSwapPosition also checks E500 (nonexistent),
///         E203 (onBehalfOf is not the swap owner), E501 (already settled).
contract OperatorAuthorizationTest is BaseTest {
    // Re-declare events for vm.expectEmit (defined in contracts/lib/SwapEvents.sol)
    event SwapTransferred(
        bytes32 indexed swapId,
        address indexed previousOwner,
        address indexed newOwner,
        address caller
    );
    event AuthorizationSet(address indexed authorizer, address indexed authorized, bool isAuthorized);

    address public operator;
    address public thirdParty;

    uint256 internal constant LP_SUPPLY = 2_000e6;

    function setUp() public override {
        super.setUp();

        operator = makeAddr("operator");
        thirdParty = makeAddr("thirdParty");

        // Seed the pool: lp1 supplies collateral (idle pool → share price is exactly 1 WAD,
        // so withdrawal token amounts below are deterministic).
        _supplyCollateral(lp1, fixedMarketId, LP_SUPPLY);
        // Roll past the 1-block deposit↔withdraw lock (E413).
        vm.roll(block.number + 1);
    }

    // ── Shared helpers ──────────────────────────────────────────────────

    /// @dev Opens a 1,000e6-notional swap owned by buyer1 on the fixed market.
    function _openSwap() internal returns (bytes32 swapId) {
        swapId = _buySwap(buyer1, fixedMarketId, 1_000e6);
    }

    /// @dev Reads swapPositions(swapId).userAddress (field 1 of the positional getter tuple).
    function _swapOwner(bytes32 swapId) internal view returns (address ownerAddr) {
        (, ownerAddr, , , , , , , , , , , , ) = swapCore.swapPositions(swapId);
    }

    // ════════════════════════════════════════════════════════════════════
    // SECTION A — withdrawCollateral receiver routing
    // (port of WithdrawalReceiver.test.ts)
    // ════════════════════════════════════════════════════════════════════

    function test_withdraw_lpSelf_fundsToSelf() public {
        uint256 before = token.balanceOf(lp1);

        vm.prank(lp1);
        swapCore.withdrawCollateral(fixedMarketId, 500e6, lp1, lp1, 0, 0);

        assertEq(token.balanceOf(lp1) - before, 500e6, "LP self-withdrawal credits the LP");
    }

    function test_withdraw_authorizedOperator_proceedsToLpNotOperator() public {
        vm.prank(lp1);
        vm.expectEmit(true, true, false, true, address(swapCore));
        emit AuthorizationSet(lp1, operator, true);
        swapCore.setAuthorization(operator, true);
        assertTrue(swapCore.isAuthorized(lp1, operator), "authorization recorded");

        uint256 lpBefore = token.balanceOf(lp1);
        uint256 opBefore = token.balanceOf(operator);
        uint256 sharesBefore = swapCore.getLpShares(fixedMarketId, lp1);

        // Operator triggers withdraw on LP's behalf with receiver == lp1.
        vm.prank(operator);
        swapCore.withdrawCollateral(fixedMarketId, 500e6, lp1, lp1, 0, 0);

        assertEq(token.balanceOf(lp1) - lpBefore, 500e6, "proceeds reach the LP");
        assertEq(token.balanceOf(operator), opBefore, "operator receives nothing");
        assertLt(swapCore.getLpShares(fixedMarketId, lp1), sharesBefore, "LP shares burned");
    }

    function test_withdraw_unauthorizedOperator_revertsE206() public {
        vm.prank(operator);
        vm.expectRevert(Errors.E206.selector);
        swapCore.withdrawCollateral(fixedMarketId, 500e6, lp1, lp1, 0, 0);
    }

    function test_withdraw_operatorFullWithdrawal_maxSentinel_routesToLp() public {
        vm.prank(lp1);
        swapCore.setAuthorization(operator, true);

        uint256 lpBefore = token.balanceOf(lp1);
        uint256 opBefore = token.balanceOf(operator);

        vm.prank(operator);
        swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp1, lp1, 0, 0);

        assertEq(token.balanceOf(lp1) - lpBefore, LP_SUPPLY, "full pool balance routed to LP");
        assertEq(token.balanceOf(operator), opBefore, "operator receives nothing");
        assertEq(swapCore.getLpShares(fixedMarketId, lp1), 0, "all shares burned");
    }

    function test_withdraw_ownerRedirectsToArbitraryReceiver() public {
        uint256 lpBefore = token.balanceOf(lp1);
        uint256 recipientBefore = token.balanceOf(thirdParty);

        // Owner (msg.sender == onBehalfOf) freely picks a different receiver.
        vm.prank(lp1);
        swapCore.withdrawCollateral(fixedMarketId, 300e6, lp1, thirdParty, 0, 0);

        assertEq(token.balanceOf(thirdParty) - recipientBefore, 300e6, "redirect target credited");
        assertEq(token.balanceOf(lp1), lpBefore, "LP wallet untouched");
    }

    /// @dev Full-control semantics: an authorized operator may route proceeds to itself.
    ///      The Hardhat suite asserts this is ALLOWED (the old E207 restriction was removed).
    function test_withdraw_operatorRedirectsToSelf() public {
        vm.prank(lp1);
        swapCore.setAuthorization(operator, true);

        uint256 opBefore = token.balanceOf(operator);

        vm.prank(operator);
        swapCore.withdrawCollateral(fixedMarketId, 500e6, lp1, operator, 0, 0);

        assertEq(token.balanceOf(operator) - opBefore, 500e6, "operator receives redirected proceeds");
    }

    function test_withdraw_operatorRedirectsToThirdParty() public {
        vm.prank(lp1);
        swapCore.setAuthorization(operator, true);

        uint256 thirdBefore = token.balanceOf(thirdParty);

        vm.prank(operator);
        swapCore.withdrawCollateral(fixedMarketId, 500e6, lp1, thirdParty, 0, 0);

        assertEq(token.balanceOf(thirdParty) - thirdBefore, 500e6, "third party credited");
    }

    function test_withdraw_zeroReceiver_revertsE103() public {
        vm.prank(lp1);
        vm.expectRevert(Errors.E103.selector);
        swapCore.withdrawCollateral(fixedMarketId, 300e6, lp1, address(0), 0, 0);
    }

    /// @dev Contract-recipient case (Morpho adapter pattern): onBehalfOf is a contract,
    ///      msg.sender is an EOA operator. Proceeds must land at the contract, not the
    ///      operator; no receive callback is required for ERC20 credits.
    function test_withdraw_contractLp_authorizedEoa_routesToContract() public {
        MockLPContract contractLP = new MockLPContract(address(swapCore));

        token.mint(address(contractLP), 3_000e6);
        contractLP.approveToken(address(token), 3_000e6);
        contractLP.supplyCollateral(fixedMarketId, 1_000e6);
        contractLP.authorize(operator);

        // Roll past the deposit lock for the contract-LP's fresh deposit (E413).
        vm.roll(block.number + 1);

        uint256 contractBefore = token.balanceOf(address(contractLP));
        uint256 opBefore = token.balanceOf(operator);
        uint256 sharesBefore = swapCore.getLpShares(fixedMarketId, address(contractLP));

        vm.prank(operator);
        swapCore.withdrawCollateral(fixedMarketId, 400e6, address(contractLP), address(contractLP), 0, 0);

        assertEq(token.balanceOf(address(contractLP)) - contractBefore, 400e6, "contract-LP credited");
        assertEq(token.balanceOf(operator), opBefore, "operator receives nothing");
        assertLt(swapCore.getLpShares(fixedMarketId, address(contractLP)), sharesBefore, "contract-LP shares burned");
    }

    function test_withdraw_operatorReceiverEqualsOnBehalfOf_succeeds() public {
        // Sanity: receiver == onBehalfOf is always permitted for an operator.
        vm.prank(lp1);
        swapCore.setAuthorization(operator, true);

        uint256 lpBefore = token.balanceOf(lp1);

        vm.prank(operator);
        swapCore.withdrawCollateral(fixedMarketId, 500e6, lp1, lp1, 0, 0);

        assertEq(token.balanceOf(lp1) - lpBefore, 500e6, "LP credited when receiver == onBehalfOf");
    }

    // ════════════════════════════════════════════════════════════════════
    // SECTION B — transferSwapPosition authorization matrix
    // (port of SwapTransferAuthorization.test.ts)
    // ════════════════════════════════════════════════════════════════════

    function test_transfer_ownerTransfersToAnyAddress_emitsEvent() public {
        bytes32 swapId = _openSwap();

        vm.prank(buyer1);
        vm.expectEmit(true, true, true, true, address(swapCore));
        emit SwapTransferred(swapId, buyer1, thirdParty, buyer1);
        swapCore.transferSwapPosition(swapId, thirdParty, buyer1);

        assertEq(_swapOwner(swapId), thirdParty, "swap owned by recipient");
    }

    function test_transfer_operatorToSelf_wrapperCustodyPattern() public {
        bytes32 swapId = _openSwap();

        vm.prank(buyer1);
        swapCore.setAuthorization(operator, true);

        // Operator pulls the swap to itself — the legitimate wrapper-custody flow.
        vm.prank(operator);
        vm.expectEmit(true, true, true, true, address(swapCore));
        emit SwapTransferred(swapId, buyer1, operator, operator);
        swapCore.transferSwapPosition(swapId, operator, buyer1);

        assertEq(_swapOwner(swapId), operator, "operator took custody");
    }

    function test_transfer_operatorToThirdParty_marketplacePattern() public {
        bytes32 swapId = _openSwap();

        vm.prank(buyer1);
        swapCore.setAuthorization(operator, true);

        vm.prank(operator);
        swapCore.transferSwapPosition(swapId, thirdParty, buyer1);

        assertEq(_swapOwner(swapId), thirdParty, "marketplace sale delivered directly to buyer");
    }

    function test_transfer_unauthorizedCaller_revertsE206() public {
        bytes32 swapId = _openSwap();

        // No setAuthorization — the caller has no power over buyer1's swap.
        vm.prank(operator);
        vm.expectRevert(Errors.E206.selector);
        swapCore.transferSwapPosition(swapId, thirdParty, buyer1);
    }

    /// @dev From SwapTransfer.test.ts "Should fail if not owner": caller passes itself as
    ///      onBehalfOf (self-authorization passes the E206 gate) but does not own the swap.
    function test_transfer_onBehalfOfNotSwapOwner_revertsE203() public {
        bytes32 swapId = _openSwap();

        vm.prank(buyer2);
        vm.expectRevert(Errors.E203.selector);
        swapCore.transferSwapPosition(swapId, buyer2, buyer2);
    }

    function test_transfer_newOwnerAfterTransfer_canTransferAgain() public {
        bytes32 swapId = _openSwap();

        vm.prank(buyer1);
        swapCore.setAuthorization(operator, true);

        // Wrapper pattern: operator takes custody, then (now as owner) hands the swap onward.
        vm.prank(operator);
        swapCore.transferSwapPosition(swapId, operator, buyer1);
        vm.prank(operator);
        swapCore.transferSwapPosition(swapId, thirdParty, operator);

        assertEq(_swapOwner(swapId), thirdParty, "new owner transferred freely");
    }

    function test_transfer_zeroNewOwner_byOwner_revertsE103() public {
        bytes32 swapId = _openSwap();

        vm.prank(buyer1);
        vm.expectRevert(Errors.E103.selector);
        swapCore.transferSwapPosition(swapId, address(0), buyer1);
    }

    function test_transfer_zeroNewOwner_byAuthorizedOperator_revertsE103() public {
        bytes32 swapId = _openSwap();

        vm.prank(buyer1);
        swapCore.setAuthorization(operator, true);

        vm.prank(operator);
        vm.expectRevert(Errors.E103.selector);
        swapCore.transferSwapPosition(swapId, address(0), buyer1);
    }

    // ════════════════════════════════════════════════════════════════════
    // SECTION C — transfer lifecycle
    // (port of SwapTransfer.test.ts)
    // ════════════════════════════════════════════════════════════════════

    function test_transfer_thenSettle_newOwnerReceivesPayout_oldOwnerGetsNothing() public {
        bytes32 swapId = _openSwap();

        vm.prank(buyer1);
        swapCore.transferSwapPosition(swapId, buyer2, buyer1);
        assertEq(_swapOwner(swapId), buyer2, "ownership moved to buyer2");

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        uint256 oldOwnerBefore = token.balanceOf(buyer1);
        uint256 newOwnerBefore = token.balanceOf(buyer2);

        _settleSwap(swapId);

        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "swap settled");

        uint256 payout = swapCore.settlementPayouts(swapId);
        assertGt(payout, 0, "settlement releases buyer collateral");
        assertEq(token.balanceOf(buyer2) - newOwnerBefore, payout, "NEW owner receives the payout");
        assertEq(token.balanceOf(buyer1), oldOwnerBefore, "old owner receives nothing");
    }

    function test_transfer_alreadySettledSwap_revertsE501() public {
        bytes32 swapId = _openSwap();

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        vm.prank(buyer1);
        vm.expectRevert(Errors.E501.selector);
        swapCore.transferSwapPosition(swapId, buyer2, buyer1);
    }

    function test_transfer_nonexistentSwapId_revertsE500() public {
        bytes32 bogusId = keccak256("no such swap");

        vm.prank(buyer1);
        vm.expectRevert(Errors.E500.selector);
        swapCore.transferSwapPosition(bogusId, buyer2, buyer1);
    }

    /// @dev Transfer is a pure custody move — it must not read oracles. Both the mock's
    ///      built-in revert switch (matches the Hardhat test) and vm.mockCallRevert on the
    ///      reference oracle's getters are armed, so ANY oracle read would revert.
    function test_transfer_succeedsWhileReferenceOracleReverts() public {
        bytes32 swapId = _openSwap();

        // Simulate a full reference-oracle outage.
        referenceRateOracle.setShouldRevert(true);
        vm.mockCallRevert(
            address(referenceRateOracle),
            abi.encodeWithSelector(ICumulativeRateOracle.getCumulativeIndex.selector),
            "oracle down"
        );
        vm.mockCallRevert(
            address(referenceRateOracle),
            abi.encodeWithSelector(IRateOracle.getRate.selector),
            "oracle down"
        );

        vm.prank(buyer1);
        vm.expectEmit(true, true, true, true, address(swapCore));
        emit SwapTransferred(swapId, buyer1, buyer2, buyer1);
        swapCore.transferSwapPosition(swapId, buyer2, buyer1);

        assertEq(_swapOwner(swapId), buyer2, "ownership changed during oracle outage");

        vm.clearMockedCalls();
        referenceRateOracle.setShouldRevert(false);
    }

    function test_transfer_multipleSequential_thenSettleToFinalOwner() public {
        bytes32 swapId = _openSwap();

        // A → B → C
        vm.prank(buyer1);
        swapCore.transferSwapPosition(swapId, buyer2, buyer1);
        vm.prank(buyer2);
        swapCore.transferSwapPosition(swapId, buyer3, buyer2);
        assertEq(_swapOwner(swapId), buyer3, "swap ends at C");

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        uint256 aBefore = token.balanceOf(buyer1);
        uint256 bBefore = token.balanceOf(buyer2);
        uint256 cBefore = token.balanceOf(buyer3);

        _settleSwap(swapId);

        uint256 payout = swapCore.settlementPayouts(swapId);
        assertGt(payout, 0, "settlement releases buyer collateral");
        assertEq(token.balanceOf(buyer3) - cBefore, payout, "final owner C receives the payout");
        assertEq(token.balanceOf(buyer1), aBefore, "A receives nothing");
        assertEq(token.balanceOf(buyer2), bBefore, "B receives nothing");
    }

    // ════════════════════════════════════════════════════════════════════
    // Shared _isSenderAuthorized gate — other entry points
    // ════════════════════════════════════════════════════════════════════

    function test_supplyCollateral_unauthorizedOnBehalfOf_revertsE206() public {
        _mintAndApprove(operator, 100e6);

        vm.prank(operator);
        vm.expectRevert(Errors.E206.selector);
        swapCore.supplyCollateral(fixedMarketId, 100e6, lp1, 0);
    }

    function test_exitSwapEarly_unauthorizedOnBehalfOf_revertsE206() public {
        bytes32 swapId = _openSwap();

        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });

        vm.prank(operator);
        vm.expectRevert(Errors.E206.selector);
        swapCore.exitSwapEarly(requests, buyer1);
    }
}
