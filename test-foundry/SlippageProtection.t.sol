// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { Errors } from "../contracts/lib/Errors.sol";

/// @title SlippageProtectionTest
/// @notice Foundry port of test/contract/SlippageProtection.test.ts.
///         Covers the four user-facing slippage guards in SwapCore:
///         - buySwap rateBound   → E510 (BUY_FIXED: ceiling on swapRate; BUY_FLOATING: floor on baseRate)
///         - buySwap maxMarkup   → E511 (utilFee + riskPremium ceiling, 0 disables)
///         - supplyCollateral minSharesOut     → E411
///         - withdrawCollateral minCollateralOut → E412
///         maxTotalIn (E513) and E510/E511-vs-E513 precedence are covered in
///         BuySwapCollateralCap.t.sol and intentionally not duplicated here.
contract SlippageProtectionTest is BaseTest {
    uint256 internal constant LP_DEPOSIT = 2_000e6;
    uint256 internal constant NOTIONAL = 100e6;

    function setUp() public override {
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, LP_DEPOSIT);
        _supplyCollateral(lp1, floatingMarketId, LP_DEPOSIT);
        // Clear the 1-block deposit lock (E413) so withdraw tests can run.
        vm.roll(block.number + 1);
    }

    // ── Helpers ────────────────────────────────────────────────────────────

    /// @dev Read the stored swapRate from a position (field index 7 of the positional getter).
    function _readSwapRate(bytes32 swapId) internal view returns (int256 swapRate) {
        (, , , , , , , swapRate, , , , , , ) = swapCore.swapPositions(swapId);
    }

    /// @dev Read the stored markup (utilFee + riskPremium, field indices 11 and 12).
    function _readMarkup(bytes32 swapId) internal view returns (uint256 markup) {
        (, , , , , , , , , , , uint256 utilFee, uint256 riskPremium, ) = swapCore.swapPositions(swapId);
        markup = utilFee + riskPremium;
    }

    /// @dev Snapshot-based probe (same technique as BuySwapCollateralCap.t.sol):
    ///      execute an unbounded buy to learn the actual swapRate and markup that
    ///      the *next* identical buy will get, then revert state so the real test
    ///      call executes against untouched utilization.
    function _probeSwap(
        address buyer,
        bytes32 marketId,
        uint256 notional
    ) internal returns (int256 swapRate, uint256 markup) {
        uint256 snap = vm.snapshotState();

        _mintAndApprove(buyer, notional);
        vm.prank(buyer);
        bytes32 swapId = swapCore.buySwap(marketId, notional, buyer, type(int256).max, 0, type(uint256).max);
        swapRate = _readSwapRate(swapId);
        markup = _readMarkup(swapId);

        vm.revertToState(snap);
    }

    /// @dev Buy with explicit rateBound / maxMarkup (maxTotalIn disabled via sentinel).
    function _buyWithBounds(
        address buyer,
        bytes32 marketId,
        int256 rateBound,
        uint256 maxMarkup
    ) internal returns (bytes32 swapId) {
        _mintAndApprove(buyer, NOTIONAL);
        vm.prank(buyer);
        swapId = swapCore.buySwap(marketId, NOTIONAL, buyer, rateBound, maxMarkup, type(uint256).max);
    }

    /// @dev Assert an open (unsettled) position with the expected notional exists.
    function _assertOpenSwap(bytes32 swapId) internal view {
        (, uint256 notionalAmount, , bool settled) = _getSwapState(swapId);
        assertFalse(settled, "swap should be open");
        assertEq(notionalAmount, NOTIONAL, "notional mismatch");
    }

    /// @dev Move the fixed market's share price off 1.0 so supplyCollateral share math
    ///      is non-trivial (shares != amount): open a BUY_FIXED swap (buyer pays fixed
    ///      ~5%), collapse the floating leg to 1%, settle at expiry. The buyer's loss
    ///      plus the entry markup accrue to the pool, so LPs profit and price > 1 WAD.
    function _movePriceOffOne() internal {
        bytes32 swapId = _buySwap(buyer2, fixedMarketId, 1_000e6);
        _setOracleRate(referenceRateOracle, 0.01e18);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);
        _setOracleRate(referenceRateOracle, DEFAULT_REF_RATE);

        // Non-triviality guard: the E411 tests below are meaningless at price == 1.0.
        assertTrue(swapCore.getPoolSharePrice(fixedMarketId) != WAD, "share price must move off 1.0");
    }

    // ══ BUY_FIXED: rateBound is a ceiling on the effective swapRate ═══════

    function test_buyFixed_rateBound_sentinelMax_passes() public {
        bytes32 swapId = _buyWithBounds(buyer1, fixedMarketId, type(int256).max, 0);
        _assertOpenSwap(swapId);
    }

    function test_buyFixed_rateBound_exactEquality_passes() public {
        (int256 actualRate, ) = _probeSwap(buyer1, fixedMarketId, NOTIONAL);
        // Check is strict (swapRate > rateBound reverts), so bound == actual passes.
        bytes32 swapId = _buyWithBounds(buyer1, fixedMarketId, actualRate, 0);
        _assertOpenSwap(swapId);
        assertEq(_readSwapRate(swapId), actualRate, "probe must match executed rate");
    }

    function test_RevertWhen_buyFixed_rateBoundOneWeiBelowActual() public {
        (int256 actualRate, ) = _probeSwap(buyer1, fixedMarketId, NOTIONAL);

        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E510.selector);
        swapCore.buySwap(fixedMarketId, NOTIONAL, buyer1, actualRate - 1, 0, type(uint256).max);
    }

    function test_RevertWhen_buyFixed_rateBoundZero() public {
        // With a positive base rate (~5%), a ceiling of 0 must revert.
        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E510.selector);
        swapCore.buySwap(fixedMarketId, NOTIONAL, buyer1, int256(0), 0, type(uint256).max);
    }

    function test_RevertWhen_buyFixed_rateBoundNegative() public {
        // With a positive rate, a negative ceiling must always revert.
        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E510.selector);
        swapCore.buySwap(fixedMarketId, NOTIONAL, buyer1, int256(-0.01e18), 0, type(uint256).max);
    }

    function test_RevertWhen_buyFixed_rateRisesBetweenQuoteAndExecution() public {
        // Quote at 5% base rate and set a snug ceiling just above the quoted rate.
        (int256 quotedRate, ) = _probeSwap(buyer1, fixedMarketId, NOTIONAL);
        int256 rateBound = quotedRate + 0.01e18; // 1% buffer

        // Base swap rate jumps to 10% before execution → swapRate blows through the ceiling.
        _setOracleRate(baseSwapRateOracle, 0.10e18);

        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E510.selector);
        swapCore.buySwap(fixedMarketId, NOTIONAL, buyer1, rateBound, 0, type(uint256).max);
    }

    // ══ BUY_FLOATING: rateBound is a floor on the baseRate ════════════════

    function test_buyFloating_rateBound_belowBaseRate_passes() public {
        // baseRate is 5%; a 1% floor is favorable and passes.
        bytes32 swapId = _buyWithBounds(buyer1, floatingMarketId, int256(0.01e18), 0);
        _assertOpenSwap(swapId);
    }

    function test_buyFloating_rateBound_exactEquality_passes() public {
        // Check is strict (baseRate < rateBound reverts), so floor == baseRate passes.
        bytes32 swapId = _buyWithBounds(buyer1, floatingMarketId, DEFAULT_BASE_RATE, 0);
        _assertOpenSwap(swapId);
    }

    function test_RevertWhen_buyFloating_rateBoundAboveBaseRate() public {
        // baseRate is 5%; a 10% floor is above the actual rate.
        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E510.selector);
        swapCore.buySwap(floatingMarketId, NOTIONAL, buyer1, int256(0.10e18), 0, type(uint256).max);
    }

    function test_RevertWhen_buyFloating_baseRateDropsBelowFloor() public {
        // Buyer quotes at 5% and sets a 4% floor; the oracle then drops to 2%.
        int256 rateBound = 0.04e18;
        _setOracleRate(floatingBaseSwapRateOracle, 0.02e18);

        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E510.selector);
        swapCore.buySwap(floatingMarketId, NOTIONAL, buyer1, rateBound, 0, type(uint256).max);
    }

    // ══ maxMarkup: ceiling on utilFee + riskPremium (0 disables) ══════════

    function test_maxMarkup_zero_disablesCheck() public {
        // Markup is nonzero (risk premium 0.1% + util fee) but maxMarkup 0 skips the check.
        bytes32 swapId = _buyWithBounds(buyer1, fixedMarketId, type(int256).max, 0);
        _assertOpenSwap(swapId);
        assertGt(_readMarkup(swapId), 0, "markup should be nonzero for this test to be meaningful");
    }

    function test_maxMarkup_generous_passes_buyFixed() public {
        // 10% ceiling — far above the actual utilFee + 0.1% risk premium.
        bytes32 swapId = _buyWithBounds(buyer1, fixedMarketId, type(int256).max, 0.10e18);
        _assertOpenSwap(swapId);
    }

    function test_maxMarkup_generous_passes_buyFloating() public {
        bytes32 swapId = _buyWithBounds(buyer1, floatingMarketId, type(int256).max, 0.10e18);
        _assertOpenSwap(swapId);
    }

    function test_RevertWhen_markupExceedsMaxMarkup_buyFixed() public {
        (, uint256 actualMarkup) = _probeSwap(buyer1, fixedMarketId, NOTIONAL);
        assertGt(actualMarkup, 0, "need nonzero markup");

        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E511.selector);
        swapCore.buySwap(fixedMarketId, NOTIONAL, buyer1, type(int256).max, actualMarkup - 1, type(uint256).max);
    }

    function test_RevertWhen_markupExceedsMaxMarkup_buyFloating() public {
        (, uint256 actualMarkup) = _probeSwap(buyer1, floatingMarketId, NOTIONAL);
        assertGt(actualMarkup, 0, "need nonzero markup");

        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E511.selector);
        swapCore.buySwap(floatingMarketId, NOTIONAL, buyer1, type(int256).max, actualMarkup - 1, type(uint256).max);
    }

    function test_rateBoundAndMaxMarkup_simultaneously_pass() public {
        // Generous ceiling (100%) and generous markup (10%) together still succeed.
        bytes32 swapId = _buyWithBounds(buyer1, fixedMarketId, int256(1e18), 0.10e18);
        _assertOpenSwap(swapId);
    }

    function test_RevertWhen_riskPremiumRisesBeyondMaxMarkup() public {
        // Quote the markup, allow a tiny buffer, then jump the risk premium to 10%.
        (, uint256 quotedMarkup) = _probeSwap(buyer1, fixedMarketId, NOTIONAL);
        uint256 tightMaxMarkup = quotedMarkup + 0.0001e18;

        _setOracleRate(riskPremiumOracle, 0.10e18);

        _mintAndApprove(buyer1, NOTIONAL);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E511.selector);
        swapCore.buySwap(fixedMarketId, NOTIONAL, buyer1, type(int256).max, tightMaxMarkup, type(uint256).max);
    }

    // ══ supplyCollateral: minSharesOut (share price off 1.0) ══════════════

    function test_supplyCollateral_minSharesZero_passes() public {
        _movePriceOffOne();
        uint256 amount = 100e6;
        _mintAndApprove(buyer1, amount);
        vm.prank(buyer1);
        swapCore.supplyCollateral(fixedMarketId, amount, buyer1, 0);
    }

    function test_supplyCollateral_minSharesBelowActual_passes() public {
        _movePriceOffOne();
        uint256 amount = 100e6;
        _mintAndApprove(buyer1, amount);
        // Conservative floor well below the ~100e6-ish shares actually minted.
        vm.prank(buyer1);
        swapCore.supplyCollateral(fixedMarketId, amount, buyer1, 50e6);
    }

    function test_supplyCollateral_minSharesExactEquality_passes() public {
        _movePriceOffOne();
        uint256 amount = 100e6;
        uint256 sharePrice = swapCore.getPoolSharePrice(fixedMarketId);
        // Mirrors the contract's floor division: sharesToMint = amount * WAD / sharePrice.
        uint256 expectedShares = (amount * WAD) / sharePrice;
        assertTrue(expectedShares != amount, "share math must be non-trivial (price off 1.0)");

        _mintAndApprove(buyer1, amount);
        vm.prank(buyer1);
        swapCore.supplyCollateral(fixedMarketId, amount, buyer1, expectedShares);
    }

    function test_RevertWhen_supplyCollateral_minSharesOneWeiAboveActual() public {
        _movePriceOffOne();
        uint256 amount = 100e6;
        uint256 sharePrice = swapCore.getPoolSharePrice(fixedMarketId);
        uint256 expectedShares = (amount * WAD) / sharePrice;

        _mintAndApprove(buyer1, amount);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E411.selector);
        swapCore.supplyCollateral(fixedMarketId, amount, buyer1, expectedShares + 1);
    }

    // ══ withdrawCollateral: minCollateralOut ══════════════════════════════

    function test_withdrawCollateral_minCollateralZero_passes() public {
        vm.prank(lp1);
        uint256 withdrawn = swapCore.withdrawCollateral(fixedMarketId, 100e6, lp1, lp1, 0, 0);
        assertEq(withdrawn, 100e6, "partial withdrawal returns requested amount");
    }

    function test_withdrawCollateral_full_satisfiableMin_passes() public {
        // LP holds 2000e6 at ~1.0 share price; a 1900e6 floor is satisfiable.
        uint256 balBefore = token.balanceOf(lp1);
        vm.prank(lp1);
        uint256 withdrawn = swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp1, lp1, 1_900e6, 0);
        assertGe(withdrawn, 1_900e6, "full withdrawal should meet the floor");
        assertEq(token.balanceOf(lp1) - balBefore, withdrawn, "tokens received must match");
    }

    function test_RevertWhen_withdrawCollateral_full_excessiveMin() public {
        // LP holds 2000e6 — demanding 3000e6 must revert.
        vm.prank(lp1);
        vm.expectRevert(Errors.E412.selector);
        swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp1, lp1, 3_000e6, 0);
    }

    function test_withdrawCollateral_partial_minEqualsAmount_passes() public {
        // Partial withdrawals pay out exactly `amount`, so min == amount passes.
        vm.prank(lp1);
        uint256 withdrawn = swapCore.withdrawCollateral(fixedMarketId, 100e6, lp1, lp1, 100e6, 0);
        assertEq(withdrawn, 100e6, "partial withdrawal returns requested amount");
    }

    function test_RevertWhen_withdrawCollateral_partial_excessiveMin() public {
        // Partial withdrawal pays out exactly 100e6, but the caller demands 200e6.
        vm.prank(lp1);
        vm.expectRevert(Errors.E412.selector);
        swapCore.withdrawCollateral(fixedMarketId, 100e6, lp1, lp1, 200e6, 0);
    }
}
