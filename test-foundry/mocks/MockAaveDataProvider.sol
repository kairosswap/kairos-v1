// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

contract MockAaveDataProvider {
    uint256 internal constant RAY = 1e27;

    mapping(address => uint128) public variableBorrowRates;
    mapping(address => uint256) public liquidityIndices;

    function setVariableBorrowRate(address asset, uint128 rate) external {
        variableBorrowRates[asset] = rate;
        // A reserve with a borrow rate is a live reserve. Aave seeds liquidityIndex
        // to RAY at reserve init, so mirror that unless a test overrides it.
        if (liquidityIndices[asset] == 0) {
            liquidityIndices[asset] = RAY;
        }
    }

    /// @dev Override the configured/unconfigured signal directly (0 == unconfigured reserve).
    function setLiquidityIndex(address asset, uint256 index) external {
        liquidityIndices[asset] = index;
    }

    function getReserveData(
        address asset
    )
        external
        view
        returns (
            uint256, // configuration (unnamed)
            uint256 accruedToTreasuryScaled,
            uint256 totalAToken,
            uint256, // totalStableDebt (unnamed)
            uint256 totalVariableDebt,
            uint256 liquidityRate,
            uint256 variableBorrowRate, // This is what we want!
            uint256, // stableBorrowRate (unnamed)
            uint256, // averageStableRate (unnamed)
            uint256 liquidityIndex,
            uint256 variableBorrowIndex,
            uint40 lastUpdateTimestamp
        )
    {
        return (
            0, // configuration
            0, // accruedToTreasuryScaled
            0, // totalAToken
            0, // totalStableDebt
            0, // totalVariableDebt
            0, // liquidityRate
            variableBorrowRates[asset], // variableBorrowRate (index 6)
            0, // stableBorrowRate
            0, // averageStableRate
            liquidityIndices[asset], // liquidityIndex (index 9) — reserve-exists signal
            0, // variableBorrowIndex
            0 // lastUpdateTimestamp
        );
    }
}
