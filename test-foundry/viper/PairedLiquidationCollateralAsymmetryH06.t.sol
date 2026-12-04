// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import {Test} from "forge-std/Test.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";

import {SwapCore} from "../../contracts/SwapCore.sol";
import {Admin} from "../../contracts/Admin.sol";
import {Types} from "../../contracts/interfaces/Types.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {IndexBaseRateV1, RawIndexBaseRateV1} from "../../contracts/oracles/BaseRateAverageIndex/IndexBaseRateV1.sol";
import {IBaseRateMinimum} from "../../contracts/oracles/BaseRateAverageIndex/IBaseRateMinimum.sol";
import {UpgradableTenorRateOracle} from "../../contracts/oracles/wrappers/UpgradableTenorRateOracle.sol";
import {TestERC20} from "../base/BaseTest.sol";
import {CoreDeployer} from "../base/CoreDeployer.sol";

/// @notice Regression coverage for finding H-06 (SwapCore collateral asymmetry).
///
///         A Cumulative market pair prices its two legs off different base-rate quotes: the
///         BUY_FIXED side reads the compounded-equivalent (bumped) quote, the BUY_FLOATING side
///         the un-bumped (raw) quote. Before the fix, `buySwap` sized each side's buyer collateral
///         off that side's OWN quote, so on an equal-notional BUY_FIXED + BUY_FLOATING hedge (whose
///         floating legs cancel) the losing BUY_FLOATING leg confiscated only the raw-based buyer
///         collateral while the winning BUY_FIXED leg was paid the higher bumped-based LP backing.
///         The bumped-vs-raw spread became risk-free trader profit once both legs liquidated at
///         their different caps — the original PoC extracted 1,625,938.318748 USDC and drained the
///         fixed pool from 10,000,000 to 437,991.333406 USDC.
///
///         The fix sizes buyer collateral off the pair-level base rate (the larger magnitude of the
///         two sides' quotes), so the losing side's collateral always covers the winning side's LP
///         backing. These tests assert the resulting invariant directly and end-to-end, in both
///         realized-rate directions, under liquidation and under maturity settlement.
contract PairedLiquidationCollateralAsymmetryH06Test is Test, CoreDeployer {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 365 days;

    uint64 internal constant LEVERAGE = 2e18;
    int256 internal constant RAW_RATE = 2e18;
    uint256 internal constant RISK_PREMIUM = 0.01e18;
    uint256 internal constant PROTOCOL_FEE_RATE = 0.01e18;

    SwapCore internal core;
    TestERC20 internal token;

    address internal lp = makeAddr("lp");
    address internal trader = makeAddr("paired-trader");
    address internal keeper = makeAddr("independent-keeper");
    address internal feeRecipient = makeAddr("fee-recipient");

    struct Pair {
        MockOracle refOracle;
        UpgradableTenorRateOracle fixedBaseOracle;
        UpgradableTenorRateOracle floatingBaseOracle;
        bytes32 fixedId;
        bytes32 floatingId;
        uint256 entryIndex;
        uint32 term;
    }

    function setUp() public {
        vm.warp(1_900_000_000);
        token = new TestERC20("Test USDC", "tUSDC", 6);
        core = deployCore(address(new Admin(feeRecipient, PROTOCOL_FEE_RATE, address(0), 0)));
        token.mint(trader, 5_000_000_000e6);
        vm.prank(trader);
        token.approve(address(core), type(uint256).max);
    }

    // ─────────────────────────────────────────────────────────────────────────
    // Core invariant: the losing side's buyer collateral covers the winning
    // side's LP backing, in BOTH realized-rate directions, across all tenors.
    // ─────────────────────────────────────────────────────────────────────────

    function test_pairCollateralInvariant_holdsAcrossTenors() public {
        uint32[3] memory tenors = [uint32(30 days), uint32(90 days), uint32(180 days)];
        uint256 notional = 1_000_000e6;

        for (uint256 i = 0; i < tenors.length; i++) {
            Pair memory p = _deployPair(tenors[i], 100_000_000e6);

            vm.startPrank(trader);
            bytes32 fixedSwap = core.buySwap(p.fixedId, notional, trader, type(int256).max, 0, type(uint256).max);
            bytes32 floatingSwap =
                core.buySwap(p.floatingId, notional, trader, type(int256).max, 0, type(uint256).max);
            vm.stopPrank();

            (uint256 fixedBuyerCollateral, uint256 fixedBacking,,) = _positionCaps(fixedSwap);
            (uint256 floatingBuyerCollateral, uint256 floatingBacking,,) = _positionCaps(floatingSwap);

            (int256 fixedQuote,) = p.fixedBaseOracle.getRateByTenor(p.term);
            (int256 floatingQuote,) = p.floatingBaseOracle.getRateByTenor(p.term);
            assertGt(fixedQuote, floatingQuote, "coherent scoped ordering: bumped fixed > raw floating");

            // I1 (realized rate high -> BUY_FIXED wins, BUY_FLOATING loses): the confiscated
            // floating buyer collateral must cover the paid fixed LP backing.
            assertGe(
                floatingBuyerCollateral, fixedBacking, "H-06: floating buyer collateral must cover fixed LP backing"
            );
            // I2 (realized rate low -> BUY_FLOATING wins, BUY_FIXED loses): the confiscated fixed
            // buyer collateral must cover the paid floating LP backing.
            assertGe(
                fixedBuyerCollateral, floatingBacking, "H-06: fixed buyer collateral must cover floating LP backing"
            );
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    // The fix's safety margin comes from the pair-level BASE rate, not the risk
    // premium. The premium is only ever added to the LOSING side's buyer
    // collateral (never the WINNING side's LP backing) and cannot be negative
    // (E612), so a dynamic premium that spikes in abnormal conditions only
    // enlarges the losing side's cap — strictly safer. The invariant must
    // therefore hold at zero premium (the weakest buffer) and under a large,
    // asymmetric premium.
    // ─────────────────────────────────────────────────────────────────────────

    function test_pairCollateralInvariant_isRiskPremiumIndependent() public {
        uint256 notional = 1_000_000e6;

        // Zero premium on both sides: the base rate alone must cover the backing.
        _assertPairInvariant(_deployPair(90 days, 100_000_000e6, 0, 0), notional);

        // Large premium on only one side (a dynamic model spiking one leg): the leg with ZERO
        // premium is the stringent case for its invariant direction, and both still hold.
        _assertPairInvariant(_deployPair(90 days, 100_000_000e6, 5e18, 0), notional);
        _assertPairInvariant(_deployPair(90 days, 100_000_000e6, 0, 5e18), notional);
    }

    // ─────────────────────────────────────────────────────────────────────────
    // Negative-rate (Spot) markets. Both collateral formulas key off effectiveRate
    // = abs, so the pair-level rate must be the larger-MAGNITUDE base quote, which
    // is what `abs(twin) > abs(own)` selects. A literal signed max(own, twin) would
    // pick the smaller magnitude when the larger one is negative (e.g. -5% vs -2%
    // picks -2%) and under-collateralize — reintroducing the finding. This asserts
    // the abs form holds where a signed max would fail.
    // ─────────────────────────────────────────────────────────────────────────

    function test_pairCollateralInvariant_holdsForNegativeRateMarkets() public {
        uint256 notional = 1_000_000e6;

        // Larger-magnitude quote on the floating side, negative (stresses I2: the fixed buyer
        // collateral must cover the floating side's larger-magnitude backing).
        _assertPairInvariant(_deploySpotPair(-0.02e18, -0.05e18, 10_000_000e6), notional);
        // Larger-magnitude quote on the fixed side, negative (stresses I1).
        _assertPairInvariant(_deploySpotPair(-0.05e18, -0.02e18, 10_000_000e6), notional);
        // Opposite signs with the larger magnitude negative.
        _assertPairInvariant(_deploySpotPair(0.03e18, -0.06e18, 10_000_000e6), notional);
    }

    /// @dev Opens an equal-notional pair and asserts the collateral invariant in both directions.
    function _assertPairInvariant(Pair memory p, uint256 notional) internal {
        vm.startPrank(trader);
        bytes32 fixedSwap = core.buySwap(p.fixedId, notional, trader, type(int256).max, 0, type(uint256).max);
        bytes32 floatingSwap = core.buySwap(p.floatingId, notional, trader, type(int256).max, 0, type(uint256).max);
        vm.stopPrank();

        (uint256 fixedBuyerCollateral, uint256 fixedBacking,,) = _positionCaps(fixedSwap);
        (uint256 floatingBuyerCollateral, uint256 floatingBacking,,) = _positionCaps(floatingSwap);

        assertGe(floatingBuyerCollateral, fixedBacking, "H-06: floating buyer collateral must cover fixed LP backing");
        assertGe(fixedBuyerCollateral, floatingBacking, "H-06: fixed buyer collateral must cover floating LP backing");
    }

    // ─────────────────────────────────────────────────────────────────────────
    // End-to-end: the exact original PoC scenario (rate high, both legs
    // liquidated by an independent keeper). The trader must not profit.
    // ─────────────────────────────────────────────────────────────────────────

    function test_rateHigh_liquidation_traderCannotProfit() public {
        Pair memory p = _deployPair(90 days, 10_000_000e6);
        uint256 notional = 30_000_000e6;
        uint256 traderStart = token.balanceOf(trader);

        vm.startPrank(trader);
        bytes32 fixedSwap = core.buySwap(p.fixedId, notional, trader, type(int256).max, 0, type(uint256).max);
        bytes32 floatingSwap = core.buySwap(p.floatingId, notional, trader, type(int256).max, 0, type(uint256).max);
        vm.stopPrank();

        (, uint256 fixedBacking,,) = _positionCaps(fixedSwap);
        (uint256 floatingBuyerCollateral,,,) = _positionCaps(floatingSwap);
        // The defect precondition (winning LP cap exceeds losing buyer cap) is now impossible.
        assertGe(floatingBuyerCollateral, fixedBacking, "losing buyer cap must cover winning LP cap");

        // A 600% annualized realized floating rate over 45 days: both equal-notional legs see the
        // same index move, BUY_FIXED wins, BUY_FLOATING loses, and both become liquidatable.
        vm.warp(block.timestamp + p.term / 2);
        _setRealizedIndex(p, 6e18, p.term / 2);

        (, uint8 fixedRecipient) = core.getSwapNetAmount(fixedSwap);
        (, uint8 floatingRecipient) = core.getSwapNetAmount(floatingSwap);
        assertEq(fixedRecipient, 1, "BUY_FIXED buyer wins after the shared rate increase");
        assertEq(floatingRecipient, 0, "BUY_FLOATING buyer loses after the shared rate increase");

        vm.startPrank(keeper);
        core.liquidateSwap(fixedSwap);
        core.liquidateSwap(floatingSwap);
        vm.stopPrank();

        uint256 traderEnd = token.balanceOf(trader);
        assertLe(traderEnd, traderStart, "H-06: equal-notional paired hedge must not profit under liquidation");
    }

    // ─────────────────────────────────────────────────────────────────────────
    // End-to-end: rate high, both legs held to maturity and settled (no
    // liquidation, so the prefunded bounties are returned). Must not profit.
    // ─────────────────────────────────────────────────────────────────────────

    function test_rateHigh_maturity_traderCannotProfit() public {
        Pair memory p = _deployPair(90 days, 10_000_000e6);
        uint256 notional = 30_000_000e6;
        uint256 traderStart = token.balanceOf(trader);

        vm.startPrank(trader);
        bytes32 fixedSwap = core.buySwap(p.fixedId, notional, trader, type(int256).max, 0, type(uint256).max);
        bytes32 floatingSwap = core.buySwap(p.floatingId, notional, trader, type(int256).max, 0, type(uint256).max);
        vm.stopPrank();

        vm.warp(block.timestamp + p.term);
        _setRealizedIndex(p, 6e18, p.term);
        _settleBoth(p, fixedSwap, floatingSwap);

        uint256 traderEnd = token.balanceOf(trader);
        assertLe(traderEnd, traderStart, "H-06: paired hedge must not profit under maturity settlement (rate high)");
    }

    // ─────────────────────────────────────────────────────────────────────────
    // End-to-end: the reverse direction — realized rate stays low, so
    // BUY_FLOATING wins and BUY_FIXED loses. Settled at maturity. Must not
    // profit (the trader pays the bumped-vs-raw spread as intended).
    // ─────────────────────────────────────────────────────────────────────────

    function test_rateLow_maturity_traderCannotProfit() public {
        Pair memory p = _deployPair(90 days, 10_000_000e6);
        uint256 notional = 30_000_000e6;
        uint256 traderStart = token.balanceOf(trader);

        vm.startPrank(trader);
        bytes32 fixedSwap = core.buySwap(p.fixedId, notional, trader, type(int256).max, 0, type(uint256).max);
        bytes32 floatingSwap = core.buySwap(p.floatingId, notional, trader, type(int256).max, 0, type(uint256).max);
        vm.stopPrank();

        vm.warp(block.timestamp + p.term);
        // A low realized rate (10% annualized) sits below both the raw and bumped fixed quotes, so
        // the floating buyer (receives fixed, pays floating) wins and the fixed buyer loses.
        _setRealizedIndex(p, 0.1e18, p.term);

        (, uint8 fixedRecipient) = core.getSwapNetAmount(fixedSwap);
        (, uint8 floatingRecipient) = core.getSwapNetAmount(floatingSwap);
        assertEq(fixedRecipient, 0, "BUY_FIXED buyer loses when realized rate stays low");
        assertEq(floatingRecipient, 1, "BUY_FLOATING buyer wins when realized rate stays low");

        _settleBoth(p, fixedSwap, floatingSwap);

        uint256 traderEnd = token.balanceOf(trader);
        assertLe(traderEnd, traderStart, "H-06: paired hedge must not profit under maturity settlement (rate low)");
    }

    // ─────────────────────────────────────────────────────────────────────────
    // Helpers
    // ─────────────────────────────────────────────────────────────────────────

    /// @dev Deploys a pair with the default (1%) risk premium on both sides.
    function _deployPair(uint32 term, uint256 lpPerSide) internal returns (Pair memory p) {
        return _deployPair(term, lpPerSide, RISK_PREMIUM, RISK_PREMIUM);
    }

    /// @dev Deploys one identically-seeded bumped/raw Cumulative pair over a single cumulative
    ///      reference, each base model behind its production tenor wrapper, and funds the LP pools.
    ///      `fixedRiskPremiumWad` / `floatingRiskPremiumWad` let a test model a dynamic premium
    ///      (including 0 and large/asymmetric spikes) on each side independently.
    function _deployPair(
        uint32 term,
        uint256 lpPerSide,
        uint256 fixedRiskPremiumWad,
        uint256 floatingRiskPremiumWad
    ) internal returns (Pair memory p) {
        p.term = term;

        p.refOracle = new MockOracle();
        p.refOracle.setValue(0);
        int256 oneDayExponent = (RAW_RATE * int256(1 days)) / int256(YEAR);
        p.entryIndex = (RAY * uint256(FixedPointMathLib.expWad(oneDayExponent))) / WAD;
        p.refOracle.setCumulativeIndex(p.entryIndex);

        IndexBaseRateV1 fixedModel = new IndexBaseRateV1(
            p.refOracle,
            IBaseRateMinimum(address(0)),
            1 days,
            4 hours,
            uint64(block.timestamp - 1 days),
            uint192(RAY),
            "coherent bumped model"
        );
        // Shared-ring VIEW over the compounded fixed model (H-02): same ring, so the pair passes
        // createMarket's E615 gate and the quotes cannot invert.
        RawIndexBaseRateV1 floatingModel = new RawIndexBaseRateV1(fixedModel);
        p.fixedBaseOracle = new UpgradableTenorRateOracle(term, Types.RateConvention.Cumulative, address(fixedModel), address(this));
        p.floatingBaseOracle = new UpgradableTenorRateOracle(term, Types.RateConvention.Cumulative, address(floatingModel), address(this));

        MockOracle fixedRiskOracle = new MockOracle();
        fixedRiskOracle.setValue(int256(fixedRiskPremiumWad));
        MockOracle floatingRiskOracle = new MockOracle();
        floatingRiskOracle.setValue(int256(floatingRiskPremiumWad));

        // Bucket layout scaled to the tenor: interval = ceil(term/6) satisfies E729 (interval*6 >= term)
        // and E704 (>= 1200s for these tenors); 25 buckets satisfy E705 (numBuckets >= term/interval + 1 = 11)
        // and E703 (<= 181).
        uint32 bucketInterval = (term + 5) / 6;
        uint32 numBuckets = 25;

        (p.fixedId, p.floatingId) = core.createMarket(
            address(p.refOracle),
            address(p.fixedBaseOracle),
            address(p.floatingBaseOracle),
            address(token),
            LEVERAGE,
            term,
            0.01e18,
            0.85e18,
            0.2e18,
            true,
            0.25e18,
            0.02e18,
            numBuckets,
            bucketInterval,
            address(fixedRiskOracle),
            address(floatingRiskOracle),
            false,
            5e6,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        token.mint(lp, 2 * lpPerSide);
        vm.startPrank(lp);
        token.approve(address(core), type(uint256).max);
        core.supplyCollateral(p.fixedId, lpPerSide, lp, 0);
        core.supplyCollateral(p.floatingId, lpPerSide, lp, 0);
        vm.stopPrank();
    }

    /// @dev Deploys a Spot-convention pair (which permits negative base rates) with the given signed
    ///      per-side base quotes, so the collateral invariant can be checked where a literal signed
    ///      max would pick the wrong (smaller-magnitude) rate. Base oracles are MockOracles
    ///      (rate-valued, un-attested — valid for Spot slots); only the market ids are used.
    function _deploySpotPair(int256 fixedBaseWad, int256 floatingBaseWad, uint256 lpPerSide)
        internal
        returns (Pair memory p)
    {
        uint32 term = 90 days;
        p.term = term;

        MockOracle spotRef = new MockOracle();
        spotRef.setValue(0.05e18); // positive reference (floating) rate — index stays > MIN_INDEX
        p.refOracle = spotRef;

        MockOracle fixedBase = new MockOracle();
        MockOracle floatingBase = new MockOracle();
        fixedBase.setValue(0.01e18); // positive placeholder for the creation-time health probe
        floatingBase.setValue(0.01e18);

        MockOracle riskOracle = new MockOracle();
        riskOracle.setValue(0);

        uint32 bucketInterval = (term + 5) / 6; // E729: interval*6 >= term
        uint32 numBuckets = 25;

        (p.fixedId, p.floatingId) = core.createMarket(
            address(spotRef),
            address(fixedBase),
            address(floatingBase),
            address(token),
            LEVERAGE,
            term,
            0.01e18,
            0.85e18,
            0.2e18,
            true,
            0.25e18,
            0.02e18,
            numBuckets,
            bucketInterval,
            address(riskOracle),
            address(riskOracle),
            false,
            5e6,
            Types.RateConvention.SpotCompoundRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        // Set the (possibly negative) target base quotes now that the market exists.
        fixedBase.setValue(fixedBaseWad);
        floatingBase.setValue(floatingBaseWad);

        token.mint(lp, 2 * lpPerSide);
        vm.startPrank(lp);
        token.approve(address(core), type(uint256).max);
        core.supplyCollateral(p.fixedId, lpPerSide, lp, 0);
        core.supplyCollateral(p.floatingId, lpPerSide, lp, 0);
        vm.stopPrank();
    }

    /// @dev Moves the shared cumulative reference index to reflect `annualizedRateWad` realized
    ///      over `elapsed`, so both legs of the pair observe the same floating accrual.
    function _setRealizedIndex(Pair memory p, uint256 annualizedRateWad, uint256 elapsed) internal {
        uint256 growthWad = (annualizedRateWad * elapsed) / YEAR;
        uint256 currentIndex = (p.entryIndex * (WAD + growthWad)) / WAD;
        p.refOracle.setCumulativeIndex(currentIndex);
    }

    /// @dev Snapshots a post-expiry index for the shared reference, then settles both legs.
    function _settleBoth(Pair memory p, bytes32 fixedSwap, bytes32 floatingSwap) internal {
        core.updateMarketRateIndex(p.fixedId);
        bytes32[] memory ids = new bytes32[](2);
        ids[0] = fixedSwap;
        ids[1] = floatingSwap;
        core.makePayment(ids);
    }

    function _positionCaps(bytes32 swapId)
        internal
        view
        returns (uint256 buyerCollateral, uint256 lpBacking, uint256 utilFee, uint256 bounty)
    {
        (,,,, buyerCollateral,,,,,, lpBacking, utilFee,, bounty) = core.swapPositions(swapId);
    }
}
