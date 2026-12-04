// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import { Types } from "../../contracts/interfaces/Types.sol";
import { Errors } from "../../contracts/lib/Errors.sol";
import { SwapFormulas } from "../../contracts/lib/SwapFormulas.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { CumulativeIndexBorrowAave, IAavePool } from "../../contracts/oracles/cumulativeIndex/CumulativeIndexBorrowAave.sol";
import { IndexBaseRateV1, RawIndexBaseRateV1 } from "../../contracts/oracles/BaseRateAverageIndex/IndexBaseRateV1.sol";
import { AaveBaseBorrowRateMinimum } from "../../contracts/oracles/BaseRateAverageIndex/AaveBaseBorrowRateMinimum.sol";
import { RiskRateOracle } from "../../contracts/oracles/RiskRateOracle.sol";
import { UpgradableTenorRateOracle } from "../../contracts/oracles/wrappers/UpgradableTenorRateOracle.sol";
import { UpgradableSidedPremiumOracle } from "../../contracts/oracles/wrappers/UpgradableSidedPremiumOracle.sol";
import { ICumulativeRateOracle } from "../../contracts/interfaces/External.sol";
import { IBaseRateMinimum } from "../../contracts/oracles/BaseRateAverageIndex/IBaseRateMinimum.sol";

// Deterministic external Aave V3 variable-debt-index surface (verbatim from the auditor PoC).
contract CAND001SeverityAavePool {
    uint256 public variableDebtIndex;
    constructor(uint256 initialIndex) { variableDebtIndex = initialIndex; }
    function setVariableDebtIndex(uint256 newIndex) external { variableDebtIndex = newIndex; }
    function getReserveNormalizedVariableDebt(address) external view returns (uint256) { return variableDebtIndex; }
    // Nonzero scaled debt keeps the adapter on the projected-index path; the pool is its own debt token.
    function scaledTotalSupply() external pure returns (uint256) { return 1; }
    function getReserveData(address) external view returns (IAavePool.ReserveDataLegacy memory r) {
        r.variableBorrowIndex = uint128(variableDebtIndex);
        r.variableDebtTokenAddress = address(this);
    }
}

contract CAND001SeverityAaveStrategy {
    uint256 public immutable baseVariableBorrowRateRay;
    constructor(uint256 rateRay) { baseVariableBorrowRateRay = rateRay; }
    function getBaseVariableBorrowRate(address) external view returns (uint256) { return baseVariableBorrowRateRay; }
}

contract CAND001SeverityAaveDataProvider {
    address public immutable strategy;
    address public immutable variableDebtToken;
    constructor(address strategy_, address variableDebtToken_) { strategy = strategy_; variableDebtToken = variableDebtToken_; }
    function getInterestRateStrategyAddress(address) external view returns (address) { return strategy; }
    function getReserveTokensAddresses(address) external view returns (address, address, address) {
        return (address(0), address(0), variableDebtToken);
    }
}

