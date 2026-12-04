// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import { Types } from "../../contracts/interfaces/Types.sol";
import { Utils } from "../../contracts/lib/Utils.sol";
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

// Deterministic external Aave V3 variable-debt-index surface (same shape as the CAND-001 PoCs).
contract M19AavePool {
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

contract M19AaveStrategy {
    uint256 public immutable baseVariableBorrowRateRay;
    constructor(uint256 rateRay) { baseVariableBorrowRateRay = rateRay; }
    function getBaseVariableBorrowRate(address) external view returns (uint256) { return baseVariableBorrowRateRay; }
}

contract M19AaveDataProvider {
    address public immutable strategy;
    address public immutable variableDebtToken;
    constructor(address strategy_, address variableDebtToken_) { strategy = strategy_; variableDebtToken = variableDebtToken_; }
    function getInterestRateStrategyAddress(address) external view returns (address) { return strategy; }
    function getReserveTokensAddresses(address) external view returns (address, address, address) {
        return (address(0), address(0), variableDebtToken);
    }
}

/// @notice Test-only control surface. The inherited production implementation is unchanged — this
///         adds an external function and overrides nothing. `accrueBeforePoolGain` performs exactly
///         the ordering `Utils.accrueUtilAvg` documents as mandatory ("MUST be called with the
///         PRE-mutation totalCollateral, BEFORE the caller changes it"), so the production branch
///         can be diffed against a same-state control.
contract M19AccrualControlCore is SwapCore {
    constructor(address admin_) SwapCore(admin_) {}

    function accrueBeforePoolGain(bytes32 marketId) external {
        Types.Market storage market = markets[marketId];
        require(market.exists, "unknown market");
        // Mirrors supplyCollateral: store the CLAMPED min(EMA, spot) return, never the raw EMA.
        utilAcc[marketId].avgTotalCollateral =
            Utils.accrueUtilAvg(utilAcc[marketId], market.pool.totalCollateral, UTIL_AVG_WINDOW);
    }
}

/// @notice M-19 — a realized settlement gain was retroactively "seasoned" into the utilization-fee EMA.
///
///         `Utils.accrueUtilAvg` requires the PRE-mutation `pool.totalCollateral`. LP supply and
///         withdrawal honour it; settlement and liquidation did not — `Utils._applyPoolValueChanges`
///         (reached from `settleSwap` and `liquidateSwap`) moved pool value with no accrual. Once
///         `utilAcc.lastUpdate` was a full `UTIL_AVG_WINDOW` old, `SwapFormulas.projectUtilAvg`'s
///         full-window branch returned the POST-gain spot verbatim, crediting the entire realized
///         gain with an hour of residence it never had. Seasoned capacity rose, the next buy in that
///         same block was undercharged, and the undercharge became a matching terminal loss for LPs.
///
///         Attack shape (this test): let the accumulator go quiet for a window, close a losing
///         BUY_FIXED position so buyer collateral lands in the LP pool, then buy large in the same
///         block. `exitSwapEarly` is buyer-controlled and `liquidateSwap` is permissionless, so the
///         ordering is attacker-selectable — the `SwapCore` comment calling this credit
///         "non-attacker-controllable" was the incorrect part.
///
///         PRE-FIX MEASUREMENT ON THIS TREE (this exact configuration, run against the parent of the
///         fix commit). The auditor's figures came from the `kairos-guardian` fork, which forked at
///         580875df — before the bucket rate-band rework — so they are not comparable; these are:
///
///           seasoned LP pool                    1,000.000000 USDC
///           sacrificial notional               25,498.410947 USDC
///           realized pool gain on close           157.841349 USDC   (15.8% of the pool)
///           target notional                   987,879.439114 USDC
///           utilization fee charged (buggy)      0.5678039452450904 %
///           utilization fee charged (control)    2.6740754877831343 %
///           attacker terminal gain                488.628340 USDC
///           LP terminal revenue loss              488.628340 USDC   (exactly zero-sum)
///           net of the sacrificial payment        330.786991 USDC
///
///         The fix accrues on the pre-mutation total at both SwapCore call sites, so the production
///         branch now matches the control exactly and every figure above collapses to zero.
contract M19PoolGainSeasoningResolvedTest is BaseTest {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant START_TIME = 1_900_000_000;
    uint256 internal constant TWAR_WINDOW = 12 hours;
    uint256 internal constant SPACING = 2 hours;
    uint32 internal constant TERM = uint32(30 days);
    uint64 internal constant LEVERAGE = 3.5e18;
    uint256 internal constant UTIL_SLOPE = 0.01e18;
    uint256 internal constant KINK = 0.85e18;
    uint256 internal constant MAX_KINK_FEE = 0.2e18;
    uint256 internal constant EARLY_EXIT_FEE = 0.25e18;
    uint256 internal constant LIQUIDATION_INCENTIVE = 0.02e18;
    int256 internal constant SOURCE_RATE = 0.05e18;
    // Intended Aave-borrow validation convention used elsewhere in the audit: 50 bp.
    int256 internal constant RISK_PREMIUM = 0.005e18;
    uint256 internal constant SIGNER_PK = 0xB0B;

    uint256 internal constant POOL_DEPOSIT = 1_000e6;
    /// @dev Fractions of the pool's notional capacity, in WAD. The guardian PoC hardcoded
    ///      220_880e6 / 800_000e6 against a 1_000e6 pool; those were fitted to the pre-rate-band
    ///      fee surface, so size off live capacity instead.
    uint256 internal constant SACRIFICIAL_FRACTION = 0.03e18;
    uint256 internal constant TARGET_FRACTION = 0.92e18;
    uint256 internal constant WINDOW = 1 hours; // mirrors SwapCore.UTIL_AVG_WINDOW

    address internal aaveAsset = address(0xA11CE);

    M19AavePool internal aavePool;
    CumulativeIndexBorrowAave internal aaveReference;
    AaveBaseBorrowRateMinimum internal aaveFloor;
    IndexBaseRateV1 internal fixedModel;
    UpgradableTenorRateOracle internal fixedWrapper;
    UpgradableTenorRateOracle internal floatingWrapper;
    RiskRateOracle internal riskOracle;
    UpgradableSidedPremiumOracle internal upperRiskWrapper;
    UpgradableSidedPremiumOracle internal lowerRiskWrapper;

    bytes32 internal fixedMarket;
    /// @dev One address funds and owns BOTH legs — the sacrificial close and the target buy — so the
    ///      measured branch delta is the attacker's own aggregate, not a transfer between two parties.
    address internal attacker;

    function setUp() public override {
        super.setUp();
        vm.warp(START_TIME);
        attacker = makeAddr("m19-attacker");

        // Zero protocol fee so the settlement transfer is exactly zero-sum between buyer and pool.
        admin = new Admin(address(0), 0, address(0), 0);
        swapCore = new M19AccrualControlCore(address(admin));

        // Production reference oracle: Aave V3 variable-debt cumulative index, seeded 12h of 5%.
        aavePool = new M19AavePool(_growCc(RAY, SOURCE_RATE, TWAR_WINDOW));
        aaveReference = new CumulativeIndexBorrowAave(address(aavePool), aaveAsset, "Aave V3 USDC variable borrow index");
        M19AaveStrategy strategy = new M19AaveStrategy(0.02e27);
        aaveFloor = new AaveBaseBorrowRateMinimum(address(new M19AaveDataProvider(address(strategy), address(aavePool))), aaveAsset);

        // Production base-rate stack: one shared ring (E615), raw floating view over the parent.
        fixedModel = new IndexBaseRateV1(
            ICumulativeRateOracle(address(aaveReference)),
            IBaseRateMinimum(address(aaveFloor)),
            TWAR_WINDOW,
            SPACING,
            uint64(START_TIME - TWAR_WINDOW),
            uint192(RAY),
            "Aave USDC borrow compounded ring"
        );
        fixedWrapper = new UpgradableTenorRateOracle(TERM, Types.RateConvention.Cumulative, address(fixedModel), address(this));
        floatingWrapper =
            new UpgradableTenorRateOracle(TERM, Types.RateConvention.Cumulative, address(new RawIndexBaseRateV1(fixedModel)), address(this));

        riskOracle = _deployRiskOracle();
        _postRisk(START_TIME);
        upperRiskWrapper = new UpgradableSidedPremiumOracle(true, TERM, address(riskOracle), address(this));
        lowerRiskWrapper = new UpgradableSidedPremiumOracle(false, TERM, address(riskOracle), address(this));

        (fixedMarket, ) = swapCore.createMarket(
            address(aaveReference),
            address(fixedWrapper),
            address(floatingWrapper),
            address(token),
            LEVERAGE,
            TERM,
            UTIL_SLOPE,
            KINK,
            MAX_KINK_FEE,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            11, // E729: bucketInterval * MAX_ACTIVE_WINDOWS >= swapTerm forbids the old 61 x 12h
            5 days,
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

    function test_realizedGainIsNotRetroactivelySeasoned() public {
        // Bootstrap a seasoned pool and a position that will pay collateral into it. The Aave debt
        // index is left FLAT for the whole hour, so the BUY_FIXED holder receives ~nothing on the
        // floating leg and owes the accrued fixed leg plus the early-exit fee on close.
        _supplyCollateral(lp1, fixedMarket, POOL_DEPOSIT);
        uint256 sacrificialNotional = Math.mulDiv(_capacity(POOL_DEPOSIT), SACRIFICIAL_FRACTION, WAD);
        bytes32 sacrificialSwap = _buySwap(attacker, fixedMarket, sacrificialNotional);

        // Leave the accumulator untouched for a full window before the public early exit.
        vm.warp(block.timestamp + WINDOW + 1);
        vm.roll(block.number + 1);

        uint256 branchSnapshot = vm.snapshotState();

        // ── Production branch: close first, buy in the same block ────────────────
        uint256 poolBeforeGain = _poolCollateral();
        _earlyExit(sacrificialSwap, attacker);
        uint256 realizedGain = _poolCollateral() - poolBeforeGain;
        assertGt(realizedGain, 0, "sacrificial close must add pool collateral");

        // Size the target off the post-gain pool: identical in both branches (asserted below), and
        // spot capacity (E508) is post-gain in both, so the same notional is admissible in each.
        uint256 targetNotional = Math.mulDiv(_capacity(_poolCollateral()), TARGET_FRACTION, WAD);

        bytes32 productionTarget = _buySwap(attacker, fixedMarket, targetNotional);
        uint256 productionFee = _readUtilFee(productionTarget);
        uint256 productionBuyerEnd = _settleTargetAndReadBuyerBalance(productionTarget, attacker);
        uint256 productionPoolEnd = _poolCollateral();

        // ── Control branch: accrue on the pre-gain pool, then run the identical script ──
        vm.revertToState(branchSnapshot);
        M19AccrualControlCore(address(swapCore)).accrueBeforePoolGain(fixedMarket);

        uint256 controlPoolBeforeGain = _poolCollateral();
        _earlyExit(sacrificialSwap, attacker);
        assertEq(_poolCollateral() - controlPoolBeforeGain, realizedGain, "same realized gain");

        bytes32 controlTarget = _buySwap(attacker, fixedMarket, targetNotional);
        uint256 controlFee = _readUtilFee(controlTarget);
        uint256 controlBuyerEnd = _settleTargetAndReadBuyerBalance(controlTarget, attacker);
        uint256 controlPoolEnd = _poolCollateral();

        emit log_named_uint("realized pool gain before target", realizedGain);
        emit log_named_uint("sacrificial notional", sacrificialNotional);
        emit log_named_uint("target notional", targetNotional);
        emit log_named_uint("production utilization fee", productionFee);
        emit log_named_uint("pre-gain-accrual control fee", controlFee);

        // The auditor asserted the inverse triple — assertLt(productionFee, controlFee),
        // assertGt(productionBuyerEnd, controlBuyerEnd), assertLt(productionPoolEnd, controlPoolEnd) —
        // and on this tree it held, at the magnitudes recorded in the contract header. The fix makes
        // the production path perform the control's accrual itself, so the branches are now identical.
        assertEq(productionFee, controlFee, "realized gain earns no retroactive seasoning credit");
        assertEq(productionBuyerEnd, controlBuyerEnd, "no residual buyer extraction");
        assertEq(productionPoolEnd, controlPoolEnd, "no residual LP terminal revenue loss");
    }

    // ── Helpers ───────────────────────────────────────────────────────────────

    /// @dev Notional capacity `collateral` backs at the live fixed quote, term and leverage.
    function _capacity(uint256 collateral) internal view returns (uint256) {
        (int256 rate, bool ok) = fixedWrapper.getRateByTenor(TERM);
        assertTrue(ok, "fixed quote healthy");
        return SwapFormulas.calculateAvailableLiquidity(collateral, rate, TERM, LEVERAGE);
    }

    function _earlyExit(bytes32 swapId, address buyer) internal {
        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });
        vm.prank(buyer);
        swapCore.exitSwapEarly(requests, buyer);
    }

    function _readUtilFee(bytes32 swapId) internal view returns (uint256 utilFee) {
        (, , , , , , , , , , , utilFee, , ) = swapCore.swapPositions(swapId);
    }

    /// @dev Both branches mint the attacker the identical amount, so the branch DELTA in this balance
    ///      is exactly the value the ordering gap moved.
    function _settleTargetAndReadBuyerBalance(bytes32 swapId, address buyer) internal returns (uint256) {
        vm.warp(block.timestamp + TERM);
        vm.roll(block.number + 1);
        _settleSwap(swapId);
        return token.balanceOf(buyer);
    }

    function _poolCollateral() internal view returns (uint256) {
        (, uint256 collateral, ) = swapCore.getPoolMetrics(fixedMarket);
        return collateral;
    }

    function _growCc(uint256 indexRay, int256 annualCcRateWad, uint256 elapsed) internal pure returns (uint256) {
        return SwapFormulas.calculateNewRateIndex(indexRay, annualCcRateWad, elapsed);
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
}
