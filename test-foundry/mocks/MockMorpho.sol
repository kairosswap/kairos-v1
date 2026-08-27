// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

// Import the structs from ReferenceRateMorpho
struct MarketParams {
    address loanToken;
    address collateralToken;
    address oracle;
    address irm;
    uint256 lltv;
}

struct Market {
    uint128 totalSupplyAssets;
    uint128 totalSupplyShares;
    uint128 totalBorrowAssets;
    uint128 totalBorrowShares;
    uint128 lastUpdate;
    uint128 fee;
}

contract MockMorpho {
    mapping(bytes32 => Market) public markets;
    mapping(bytes32 => MarketParams) public marketParams;

    function setMarket(bytes32 marketId, Market memory market) external {
        markets[marketId] = market;
    }

    function setMarketParams(bytes32 marketId, MarketParams memory params) external {
        marketParams[marketId] = params;
    }

    function market(bytes32 id) external view returns (Market memory) {
        return markets[id];
    }

    function idToMarketParams(bytes32 id) external view returns (MarketParams memory) {
        return marketParams[id];
    }

    function expectedMarketBalances(MarketParams memory) external pure returns (uint256, uint256, uint256, uint256) {
        // Return mock values
        return (1000000, 1000000, 500000, 500000);
    }
}

contract MockIrm {
    uint256 private _borrowRate;

    function setBorrowRate(uint256 rate) external {
        _borrowRate = rate;
    }

    function borrowRateView(MarketParams memory, Market memory) external view returns (uint256) {
        return _borrowRate;
    }
}