/// @notice Inverted CAND-001 (H-02). The auditor PoC wired the BUY_FIXED and BUY_FLOATING sides to
///         TWO INDEPENDENT `IndexBaseRateV1`/`RawIndexBaseRateV1` rings over one Aave source, poked only
///         the raw ring at the rate-change boundary, and drained ~80% of the floating LP pool. This
///         test proves the shared-ring fix resolves it:
///
///           1. The auditor's exact independent-ring topology now REVERTS at `createMarket` with E615 —
///              the exploit cannot even be set up.
///           2. With the correct shared-ring wiring (raw = view over the compounded parent), running the
///              auditor's identical 5%→20% history, the fixed (compounded) quote is NEVER below the raw
///              (floating) quote — the negation of the PoC precondition `assertLt(fixedQuote,
///              floatingQuote)` — so the auditor's own `uncappedPairedGain` drain quantity is ≤ 0.
contract CAND001HighSeverityEnvelopeResolvedTest is BaseTest {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant START_TIME = 1_800_000_000;
    uint256 internal constant WINDOW = 12 hours;
    uint256 internal constant SPACING = 12 hours;
    uint32 internal constant TERM = 1 days;
    uint64 internal constant LEVERAGE = 3.5e18;
    uint256 internal constant LP_AMOUNT = 1_000_000e6;
    uint256 internal constant TARGET_UTILIZATION = 0.8e18;
    uint256 internal constant UTIL_SLOPE = 0.01e18;
    uint256 internal constant KINK = 0.85e18;
    uint256 internal constant MAX_KINK_FEE = 0.2e18;
    uint256 internal constant PROTOCOL_FEE_RATE = 0.002e18;
    int256 internal constant NORMAL_RATE = 0.05e18;
    int256 internal constant SPIKE_RATE = 0.2e18;
    int256 internal constant RISK_PREMIUM = 0.005e18;
    uint256 internal constant SIGNER_PK = 0xA11CE;

    address internal aaveAsset = address(0xA11CE);
    address internal attacker;
    address internal feeRecipient;
    uint256 internal sourceTimestamp;

    CAND001SeverityAavePool internal aavePool;
    CumulativeIndexBorrowAave internal aaveReference;
    AaveBaseBorrowRateMinimum internal aaveFloor;
    IndexBaseRateV1 internal fixedModel;
    UpgradableTenorRateOracle internal fixedWrapper;
    RiskRateOracle internal riskOracle;
    UpgradableSidedPremiumOracle internal upperRiskWrapper;
    UpgradableSidedPremiumOracle internal lowerRiskWrapper;

    struct PositionSnapshot {
        uint256 buyerCollateral;
        uint256 notional;
        int256 baseRate;
        int256 swapRate;
        uint256 entryTimestamp;
        uint256 entryIndex;
        uint256 lpBacking;
        uint256 utilFee;
        uint256 riskPremium;
        uint256 bounty;
    }

    function setUp() public override {
        super.setUp();
        vm.warp(START_TIME);
        sourceTimestamp = START_TIME;
        attacker = makeAddr("cand-001-resolved-attacker");
        feeRecipient = makeAddr("cand-001-resolved-fee-recipient");

        admin = new Admin(feeRecipient, PROTOCOL_FEE_RATE, address(0), 0);
        swapCore = deployCore(address(admin));

        aavePool = new CAND001SeverityAavePool(RAY);
        aaveReference = new CumulativeIndexBorrowAave(address(aavePool), aaveAsset, "Aave V3 USDC borrow cumulative index");
        CAND001SeverityAaveStrategy strategy = new CAND001SeverityAaveStrategy(0.02e27);
        aaveFloor = new AaveBaseBorrowRateMinimum(address(new CAND001SeverityAaveDataProvider(address(strategy), address(aavePool))), aaveAsset);

        fixedModel = _newRing("Aave USDC borrow bumped ring");
        fixedWrapper = new UpgradableTenorRateOracle(TERM, Types.RateConvention.Cumulative, address(fixedModel), address(this));

        riskOracle = _deployRiskOracle();
        _postRisk(START_TIME);
        upperRiskWrapper = new UpgradableSidedPremiumOracle(true, TERM, address(riskOracle), address(this));
        lowerRiskWrapper = new UpgradableSidedPremiumOracle(false, TERM, address(riskOracle), address(this));
    }

    // ── 1. The auditor's independent-ring topology is rejected at creation ────

    function test_auditorIndependentRingTopology_nowRevertsE615() public {
        // The auditor's raw side was an INDEPENDENT ring over the same source. Post-fix that shape is a
        // RawIndexBaseRateV1 view bound to a DIFFERENT compounded ring — the closest faithful
        // reproduction of two divergent histories — and it can no longer be paired with `fixedModel`.
        IndexBaseRateV1 independentRing = _newRing("Aave USDC borrow raw independent ring");
        RawIndexBaseRateV1 floatingModel = new RawIndexBaseRateV1(independentRing);
        UpgradableTenorRateOracle floatingWrapper =
            new UpgradableTenorRateOracle(TERM, Types.RateConvention.Cumulative, address(floatingModel), address(this));

        assertTrue(fixedWrapper.baseRateRing() != floatingWrapper.baseRateRing(), "rings differ (auditor topology)");
        vm.expectRevert(Errors.E615.selector);
        _createScopedMarket(address(floatingWrapper));
    }

    // ── 2. Shared-ring wiring eliminates the inversion the drain relied on ─────

    function test_sharedRing_eliminatesInversion_noPairedGain() public {
        // Correct wiring: the raw floating oracle is a VIEW over the compounded fixed ring.
        RawIndexBaseRateV1 floatingModel = new RawIndexBaseRateV1(fixedModel);
        UpgradableTenorRateOracle floatingWrapper =
            new UpgradableTenorRateOracle(TERM, Types.RateConvention.Cumulative, address(floatingModel), address(this));
        assertEq(fixedWrapper.baseRateRing(), floatingWrapper.baseRateRing(), "one shared ring");

        (bytes32 fixedMarket, bytes32 floatingMarket) = _createScopedMarket(address(floatingWrapper));
        _supplyCollateral(lp1, fixedMarket, LP_AMOUNT);
        _supplyCollateral(lp2, floatingMarket, LP_AMOUNT);

        // The auditor's exact history: 12h at 5%, then 12h at 20%. Only the ONE shared ring is poked.
        _advanceSource(NORMAL_RATE);
        fixedModel.poke();
        _advanceSource(SPIKE_RATE);
        _postRisk(sourceTimestamp);

        (int256 fixedQuote, bool fOk) = fixedWrapper.getRateByTenor(TERM);
        (int256 floatingQuote, bool flOk) = floatingWrapper.getRateByTenor(TERM);
        assertTrue(fOk && flOk, "both quotes healthy");

        // Auditor asserted `assertLt(fixedQuote, floatingQuote)` (the inversion). It is now impossible.
        assertGe(fixedQuote, floatingQuote, "compounded fixed quote never below raw floating quote");

        // Open the auditor's paired equal-notional positions and recompute the auditor's own drain
        // quantity `uncappedPairedGain`. With the inversion gone it is <= 0: the pair cannot profit,
        // so LP pools cannot be drained.
        uint256 floatingCapacity = SwapFormulas.calculateAvailableLiquidity(LP_AMOUNT, floatingQuote, TERM, LEVERAGE);
        uint256 notional = Math.mulDiv(floatingCapacity, TARGET_UTILIZATION, WAD);

        token.mint(attacker, notional);
        vm.prank(attacker);
        token.approve(address(swapCore), type(uint256).max);

        // maxMarkup / rateBound caps disabled — we assert on the resulting position, not slippage.
        vm.prank(attacker);
        bytes32 fixedSwap =
            swapCore.buySwap(fixedMarket, notional, attacker, type(int256).max, type(uint256).max, type(uint256).max);
        vm.prank(attacker);
        bytes32 floatingSwap =
            swapCore.buySwap(floatingMarket, notional, attacker, type(int256).min, type(uint256).max, type(uint256).max);

        PositionSnapshot memory fx = _position(fixedSwap);
        PositionSnapshot memory fl = _position(floatingSwap);

        int256 uncappedPairedGain = SwapFormulas.calculateSwapPayment(notional, fl.baseRate, TERM, 0, 0)
            - SwapFormulas.calculateSwapPayment(notional, fx.swapRate, TERM, 0, 0)
            - SwapFormulas.calculateSwapPayment(notional, 0, TERM, fl.utilFee, fl.riskPremium);

        emit log_named_int("resolved.fixed_quote_wad", fixedQuote);
        emit log_named_int("resolved.floating_quote_wad", floatingQuote);
        emit log_named_int("resolved.base_spread_wad", fixedQuote - floatingQuote);
        emit log_named_int("resolved.uncapped_paired_gain_atomic_usdc", uncappedPairedGain);
        assertLe(uncappedPairedGain, 0, "paired position is not profitable (no LP drain)");
    }

    // ── Helpers (ported from the auditor PoC) ─────────────────────────────────

    function _newRing(string memory desc) internal returns (IndexBaseRateV1) {
        return new IndexBaseRateV1(
            ICumulativeRateOracle(address(aaveReference)),
            IBaseRateMinimum(address(aaveFloor)),
            WINDOW,
            SPACING,
            uint64(START_TIME - WINDOW),
            uint192(RAY),
            desc
        );
    }

    function _createScopedMarket(address floatingWrapper) internal returns (bytes32, bytes32) {
        return swapCore.createMarket(
            address(aaveReference),
            address(fixedWrapper),
            floatingWrapper,
            address(token),
            LEVERAGE,
            TERM,
            UTIL_SLOPE,
            KINK,
            MAX_KINK_FEE,
            true,
            0.25e18,
            0.02e18,
            // E729: interval >= TERM/MAX_ACTIVE_WINDOWS = 86400/6 = 14400s; 25 buckets >= 86400/14400 + 1 = 7 (E705).
            25,
            14400,
            address(upperRiskWrapper),
            address(lowerRiskWrapper),
            false,
            1e6,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    function _advanceSource(int256 annualRate) internal {
        uint256 nextIndex = SwapFormulas.calculateNewRateIndex(aavePool.variableDebtIndex(), annualRate, SPACING);
        sourceTimestamp += SPACING;
        vm.warp(sourceTimestamp);
        aavePool.setVariableDebtIndex(nextIndex);
    }

    function _deployRiskOracle() internal returns (RiskRateOracle) {
        address[] memory signers = new address[](1);
        signers[0] = vm.addr(SIGNER_PK);
        return new RiskRateOracle(
            "Aave V3 USDC borrow risk premium", 1 days, 0.2e18, 1e18, 0.005e18, 10e18, 0, 10 minutes,
            _riskTenors(), signers, 1, true
        );
    }

    function _postRisk(uint256 observedAt) internal {
        uint256[] memory tenors = _riskTenors();
        int256[] memory upRates = new int256[](tenors.length);
        int256[] memory loRates = new int256[](tenors.length);
        for (uint256 i = 0; i < tenors.length; i++) { upRates[i] = RISK_PREMIUM; loRates[i] = RISK_PREMIUM; }
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 structHash = keccak256(
            abi.encode(
                riskOracle.RISK_PREMIUM_UPDATE_TYPEHASH(), deadline, observedAt,
                keccak256(abi.encodePacked(tenors)), keccak256(abi.encodePacked(upRates)), keccak256(abi.encodePacked(loRates))
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", riskOracle.domainSeparator(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_PK, digest);
        bytes[] memory signatures = new bytes[](1);
        signatures[0] = abi.encodePacked(r, s, v);
        riskOracle.postRiskPremiums(tenors, upRates, loRates, observedAt, deadline, signatures);
    }

    function _riskTenors() internal pure returns (uint256[] memory tenors) {
        tenors = new uint256[](6);
        tenors[0] = 1 days; tenors[1] = 30 days; tenors[2] = 60 days;
        tenors[3] = 90 days; tenors[4] = 180 days; tenors[5] = 365 days;
    }

    function _position(bytes32 swapId) internal view returns (PositionSnapshot memory p) {
        (
            ,,,,
            p.buyerCollateral, p.notional, p.baseRate, p.swapRate, p.entryTimestamp,
            p.entryIndex, p.lpBacking, p.utilFee, p.riskPremium, p.bounty
        ) = swapCore.swapPositions(swapId);
    }
}
