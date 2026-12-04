// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "./mocks/SwapFormulasTestWrapper.sol";
import "../contracts/lib/Errors.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

/// @title LiquidationConvexityPhantomTest
/// @notice End-to-end proof that compounding the fixed leg removes the mid-life "phantom" that
///         straight-line proration would create for a fairly-priced Cumulative BUY_FIXED swap. The
///         full-tenor compounded-equivalent (bumped) base rate B prorated linearly overstates the
///         fixed leg before maturity; against a floating leg that realizes exp(r·t/YEAR) growth the
///         buyer (who PAYS the fixed leg on BUY_FIXED) would appear to owe more than the posted
///         margin, flagging a fair swap as buyer-liquidatable and crushing buyer NAV. Compounded
///         accrual nets a fair swap to ~0 mid-life. Uses r·term/YEAR = 1.0 for large, unambiguous
///         convexity.
///
///         The accrual curve is derived from the market's own convention and side — the shape the
///         creation gate attests per slot (E613/E614) — never re-read from the base oracle. The
///         frozen-derivation section proves post-creation attestation changes (flips, or the getter
///         going dead) cannot re-shape the valuation or liquidatability of live swaps on either
///         side. The pool-side phantom variant (a bumped quote backing the floating slot) is
///         excluded at creation by E614; a mis-attesting oracle that serves bumped VALUES anyway
///         gets a stable straight-line mark, not a flag-dependent one.
contract LiquidationConvexityPhantomTest is BaseTest {
    int256 constant WAD_INT = 1e18;

    SwapFormulasTestWrapper internal f;

    MockOracle internal refOracle; // Cumulative reference (index pinned to exact exponential)
    MockOracle internal baseOracle; // fixed slot: full-tenor bumped base rate B, attests compounded
    MockOracle internal floatBaseOracle; // floating slot: same bumped VALUE, attests un-bumped (E614)
    MockOracle internal rpOracle; // risk premium = 0

    bytes32 internal fixedMarketId2;
    bytes32 internal floatMarketId;

    uint64 internal constant LEVERAGE = 10e18; // thin margin → phantom would trip liquidation
    uint32 internal constant TERM = 365 days; // == SECONDS_IN_YEAR, so x = r·term/YEAR = r
    uint256 internal constant NOTIONAL = 10_000e6;
    uint256 internal constant LP_AMOUNT = 10_000_000e6;

    int256 internal constant R = 1e18; // 100% continuously-compounded ⇒ x = 1.0
    int256 internal bumpedB; // (exp(1) − 1)·YEAR/term

    function setUp() public override {
        f = new SwapFormulasTestWrapper();

        buyer1 = makeAddr("buyer1");
        lp1 = makeAddr("lp1");
        liquidator = makeAddr("liquidator");

        admin = new Admin(address(0), 0, address(0), 0);
        swapCore = deployCore(address(admin));
        token = new TestERC20("Test USDC", "tUSDC", 6);

        refOracle = new MockOracle(); // default cumulative index = 1e27 (INITIAL)
        baseOracle = new MockOracle();
        floatBaseOracle = new MockOracle();
        rpOracle = new MockOracle();
        rpOracle.setValue(0);

        bumpedB = _bumpedRate(R, TERM);
        baseOracle.setValue(bumpedB); // getRateByTenor(any) == B (no tenor curve)
        baseOracle.setCompoundedQuote(true); // fixed slot attests compounded (E613)
        floatBaseOracle.setValue(bumpedB);
        // The floating slot must NOT attest compounded (E614) and accrues straight-line by
        // construction. Serving the bumped VALUE anyway makes it a deliberately mis-shaped
        // fixture: linear accrual of a bumped quote marks a material pool-owes amount mid-life.
        // The frozen-derivation tests use that mark to prove post-creation attestation changes
        // cannot move it.

        (fixedMarketId2, floatMarketId) = swapCore.createMarket(
            address(refOracle),
            address(baseOracle),
            address(floatBaseOracle),
            address(token),
            LEVERAGE,
            TERM,
            0.0001e18, // util slope (kept tiny so fees don't mask the convexity signal)
            0.7e18,
            0.001e18,
            false, // earlyExitAllowed = false → accrued value flows straight to NAV (no closeout mask)
            0,
            DEFAULT_LIQ_INCENTIVE,
            11, // numBuckets — numBuckets·bucketInterval >= swapTerm+bucketInterval (E705)
            61 days, // bucketInterval (>=1200 E704; *6 >= term E729): 61*6=366d >= 365d; 11*61=671d >= 365d+61d
            address(rpOracle),
            address(rpOracle),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        _supplyCollateral(lp1, floatMarketId, LP_AMOUNT);
        _supplyCollateral(lp1, fixedMarketId2, LP_AMOUNT);
    }

    // ── Helpers ────────────────────────────────────────────────────────

    function _bumpedRate(int256 rWad, uint256 term) internal pure returns (int256) {
        int256 x = (rWad * int256(term)) / int256(SECONDS_IN_YEAR);
        int256 growth = FixedPointMathLib.expWad(x) - WAD_INT;
        return (growth * int256(SECONDS_IN_YEAR)) / int256(term);
    }

    /// @dev Reference cumulative index that realizes exp(r·elapsed/YEAR): INITIAL · exp(r·elapsed/YEAR).
    function _expIndex(uint256 elapsed) internal pure returns (uint256) {
        int256 e = (R * int256(elapsed)) / int256(SECONDS_IN_YEAR);
        return (SwapFormulas.INITIAL_INDEX * uint256(FixedPointMathLib.expWad(e))) / uint256(WAD_INT);
    }

    function _mintApproveBuyer() internal {
        refOracle.setCumulativeIndex(SwapFormulas.INITIAL_INDEX); // pin entry index = INITIAL
        token.mint(buyer1, 1_000_000e6);
        vm.prank(buyer1);
        token.approve(address(swapCore), type(uint256).max);
    }

    /// @dev Fairly priced on the compounded curve: baseRate == bumped B, floating realizes exp growth.
    function _openFairFixedSwap() internal returns (bytes32 swapId) {
        _mintApproveBuyer();
        vm.prank(buyer1);
        swapId = swapCore.buySwap(fixedMarketId2, NOTIONAL, buyer1, type(int256).max, 0, type(uint256).max);
    }

    /// @dev Mis-shaped fixture (see setUp): bumped VALUE priced into a straight-line floating slot.
    function _openFloatingSwap() internal returns (bytes32 swapId) {
        _mintApproveBuyer();
        vm.prank(buyer1);
        swapId = swapCore.buySwap(floatMarketId, NOTIONAL, buyer1, type(int256).max, 0, type(uint256).max);
    }

    // ── BUY_FIXED: compounded accrual removes the buyer-side phantom ──

    /// Mid-life, fair swap: the compounded net obligation is ~0 (buyer owes only tiny fees), NOT the
    /// large buyer-owes phantom straight-line valuation would have produced.
    function test_FairFixedSwap_NoPhantom_MidLife() public {
        bytes32 swapId = _openFairFixedSwap();

        _advanceTime(TERM / 2);
        refOracle.setCumulativeIndex(_expIndex(TERM / 2)); // realized floating == exp(x/2)

        (uint256 netAmount, uint8 netRecipient) = swapCore.getSwapNetAmount(swapId);
        assertLt(netAmount, NOTIONAL / 50, "compounded net obligation must be ~0 mid-life");
        assertEq(netRecipient, 0, "buyer owes only fees; no phantom");

        // Independent demonstration that the straight-line valuation would have shown the buyer
        // owing more than the entire posted margin — i.e. flagged a fair swap buyer-liquidatable.
        uint256 linearFixed = uint256(f.calculateSwapPayment(NOTIONAL, bumpedB, TERM / 2, 0, 0));
        uint256 floatingRealized = (NOTIONAL * uint256(FixedPointMathLib.expWad(R / 2) - WAD_INT)) / uint256(WAD_INT);
        assertGt(linearFixed, floatingRealized, "linear fixed > realized floating (the phantom)");
        uint256 phantom = linearFixed - floatingRealized;

        (uint256 collateral, , , ) = _getSwapState(swapId);
        assertGt(phantom, collateral, "phantom would have exceeded the buyer's entire posted margin");
    }

    /// The fair swap's buyer is NOT liquidatable mid-life — despite thin (10x) margin the phantom
    /// would have breached. liquidateSwap reverts E507 (neither side liquidatable).
    function test_FairFixedSwap_BuyerNotLiquidatable_MidLife() public {
        bytes32 swapId = _openFairFixedSwap();

        _advanceTime(TERM / 2);
        refOracle.setCumulativeIndex(_expIndex(TERM / 2)); // realized floating == exp(x/2), swap is fair

        vm.prank(liquidator);
        vm.expectRevert(Errors.E507.selector);
        swapCore.liquidateSwap(swapId);
    }

    /// Buyer-vault NAV path: getBuyerSettlementValue (summed into KairosBuyerAdapter.realAssets) is
    /// not crushed by the phantom — it stays ~ posted collateral + bounty mid-life.
    function test_BuyerSettlementValue_NotCrushed_MidLife() public {
        bytes32 swapId = _openFairFixedSwap();
        (uint256 collateral, , , ) = _getSwapState(swapId);
        (, , , , , , , , , , , , , uint256 bounty) = swapCore.swapPositions(swapId);

        _advanceTime(TERM / 2);
        refOracle.setCumulativeIndex(_expIndex(TERM / 2));

        uint256 buyerValue = swapCore.getBuyerSettlementValue(swapId);
        assertLe(buyerValue, collateral + bounty, "NAV must not exceed posted margin for a fair swap");
        assertGt(buyerValue, collateral + bounty - NOTIONAL / 50, "NAV should be ~ posted margin");
    }

    /// Fair at maturity: at expiry the compounded and straight-line values coincide, and the swap
    /// nets ~0 (only fees) — confirming compounded accrual leaves settlement-scale valuation unchanged.
    function test_FairAtMaturity() public {
        bytes32 swapId = _openFairFixedSwap();

        _advanceTime(TERM);
        refOracle.setCumulativeIndex(_expIndex(TERM)); // realized floating == exp(x)

        (uint256 netAmount, ) = swapCore.getSwapNetAmount(swapId);
        assertLt(netAmount, NOTIONAL / 50, "fair swap nets ~0 at maturity");
    }

    /// Genuine divergence still liquidates: if realized floating stalls far below the compounded
    /// fixed leg, the buyer genuinely owes it and liquidation must still fire (the compounded
    /// valuation doesn't suppress it).
    function test_GenuineDivergence_StillLiquidatable() public {
        bytes32 swapId = _openFairFixedSwap();

        _advanceTime(TERM / 2);
        // Floating barely grew (index ~ flat) while the compounded fixed leg accrues — the buyer
        // genuinely owes far more than the posted margin.
        refOracle.setCumulativeIndex(SwapFormulas.INITIAL_INDEX + 1e18);

        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId); // must NOT revert
        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "genuinely-underwater buyer position must liquidate");
    }

    // ── Frozen derivation: post-creation attestation changes are inert ─

    /// Fixed side: un-attesting the oracle (or its getter going dead) mid-swap must not re-shape
    /// accrual to straight-line — the exact-equality pins that valuation never consults the oracle,
    /// and the fair swap stays non-liquidatable throughout.
    function test_PostCreationAttestation_Inert_FixedSide() public {
        bytes32 swapId = _openFairFixedSwap();
        _advanceTime(TERM / 2);
        refOracle.setCumulativeIndex(_expIndex(TERM / 2));

        (uint256 net0, uint8 recipient0) = swapCore.getSwapNetAmount(swapId);

        baseOracle.setCompoundedQuote(false); // flip: would have re-shaped accrual to the phantom
        (uint256 net1, uint8 recipient1) = swapCore.getSwapNetAmount(swapId);
        assertEq(net1, net0, "attestation flip must not change valuation");
        assertEq(recipient1, recipient0, "attestation flip must not change direction");
        vm.prank(liquidator);
        vm.expectRevert(Errors.E507.selector);
        swapCore.liquidateSwap(swapId); // fair swap stays non-liquidatable

        baseOracle.setCompoundedQuoteReverts(true); // getter dead: no fail-open re-shaping either
        (uint256 net2, uint8 recipient2) = swapCore.getSwapNetAmount(swapId);
        assertEq(net2, net0, "dead attestation getter must not change valuation");
        assertEq(recipient2, recipient0, "dead attestation getter must not change direction");
        vm.prank(liquidator);
        vm.expectRevert(Errors.E507.selector);
        swapCore.liquidateSwap(swapId);
    }

    /// Floating side: the mis-shaped fixture's straight-line pool-owes mark is stable — attesting
    /// compounded post-creation (or killing the getter) must not collapse it to the compounded ~0.
    function test_PostCreationAttestation_Inert_FloatingSide() public {
        bytes32 swapId = _openFloatingSwap();
        _advanceTime(TERM / 2);
        refOracle.setCumulativeIndex(_expIndex(TERM / 2));

        (uint256 net0, uint8 recipient0) = swapCore.getSwapNetAmount(swapId);
        assertEq(recipient0, 1, "linear accrual of the bumped-value fixture marks pool-owes");
        assertGt(net0, NOTIONAL / 50, "the mark is material");

        floatBaseOracle.setCompoundedQuote(true); // flip: would have collapsed the mark to ~0
        (uint256 net1, uint8 recipient1) = swapCore.getSwapNetAmount(swapId);
        assertEq(net1, net0, "attestation flip must not change valuation");
        assertEq(recipient1, recipient0, "attestation flip must not change direction");

        floatBaseOracle.setCompoundedQuoteReverts(true);
        (uint256 net2, uint8 recipient2) = swapCore.getSwapNetAmount(swapId);
        assertEq(net2, net0, "dead attestation getter must not change valuation");
        assertEq(recipient2, recipient0, "dead attestation getter must not change direction");
    }
}
