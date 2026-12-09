// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";

import {Admin} from "../../contracts/Admin.sol";
import {SwapCore} from "../../contracts/SwapCore.sol";
import {CoreDeployer} from "../base/CoreDeployer.sol";
import {SwapFormulas} from "../../contracts/lib/SwapFormulas.sol";
import {Types} from "../../contracts/interfaces/Types.sol";
import {ICumulativeRateOracle} from "../../contracts/interfaces/External.sol";
import {MockOracle} from "../mocks/MockOracle.sol";
import {
    Market as MorphoMarket,
    MarketParams as MorphoMarketParams
} from "../../contracts/v1.1/oracles/cumulativeIndex/AbstractCumulativeIndexMorpho.sol";
import {CumulativeIndexBorrowMorpho} from "../../contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexBorrowMorpho.sol";
import {MorphoBaseRateV1, IAdaptiveCurveIrm} from "../../contracts/v1.1/oracles/BaseRateAverageIndex/MorphoBaseRateV1.sol";
import {RawMorphoBaseRateV1} from "../../contracts/v1.1/oracles/BaseRateAverageIndex/RawMorphoBaseRateV1.sol";

interface IJensenCanonicalMorpho {
    function market(bytes32 id) external view returns (MorphoMarket memory);
    function idToMarketParams(bytes32 id) external view returns (MorphoMarketParams memory);
    function supplyCollateral(
        MorphoMarketParams memory marketParams,
        uint256 assets,
        address onBehalf,
        bytes calldata data
    ) external;
    function borrow(
        MorphoMarketParams memory marketParams,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        address receiver
    ) external returns (uint256 assetsBorrowed, uint256 sharesBorrowed);
    function supply(
        MorphoMarketParams memory marketParams,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        bytes calldata data
    ) external returns (uint256 assetsSupplied, uint256 sharesSupplied);
    function accrueInterest(MorphoMarketParams memory marketParams) external;
}

interface IJensenCanonicalIrm is IAdaptiveCurveIrm {
    function borrowRateView(MorphoMarketParams memory marketParams, MorphoMarket memory market)
        external
        view
        returns (uint256);
}

