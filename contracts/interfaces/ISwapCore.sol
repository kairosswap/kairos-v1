// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { Types } from "./Types.sol";

/**
 * @title ISwapCore
 * @notice External integrator interface for SwapCore.
 * @dev Covers the stable public API used by onchain adapters, wrappers, and integrators.
 */
interface ISwapCore {
    // ============ View Functions ============

    function getAllMarketIds() external view returns (bytes32[] memory);
    function getLpPosition(bytes32 marketId, address account) external view returns (Types.LpPosition memory);
    function getPoolSharePrice(bytes32 marketId) external view returns (uint256);
    function getPoolBurnPrice(bytes32 marketId) external view returns (uint256);
    function getPoolMintAndBurnPrice(bytes32 marketId) external view returns (uint256 mintPrice, uint256 burnPrice);
    function anyBucketCapBinds(bytes32 marketId) external view returns (bool);
    function vestingOutstanding(bytes32 marketId) external view returns (uint256);
    function getLpShares(bytes32 marketId, address lpAddress) external view returns (uint256);
    function totalLPAvailableCollateral(bytes32 marketId) external view returns (uint256);
    function getLpValue(bytes32 marketId, address lpAddress) external view returns (uint256);
    function getPoolMetrics(
        bytes32 marketId
    ) external view returns (uint256 totalShares, uint256 totalCollateral, uint256 lockedCollateral);
    function getSwapNetAmount(bytes32 swapId) external view returns (uint256 netAmount, uint8 netRecipient);
    function getBuyerSettlementValue(bytes32 swapId) external view returns (uint256 buyerValue);
    function settlementPayouts(bytes32 swapId) external view returns (uint256);
    function escrowedCollateral(bytes32 swapId) external view returns (uint256);
    /// @notice True while SwapCore is executing under its reentrancy guard (any state-changing
    ///         entrypoint, including settlement and liquidation). Used by SwapPositionWrapper to
    ///         defer crediting until settlementPayouts/escrow are finalized.
    function isLocked() external view returns (bool);
    function marketLpWhitelist(bytes32 marketId, address lp) external view returns (bool);
    function getOracleIndexData(address oracle) external view returns (
        uint256 currentIndex, uint256 lastUpdate, Types.RateConvention convention, int256 cumulativeRateTime
    );
    function getVirtualSharePrice(bytes32 marketId, Types.PriceMode mode) external view returns (uint256);
    function getFreshIndex(bytes32 marketId) external view returns (uint256);
    function getIndexAt(bytes32 marketId, uint256 targetTime) external view returns (uint256);
    function getExpiryQueueState(bytes32 marketId) external view returns (uint256 length, uint256 pointer);
    function getExpiryQueueEntry(bytes32 marketId, uint256 index) external view returns (bytes32);

    // ============ Authorization Functions ============

    function isAuthorized(address owner, address operator) external view returns (bool);
    function setAuthorization(address authorized, bool status) external;

    // ============ Market Creation ============

    function createMarket(
        address referenceRateOracle,
        address fixedBaseSwapRateOracle,
        address floatingBaseSwapRateOracle,
        address swapToken,
        uint64 leverageMultiplier,
        uint32 swapTerm,
        uint256 utilFeeSlopeWad,
        uint256 kinkUtilization,
        uint256 maxKinkFeeWad,
        bool earlyExitAllowed,
        uint256 earlyExitFee,
        uint256 liquidationIncentive,
        uint32 numBuckets,
        uint32 bucketInterval,
        address fixedRiskPremiumOracle,
        address floatingRiskPremiumOracle,
        bool lpWhitelistEnabled,
        uint88 minCollateral,
        Types.RateConvention rateConvention,
        uint64 buyRateLimitWad,
        bool capEarlyExitGain,
        address expectedFeeToken,
        uint256 maxFeeAmount,
        uint256 deadline
    ) external payable returns (bytes32 fixedMarketId, bytes32 floatingMarketId);

    // ============ LP Functions ============

    function supplyCollateral(
        bytes32 marketId,
        uint256 collateralAmount,
        address onBehalfOf,
        uint256 minSharesOut
    ) external returns (uint256 sharesMinted, uint256 positionValue);
    function withdrawCollateral(
        bytes32 marketId,
        uint256 amount,
        address onBehalfOf,
        address receiver,
        uint256 minCollateralOut,
        uint256 maxSharesToRedeem
    ) external returns (uint256);
    function withdrawCollateralWithValuation(
        bytes32 marketId,
        uint256 amount,
        uint256 minCollateralOut,
        uint256 maxSharesToRedeem,
        bool permissionless,
        uint256 leakToleranceWad
    ) external returns (uint256 withdrawn, uint256 sharesRedeemed, uint256 positionValue);

    // ============ Swap Functions ============

    function updateMarketRateIndex(bytes32 marketId) external;
    function advanceExpiryPointer(bytes32 marketId) external;
    function buySwap(
        bytes32 marketId,
        uint256 notionalAmount,
        address onBehalfOf,
        int256 rateBound,
        uint256 maxMarkup,
        uint256 maxTotalIn
    ) external returns (bytes32);
    function getFreshSwapNetAmount(bytes32 swapId) external returns (uint256 netAmount, uint8 netRecipient);
    function makePayment(
        bytes32[] calldata swapIds
    ) external returns (Types.SettlementResult[] memory results);
    /// @notice On an earlyExitGainCapped market, pays each position at most its collateral +
    ///         liquidation bounty: a buyer-favorable net is retained by the pool, so an early exit can
    ///         only realize losses. Elsewhere a buyer who is owed receives the net less the fee.
    function exitSwapEarly(
        Types.ExitRequest[] calldata requests,
        address onBehalfOf
    ) external returns (Types.SettlementResult[] memory results);
    function transferSwapPosition(bytes32 swapId, address newOwner, address onBehalfOf) external;
    function liquidateSwap(bytes32 swapId) external;
    function claimEscrow(bytes32 swapId) external returns (uint256);

    // ============ LP Whitelist Management ============

    function setMarketLpWhitelist(bytes32 marketId, address lp, bool status) external;

    // ============ Admin Functions ============

    function transferMarketOwnership(bytes32 marketId, address newOwner) external;
    function acceptMarketOwnership(bytes32 marketId) external;
    function terminateMarket(bytes32 marketId) external;
    function setBuyRateLimit(bytes32 marketId, uint64 maxWad) external;

    // ============ Storage Access ============

    function markets(bytes32 marketId) external view returns (Types.Market memory);

    function swapPositions(
        bytes32 swapId
    )
        external
        view
        returns (
            bytes32 marketId,
            address userAddress,
            bool settled,
            bool isEarlyExit,
            uint256 collateralBalance,
            uint256 notionalAmount,
            int256 baseRate,
            int256 swapRate,
            uint256 entryTimestamp,
            uint256 entryFloatingIndex,
            uint256 poolCollateralBacking,
            uint256 utilFee,
            uint256 riskPremium,
            uint256 liquidationBounty
        );
}
