// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import { Test } from "forge-std/Test.sol";
import { Types } from "../../contracts/interfaces/Types.sol";
import { Errors } from "../../contracts/lib/Errors.sol";
import { SwapFormulas } from "../../contracts/lib/SwapFormulas.sol";
import { Admin } from "../../contracts/Admin.sol";
import { SwapCore } from "../../contracts/SwapCore.sol";
import { TestERC20 } from "../base/BaseTest.sol";
import { CoreDeployer } from "../base/CoreDeployer.sol";
import { CumulativeIndexBorrowAave, IAavePool } from "../../contracts/oracles/cumulativeIndex/CumulativeIndexBorrowAave.sol";
import { IndexBaseRateV1, RawIndexBaseRateV1 } from "../../contracts/oracles/BaseRateAverageIndex/IndexBaseRateV1.sol";
import { AaveBaseBorrowRateMinimum } from "../../contracts/oracles/BaseRateAverageIndex/AaveBaseBorrowRateMinimum.sol";
import { RiskRateOracle } from "../../contracts/oracles/RiskRateOracle.sol";
import { UpgradableTenorRateOracle } from "../../contracts/oracles/wrappers/UpgradableTenorRateOracle.sol";
import { UpgradableSidedPremiumOracle } from "../../contracts/oracles/wrappers/UpgradableSidedPremiumOracle.sol";
import { ICumulativeRateOracle } from "../../contracts/interfaces/External.sol";
import { IBaseRateMinimum } from "../../contracts/oracles/BaseRateAverageIndex/IBaseRateMinimum.sol";