contract CanonicalJensenSettlementToken is ERC20 {
    constructor() ERC20("Canonical Jensen USDC", "cjUSDC") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice Canonical Base-fork proof that the RawMorphoBaseRateV1 transform-order loss
///         (M-11) is FIXED. This is the finding's own PoC, unchanged in its external setup —
///         real Morpho Blue and AdaptiveCurveIrm drive every utilization, target-rate, and
///         borrow-index transition, and the future utilization path makes the canonical CC
///         borrow rate mean-revert with the exact lambda and endpoint weight the KAIRO oracle
///         uses — but the assertions are inverted to the post-fix outcome:
///
///           - the raw `BUY_FLOATING` quote is now the rate-space control (~3.44), not the
///             `> 6e18` APY-space overquote the PoC's precondition required;
///           - the fixed receipt no longer exceeds realized floating growth, so through the
///             real `SwapCore` settlement the LP pool RECEIVES the buyer's net (recipient 0)
///             and is NOT drained — inverting the PoC's `recipient == 1` /
///             `poolBefore - poolAfter == poolBacking` full drain.
///
///         M-05 (#1031) is the commit that moved the blend into continuously-compounded rate
///         space and so eliminated this transform-order overquote; this test proves the
///         property end-to-end against the finding's canonical scenario.
///
///         Fork-gated: requires a Base archive RPC in `FORK_RPC_URL` (or `ETH_NODE_URL_BASE`).
///         With neither set the test self-skips so it never breaks the RPC-less CI run
///         (`forge test`); the deterministic regression coverage lives in
///         `MorphoRawApyBlendTransformOrder.t.sol`.
contract MorphoRawApyBlendCanonicalJensenFixedTest is Test, CoreDeployer {
    uint256 private constant FORK_BLOCK = 48_701_889;
    uint256 private constant FORK_TIMESTAMP = 1_784_193_125;
    uint256 private constant WAD = 1e18;
    uint256 private constant YEAR = 365 days;
    uint256 private constant WINDOW = 1 days;
    uint256 private constant SPACING = 4 hours;
    uint256 private constant STEP = 6 hours;
    uint32 private constant TERM = 30 days;
    uint64 private constant LEVERAGE = 3.5e18;
    uint256 private constant TARGET_UTILIZATION = 0.9e18;
    int256 private constant LAMBDA_PER_SECOND_WAD = int256(50e18) / int256(YEAR);

    address private constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address private constant ADAPTIVE_CURVE_IRM = 0x46415998764C29aB2a25CbeA6254146D50D22687;
    bytes32 private constant MARKET_ID = 0x9103c3b4e834476c9a62ea009ba2c884ee42e94e6e314a26f04d312434191836;

    bool private forkReady;

    address private attacker;
    address private lp;
    address private buyer;

    IJensenCanonicalMorpho private morpho = IJensenCanonicalMorpho(MORPHO);
    IJensenCanonicalIrm private irm = IJensenCanonicalIrm(ADAPTIVE_CURVE_IRM);
    MorphoMarketParams private params;
    CumulativeIndexBorrowMorpho private referenceOracle;
    MorphoBaseRateV1 private fixedBaseOracle;
    RawMorphoBaseRateV1 private floatingBaseOracle;

    function setUp() public {
        // Require an explicit Base archive RPC. The PoC pins block 48_701_889, which public
        // endpoints do not serve — so we do NOT fall back to a public default (that would
        // revert setUp and fail CI). No RPC configured -> forkReady stays false -> self-skip.
        string memory rpc = vm.envOr("FORK_RPC_URL", vm.envOr("ETH_NODE_URL_BASE", string("")));
        if (bytes(rpc).length == 0) return;

        vm.createSelectFork(rpc, FORK_BLOCK);
        assertEq(block.timestamp, FORK_TIMESTAMP, "pinned fork timestamp");

        attacker = makeAddr("canonical-jensen-attacker");
        lp = makeAddr("canonical-jensen-lp");
        buyer = makeAddr("canonical-jensen-buyer");

        params = morpho.idToMarketParams(MARKET_ID);
        assertEq(params.loanToken, 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913, "USDC loan token");
        assertEq(params.collateralToken, 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf, "cbBTC collateral");
        assertEq(params.irm, ADAPTIVE_CURVE_IRM, "canonical AdaptiveCurveIrm");
        assertEq(params.lltv, 0.86e18, "configured LLTV");

        _raiseCanonicalMarketUtilization();
        forkReady = true;
    }

    function test_canonicalApySpaceBlendNoLongerDrainsThirtyDayThreePointFiveXPool() public {
        if (!forkReady) {
            emit log("SKIPPED: set FORK_RPC_URL (or ETH_NODE_URL_BASE) to a Base archive node to run this fork PoC");
            return;
        }

        uint256 stressStart = block.timestamp;

        // Canonical, in-range 100% utilization moves rateAtTarget to its 200% annual
        // cap. Fresh supply after each ordinary accrual keeps the next interval at 100%.
        for (uint256 day = 1; day <= 30; ++day) {
            vm.warp(stressStart + day * 1 days);
            morpho.accrueInterest(params);
            _setUtilization(WAD);
        }
        int256 annualTargetAtCap = irm.rateAtTarget(MARKET_ID) * int256(YEAR);
        assertGe(annualTargetAtCap, 1.99e18, "canonical target reaches 200% cap");
        assertLe(annualTargetAtCap, 2e18, "canonical target respects cap");

        _deployKairoOracles();

        // Build an exact one-day, canonical 100%-utilization spot window. The target
        // remains capped while AdaptiveCurveIrm returns approximately 4x target.
        uint256 windowStart = block.timestamp;
        for (uint256 sample = 1; sample <= WINDOW / SPACING; ++sample) {
            vm.warp(windowStart + sample * SPACING);
            morpho.accrueInterest(params);
            _setUtilization(WAD);
            fixedBaseOracle.poke(); // floatingBaseOracle is a view over this ring (no poke of its own)
        }

        (int256 productionQuote, bool quoteOk) = floatingBaseOracle.getRateByTenor(TERM);
        assertTrue(quoteOk, "raw quote valid");
        // M-11 FIXED (was `assertGt(productionQuote, 6e18)`): the CC-space blend returns the
        // rate-space control (~3.44), so the PoC's overquote precondition no longer holds.
        assertLt(productionQuote, 6e18, "no APY-space overquote: PoC precondition (>6e18) fails post-fix");
        assertGt(productionQuote, 0, "quote positive");

        (SwapCore core, CanonicalJensenSettlementToken token, bytes32 floatingId, bytes32 swapId) =
            _openMaximumFloatingSwap(productionQuote);

        (
            ,,,,,
            uint256 notional,
            int256 storedBaseRate,,
            uint256 entryTimestamp,
            uint256 entryIndex,
            uint256 poolBacking,
            uint256 utilFee,
            uint256 riskPremium,
        ) = core.swapPositions(swapId);
        assertEq(storedBaseRate, productionQuote, "entry stores the CC-space quote");
        assertEq(riskPremium, 0.005e18, "realistic lower-side premium included");
        assertGe(utilFee, 0.01e18, "configured utilization defense is active");
        assertGt(poolBacking, 980_000e6, "nearly all LP reserve backs the swap");

        // Above target utilization, AdaptiveCurveIrm's curve is
        // rate = rateAtTarget * (1 + 3 * normalizedError). Supplying to
        // u(t) = 90% + 10%*exp(-lambda*t) therefore makes the deployed IRM return
        // r(t) = target * (1 + 3*exp(-lambda*t)). The target stays pinned at its
        // upper cap throughout because every interval remains above 90% utilization.
        uint256 integratedAnnualCc;
        for (uint256 elapsed; elapsed < TERM; elapsed += STEP) {
            uint256 averageDecay = _intervalAverageDecay(elapsed, elapsed + STEP);
            uint256 intervalUtilization = TARGET_UTILIZATION + 0.1e18 * averageDecay / WAD;
            _setUtilization(intervalUtilization);

            uint256 annualCc = irm.borrowRateView(params, morpho.market(MARKET_ID)) * YEAR;
            uint256 expectedAnnualCc = uint256(annualTargetAtCap) * (WAD + 3 * averageDecay) / WAD;
            assertApproxEqAbs(annualCc, expectedAnnualCc, 2e13, "canonical IRM follows rate-space path");
            integratedAnnualCc += annualCc * STEP;

            vm.warp(entryTimestamp + elapsed + STEP);
            morpho.accrueInterest(params);
        }
        assertEq(irm.rateAtTarget(MARKET_ID) * int256(YEAR), annualTargetAtCap, "target remains pinned at cap");

        (uint256 closingIndex, bool indexOk) = referenceOracle.getCumulativeIndex();
        assertTrue(indexOk, "closing reference index valid");
        int256 realizedFloatingRate =
            SwapFormulas.deriveRateFromIndex(entryIndex, closingIndex, TERM, Types.RateConvention.Cumulative);
        int256 rateSpaceControl = int256(integratedAnnualCc / TERM);

        int256 fixedPayment = SwapFormulas.calculateSwapPayment(notional, productionQuote, TERM, 0, 0);
        int256 floatingPayment =
            SwapFormulas.calculateSwapPayment(notional, realizedFloatingRate, TERM, utilFee, riskPremium);

        // M-11 FIXED (was `assertGt(productionQuote, rateSpaceControl)`): the CC-space blend
        // equals the average canonical CC rate along the same mean-reversion path — the raw
        // quote no longer sits above it.
        assertApproxEqRel(uint256(productionQuote), uint256(rateSpaceControl), 1e17, "raw quote ~= rate-space control");
        // M-11 FIXED (was `assertGt(fixedPayment, floatingPayment)` + loss > reserve): the fixed
        // receipt does not exceed floating growth plus the util fee and risk premium, so no LP
        // collateral can transfer to the buyer.
        assertLe(fixedPayment, floatingPayment, "fixed receipt <= floating growth + defenses (no drain)");
        uint256 poolSurplus = uint256(floatingPayment - fixedPayment);

        (uint256 netAmount, uint8 recipient) = core.getSwapNetAmount(swapId);
        // M-11 FIXED (was `recipient == 1` / `netAmount == poolBacking`): the BUY_FLOATING buyer
        // OWES the pool, so the LP side receives the net (recipient 0), capped at buyer margin.
        assertEq(uint256(recipient), 0, "LP pool receives the net - buyer owes (inverts the PoC drain)");
        assertGt(netAmount, 0, "buyer owes a positive net to the pool");

        (, uint256 poolBefore,) = core.getPoolMetrics(floatingId);
        uint256 buyerBefore = token.balanceOf(buyer);
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        core.makePayment(ids);
        (, uint256 poolAfter, uint256 lockedAfter) = core.getPoolMetrics(floatingId);

        // M-11 FIXED (was `poolBefore - poolAfter == poolBacking`): the LP pool is NOT drained —
        // it gains the buyer's net payment. Backing still unlocks, and the buyer does not walk
        // away with the reserve.
        assertGe(poolAfter, poolBefore, "LP pool is not drained: it gains the buyer's net payment");
        assertEq(lockedAfter, 0, "backing unlocks after settlement");
        // Underflow-safe: buyer may end either side of buyerBefore (net owed vs collateral
        // refund), but never walks away with the reserve the PoC drained.
        assertLt(token.balanceOf(buyer), buyerBefore + poolBacking, "buyer does not receive the reserve");

        emit log_named_decimal_int("canonical target annual CC", annualTargetAtCap, 18);
        emit log_named_decimal_int("production raw 30d quote (fixed)", productionQuote, 18);
        emit log_named_decimal_int("rate-space 30d control", rateSpaceControl, 18);
        emit log_named_decimal_int("realized 30d floating rate", realizedFloatingRate, 18);
        emit log_named_decimal_int("fixed leg payment", fixedPayment, 6);
        emit log_named_decimal_int("floating leg payment + defenses", floatingPayment, 6);
        emit log_named_decimal_uint("pool surplus vs buyer (no drain)", poolSurplus, 6);
        emit log_named_decimal_uint("reserved LP backing", poolBacking, 6);
        emit log_named_decimal_uint("LP pool delta (>= 0)", poolAfter - poolBefore, 6);
    }

    function _intervalAverageDecay(uint256 startElapsed, uint256 endElapsed) private pure returns (uint256) {
        int256 decayStart = FixedPointMathLib.expWad(-LAMBDA_PER_SECOND_WAD * int256(startElapsed));
        int256 decayEnd = FixedPointMathLib.expWad(-LAMBDA_PER_SECOND_WAD * int256(endElapsed));
        uint256 lambdaInterval = uint256(LAMBDA_PER_SECOND_WAD * int256(endElapsed - startElapsed));
        return uint256(decayStart - decayEnd) * WAD / lambdaInterval;
    }

    function _setUtilization(uint256 utilizationWad) private {
        MorphoMarket memory m = morpho.market(MARKET_ID);
        uint256 targetSupplyAssets = (uint256(m.totalBorrowAssets) * WAD + utilizationWad - 1) / utilizationWad;
        if (targetSupplyAssets <= uint256(m.totalSupplyAssets)) return;

        uint256 additionalSupply = targetSupplyAssets - uint256(m.totalSupplyAssets);
        deal(params.loanToken, attacker, additionalSupply, true);
        vm.startPrank(attacker);
        IERC20(params.loanToken).approve(MORPHO, additionalSupply);
        morpho.supply(params, additionalSupply, 0, attacker, "");
        vm.stopPrank();
    }

    function _raiseCanonicalMarketUtilization() private {
        MorphoMarket memory before = morpho.market(MARKET_ID);
        uint256 availableLiquidity = uint256(before.totalSupplyAssets) - uint256(before.totalBorrowAssets);
        assertGt(availableLiquidity, 1e6, "live market has borrowable USDC");

        uint256 collateral = 25_000e8;
        deal(params.collateralToken, attacker, collateral, true);
        vm.startPrank(attacker);
        IERC20(params.collateralToken).approve(MORPHO, collateral);
        morpho.supplyCollateral(params, collateral, attacker, "");
        morpho.borrow(params, availableLiquidity - 1e6, 0, attacker, attacker);
        vm.stopPrank();
        _setUtilization(WAD);
    }

    function _deployKairoOracles() private {
        referenceOracle = new CumulativeIndexBorrowMorpho(MORPHO, MARKET_ID, 1, 1e6, "Canonical Morpho borrow index");
        (uint256 seedIndex, bool valid) = referenceOracle.getCumulativeIndex();
        assertTrue(valid, "canonical cumulative source valid");

        fixedBaseOracle = new MorphoBaseRateV1(
            ICumulativeRateOracle(address(referenceOracle)),
            MORPHO,
            IAdaptiveCurveIrm(ADAPTIVE_CURVE_IRM),
            MARKET_ID,
            WINDOW,
            SPACING,
            uint64(block.timestamp - WINDOW),
            uint192(seedIndex),
            "Canonical fixed Morpho base"
        );
        // Shared-ring VIEW over the compounded parent (H-02): reads the parent's blended CC rate.
        floatingBaseOracle = new RawMorphoBaseRateV1(fixedBaseOracle);
    }

    function _openMaximumFloatingSwap(int256 entryQuote)
        private
        returns (SwapCore core, CanonicalJensenSettlementToken token, bytes32 floatingId, bytes32 swapId)
    {
        token = new CanonicalJensenSettlementToken();
        MockOracle risk = new MockOracle();
        risk.setValue(0.005e18);
        core = deployCore(address(new Admin(address(0), 0, address(0), 0)));

        (, floatingId) = core.createMarket(
            address(referenceOracle),
            address(fixedBaseOracle),
            address(floatingBaseOracle),
            address(token),
            LEVERAGE,
            TERM,
            0.01e18,
            0.85e18,
            0.2e18,
            true,
            0.25e18,
            0.02e18,
            // numBuckets / bucketInterval. Was `61, 12 hours` and started reverting E729 with
            // #1071, which INVERTED that constraint: bucketInterval used to be CAPPED at
            // swapTerm / MIN_BUCKETS_FOR_SAFETY (an accuracy floor forcing many fine buckets),
            // and is now FLOORED at swapTerm / MAX_ACTIVE_WINDOWS (a DoS ceiling on active
            // windows). At MAX_ACTIVE_WINDOWS = 6 the floor for TERM = 30d is EXACTLY 5d, so
            // `8 x 5d` sits right on it (satisfying E703/E704/E705/E729) — any TERM or
            // MAX_ACTIVE_WINDOWS change must retune this pair together.
            //
            // #1071 updated the ordinary suites but not this file, because it is fork-gated and
            // CI never sets FORK_RPC_URL - so the break went unnoticed. Same reason the sibling
            // PoC in zz_POCs/ carries the identical config comment.
            8,
            5 days,
            address(risk),
            address(risk),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        uint256 lpAmount = 1_000_000e6;
        token.mint(lp, lpAmount);
        vm.startPrank(lp);
        token.approve(address(core), lpAmount);
        core.supplyCollateral(floatingId, lpAmount, lp, 0);
        vm.stopPrank();

        uint256 maxNotional = SwapFormulas.calculateAvailableLiquidity(lpAmount, entryQuote, TERM, LEVERAGE);
        uint256 notional = maxNotional * 99 / 100;
        token.mint(buyer, notional * 2);
        vm.startPrank(buyer);
        token.approve(address(core), type(uint256).max);
        swapId = core.buySwap(floatingId, notional, buyer, type(int256).max, 0, type(uint256).max);
        vm.stopPrank();
    }
}
