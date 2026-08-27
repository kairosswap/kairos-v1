// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import "../../contracts/lib/SwapFormulas.sol";
import { Types } from "../../contracts/interfaces/Types.sol";

contract SwapFormulasTestWrapper {
    // Collateral calculations
    function calculateBuyerCollateral(
        uint256 notional,
        int256 baseRate,
        uint256 utilFee,
        uint256 riskPremium,
        uint256 term,
        uint256 liquidationThreshold
    ) external pure returns (uint256) {
        return
            SwapFormulas.calculateBuyerCollateral(notional, baseRate, utilFee, riskPremium, term, liquidationThreshold);
    }
    function calculateLPCollateral(
        uint256 notional,
        int256 baseRate,
        uint256 term,
        uint256 liquidationThreshold
    ) external pure returns (uint256) {
        return SwapFormulas.calculateLPCollateral(notional, baseRate, term, liquidationThreshold);
    }

    function calculateMaxLeverage(
        int256 swapRateWad,
        uint256 term,
        uint256 liquidationThresholdWad
    ) external pure returns (uint256) {
        return SwapFormulas.calculateMaxLeverage(swapRateWad, term, liquidationThresholdWad);
    }

    // Available liquidity calculation
    function calculateAvailableLiquidity(
        uint256 collateralTokenPriceInPaymentToken,
        int256 baseRate,
        uint256 term,
        uint256 liquidationThreshold
    ) external pure returns (uint256) {
        return
            SwapFormulas.calculateAvailableLiquidity(
                collateralTokenPriceInPaymentToken,
                baseRate,
                term,
                liquidationThreshold
            );
    }

    // Index calculations
    function calculateNewRateIndex(
        uint256 entryFloatingIndex,
        int256 rate,
        uint256 secondsElapsed
    ) external pure returns (uint256) {
        return SwapFormulas.calculateNewRateIndex(entryFloatingIndex, rate, secondsElapsed);
    }
    function calculateSwapPayment(
        uint256 notional,
        int256 rateWad,
        uint256 timeElapsed,
        uint256 utilFee,
        uint256 riskPremium
    ) external pure returns (int256) {
        return SwapFormulas.calculateSwapPayment(notional, rateWad, timeElapsed, utilFee, riskPremium);
    }
    function calculateCompoundAccruedFixedPayment(
        uint256 notional,
        int256 rateWad,
        uint256 elapsed,
        uint256 term
    ) external pure returns (int256) {
        return SwapFormulas.calculateCompoundAccruedFixedPayment(notional, rateWad, elapsed, term);
    }
    function accruedFixedLeg(
        uint256 notional,
        int256 baseRate,
        uint256 utilFee,
        uint256 riskPremium,
        uint256 elapsed,
        uint256 term,
        bool compound
    ) external pure returns (int256) {
        return SwapFormulas.accruedFixedLeg(notional, baseRate, utilFee, riskPremium, elapsed, term, compound);
    }
    // Net obligation
    function calculateNetObligation(
        int256 fixedPayment,
        int256 floatingPayment
    ) external pure returns (uint256 netObligation, bool buyerOwes) {
        return SwapFormulas.calculateNetObligation(fixedPayment, floatingPayment);
    }
    // Swap interest rate
    function calculateSwapInterestRate(int256 baseRate, uint256 poolFee) external pure returns (int256) {
        return SwapFormulas.calculateSwapInterestRate(baseRate, poolFee);
    }
    function calculateUtilizationFee(
        uint256 tradeSize,
        uint256 availableLiquidity,
        uint256 totalLiquidity,
        uint256 utilFeeSlopeWad,
        uint256 kinkUtilization,
        uint256 maxKinkFeeWad
    ) external pure returns (uint256) {
        return
            SwapFormulas.calculateUtilizationFee(
                tradeSize,
                availableLiquidity,
                totalLiquidity,
                utilFeeSlopeWad,
                kinkUtilization,
                maxKinkFeeWad
            );
    }
    function deriveRateFromIndex(
        uint256 entryFloatingIndex,
        uint256 closingFloatingIndex,
        uint256 timeElapsed,
        Types.RateConvention convention
    ) external pure returns (int256) {
        return SwapFormulas.deriveRateFromIndex(entryFloatingIndex, closingFloatingIndex, timeElapsed, convention);
    }
}