contract CAND001TempLiqAavePool {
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

contract CAND001TempLiqAaveStrategy {
    uint256 public immutable baseVariableBorrowRateRay;
    constructor(uint256 rateRay) { baseVariableBorrowRateRay = rateRay; }
    function getBaseVariableBorrowRate(address) external view returns (uint256) { return baseVariableBorrowRateRay; }
}

contract CAND001TempLiqAaveDataProvider {
    address public immutable strategy;
    address public immutable variableDebtToken;
    constructor(address strategy_, address variableDebtToken_) { strategy = strategy_; variableDebtToken = variableDebtToken_; }
    function getInterestRateStrategyAddress(address) external view returns (address) { return strategy; }
    function getReserveTokensAddresses(address) external view returns (address, address, address) {
        return (address(0), address(0), variableDebtToken);
    }
}

/// @notice Inverted CAND-001 / M-10 (temporary liquidity underprices paired swaps). The auditor showed
///         the composed attack — season temporary LP capital, open equal-notional BUY_FIXED+BUY_FLOATING
///         against TWO INDEPENDENT oracle rings, then withdraw the temporary LP — only turns a profit
///         BECAUSE the independent rings invert the paired base quotes (the H-02 High). The finding is
///         explicit: "With synchronized histories, the pair remains loss-making and temporary liquidity
///         is not a standalone arbitrage."
///
///         The shared-ring fix forces one synchronized history, so the composed market can no longer be
///         created: `createMarket` rejects the independent-ring pair with E615 (this test). The control
///         path — a correctly shared-ring pair — creates fine, and the paired position it would host is
///         loss-making (proven in CAND_001_HighSeverityEnvelope_Resolved), leaving temporary liquidity
///         nothing to extract.
contract CAND001TemporaryLiquidityResolvedTest is Test, CoreDeployer {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant START_TIME = 1_900_000_000;
    uint256 internal constant TWAR_WINDOW = 12 hours;
    uint32 internal constant TERM = uint32(30 days);
    uint64 internal constant LEVERAGE = 3.5e18;
    uint256 internal constant UTIL_SLOPE = 0.01e18;
    uint256 internal constant KINK = 0.85e18;
    uint256 internal constant MAX_KINK_FEE = 0.2e18;
    uint256 internal constant RISK_PREMIUM = 0.0066e18;
    uint256 internal constant PROTOCOL_FEE_RATE = 0.002e18;
    uint256 internal constant LIQUIDATION_INCENTIVE = 0.02e18;
    int256 internal constant LOW_RATE = 0.05e18;
    uint256 internal constant SIGNER_PK = 0xC001;
    address internal constant AAVE_ASSET = address(0xA11CE);

    TestERC20 internal token;
    Admin internal admin;
    SwapCore internal core;
    CAND001TempLiqAavePool internal aavePool;
    CumulativeIndexBorrowAave internal referenceOracle;
    AaveBaseBorrowRateMinimum internal floor;
    IndexBaseRateV1 internal fixedModel;
    RiskRateOracle internal riskOracle;
    UpgradableTenorRateOracle internal fixedWrapper;
    UpgradableSidedPremiumOracle internal upperRisk;
    UpgradableSidedPremiumOracle internal lowerRisk;

    function setUp() public {
        vm.warp(START_TIME);
        token = new TestERC20("USD Coin", "USDC", 6);
        admin = new Admin(makeAddr("cand001-templiq-fee"), PROTOCOL_FEE_RATE, address(0), 0);
        core = deployCore(address(admin));

        aavePool = new CAND001TempLiqAavePool(RAY);
        referenceOracle = new CumulativeIndexBorrowAave(address(aavePool), AAVE_ASSET, "Aave V3 USDC variable borrow index");
        CAND001TempLiqAaveStrategy strategy = new CAND001TempLiqAaveStrategy(0.02e27);
        floor = new AaveBaseBorrowRateMinimum(address(new CAND001TempLiqAaveDataProvider(address(strategy), address(aavePool))), AAVE_ASSET);

        fixedModel = _newRing("Aave borrow fixed scoped history");

        // The auditor pokes only the raw boundary at 12h/5% before creating the market. We advance the
        // source identically so the topology is faithful; the single shared ring is poked in the fix.
        uint256 boundaryIndex = _growCc(RAY, LOW_RATE, TWAR_WINDOW);
        vm.warp(START_TIME + TWAR_WINDOW);
        aavePool.setVariableDebtIndex(boundaryIndex);
        fixedModel.poke();

        riskOracle = _deployRiskOracle();
        _postRisk(block.timestamp);
        fixedWrapper = new UpgradableTenorRateOracle(TERM, Types.RateConvention.Cumulative, address(fixedModel), address(this));
        upperRisk = new UpgradableSidedPremiumOracle(true, TERM, address(riskOracle), address(this));
        lowerRisk = new UpgradableSidedPremiumOracle(false, TERM, address(riskOracle), address(this));
    }

    /// @dev The composed temporary-liquidity attack needs the independent-ring market. It can no longer
    ///      be created — createMarket reverts E615 — so the composition is impossible.
    function test_auditorCompositionMarket_nowRevertsE615() public {
        IndexBaseRateV1 independentRing = _newRing("Aave borrow raw independent scoped history");
        RawIndexBaseRateV1 floatingModel = new RawIndexBaseRateV1(independentRing);
        UpgradableTenorRateOracle floatingWrapper =
            new UpgradableTenorRateOracle(TERM, Types.RateConvention.Cumulative, address(floatingModel), address(this));

        assertTrue(fixedWrapper.baseRateRing() != floatingWrapper.baseRateRing(), "independent rings (auditor topology)");
        vm.expectRevert(Errors.E615.selector);
        _createMarket(address(floatingWrapper));
    }

    /// @dev Control: the correctly shared-ring pair creates fine (so the fix doesn't break the intended
    ///      market shape). Its paired position is loss-making — see CAND_001_HighSeverityEnvelope_Resolved.
    function test_sharedRingCompositionMarket_createsFine() public {
        RawIndexBaseRateV1 floatingModel = new RawIndexBaseRateV1(fixedModel);
        UpgradableTenorRateOracle floatingWrapper =
            new UpgradableTenorRateOracle(TERM, Types.RateConvention.Cumulative, address(floatingModel), address(this));
        assertEq(fixedWrapper.baseRateRing(), floatingWrapper.baseRateRing(), "one shared ring");
        (bytes32 f, bytes32 fl) = _createMarket(address(floatingWrapper));
        assertTrue(f != bytes32(0) && fl != bytes32(0), "shared-ring composed market creates");
    }

    // ── Helpers ───────────────────────────────────────────────────────────────

    function _newRing(string memory desc) internal returns (IndexBaseRateV1) {
        return new IndexBaseRateV1(
            ICumulativeRateOracle(address(referenceOracle)),
            IBaseRateMinimum(address(floor)),
            TWAR_WINDOW,
            TWAR_WINDOW,
            uint64(START_TIME - TWAR_WINDOW),
            uint192(RAY),
            desc
        );
    }

    function _createMarket(address floatingWrapper) internal returns (bytes32, bytes32) {
        return core.createMarket(
            address(referenceOracle),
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
            LIQUIDATION_INCENTIVE,
            // E729: interval >= TERM/MAX_ACTIVE_WINDOWS = 30d/6 = 5 days; 61 buckets >= 30/5 + 1 = 7 (E705), <= 181 (E703).
            61,
            5 days,
            address(upperRisk),
            address(lowerRisk),
            false,
            5e6,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    function _growCc(uint256 indexRay, int256 annualCcRateWad, uint256 elapsed) internal pure returns (uint256) {
        return SwapFormulas.calculateNewRateIndex(indexRay, annualCcRateWad, elapsed);
    }

    function _deployRiskOracle() internal returns (RiskRateOracle) {
        address[] memory signers = new address[](1);
        signers[0] = vm.addr(SIGNER_PK);
        return new RiskRateOracle(
            "Aave V3 USDC borrow risk premium", 1 days, 0.2e18, 1e18, 0.0066e18, 10e18, 0, 10 minutes,
            _riskTenors(), signers, 1, true
        );
    }

    function _postRisk(uint256 observedAt) internal {
        uint256[] memory tenors = _riskTenors();
        int256[] memory upRates = new int256[](tenors.length);
        int256[] memory loRates = new int256[](tenors.length);
        for (uint256 i = 0; i < tenors.length; i++) { upRates[i] = int256(RISK_PREMIUM); loRates[i] = int256(RISK_PREMIUM); }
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
