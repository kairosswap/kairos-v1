// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { Types } from "../interfaces/Types.sol";
import { IRateOracle } from "../interfaces/External.sol";
import { Errors } from "./Errors.sol";
import { SwapFormulas } from "./SwapFormulas.sol";
import { Utils } from "./Utils.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

interface ISwapCore {
    function getAllMarketIds() external view returns (bytes32[] memory);
    function getLpShares(bytes32 marketId, address lpAddress) external view returns (uint256);
    function getPoolSharePrice(bytes32 marketId) external view returns (uint256);
    function getPoolBurnPrice(bytes32 marketId) external view returns (uint256);
    function getLpPosition(bytes32 marketId, address account) external view returns (Types.LpPosition memory);
    function getLpValue(bytes32 marketId, address lpAddress) external view returns (uint256);
    function totalLPAvailableCollateral(bytes32 marketId) external view returns (uint256);
    function getOracleIndexData(address oracle) external view returns (
        uint256 currentIndex, uint256 lastUpdate, Types.RateConvention convention, int256 cumulativeRateTime
    );
    function getIndexAt(bytes32 marketId, uint256 targetTime) external view returns (uint256);
    function markets(
        bytes32 marketId
    )
        external
        view
        returns (
            address, // 0: baseSwapRateOracle
            address, // 1: referenceRateOracle
            address, // 2: swapToken
            uint64, // 3: leverageMultiplier
            uint32, // 4: swapTerm
            uint8, // 5: rateType
            uint32, // 6: numBuckets
            bool, // 7: exists
            bytes32, // 8: correspondingMarketId
            Types.Pool memory, // 9: pool
            uint256, // 10: utilFeeSlopeWad
            uint256, // 11: kinkUtilization
            uint256, // 12: maxKinkFeeWad
            bool, // 13: earlyExitAllowed
            uint256, // 14: earlyExitFee
            uint256, // 15: liquidationIncentive
            bool, // 16: terminated
            address, // 17: marketOwner
            uint32, // 18: bucketInterval
            address, // 19: riskPremiumOracle
            bool, // 20: lpWhitelistEnabled
            uint88 // 21: minCollateral
        );

    // Auto-generated getter for public mapping(bytes32 => Types.SwapPosition) swapPositions
    function swapPositions(
        bytes32 swapId
    )
        external
        view
        returns (
            bytes32, // 0: marketId
            address, // 1: userAddress
            bool, // 2: settled
            bool, // 3: isEarlyExit
            uint256, // 4: collateralBalance
            uint256, // 5: notionalAmount
            int256, // 6: baseRate - signed to support negative rates
            int256, // 7: swapRate - signed to support negative rates
            uint256, // 8: entryTimestamp
            uint256, // 9: entryFloatingIndex
            uint256, // 10: poolCollateralBacking
            uint256, // 11: utilFee
            uint256, // 12: riskPremium
            uint256 // 13: liquidationBounty
        );

    function getVirtualSharePrice(bytes32 marketId, Types.PriceMode mode) external view returns (uint256);

    // Auto-generated getter for public mapping(bytes32 => Types.UtilAccumulator) utilAcc
    function utilAcc(bytes32 marketId) external view returns (uint256 avgTotalCollateral, uint64 lastUpdate);

    // Public constant: EMA horizon for utilization-fee seasoning
    function UTIL_AVG_WINDOW() external view returns (uint256);

    // Auto-generated getter for public mapping(bytes32 => Types.BuyRateLimit) buyRateLimit
    function buyRateLimit(
        bytes32 marketId
    ) external view returns (uint64 maxWad, uint64 pendingMaxWad, uint64 pendingEta, uint64 lastUpdate, uint256 used);

    function getPoolMintAndBurnPrice(bytes32 marketId) external view returns (uint256 mintPrice, uint256 burnPrice);

    function vestingOutstanding(bytes32 marketId) external view returns (uint256);

    function getPoolMetrics(
        bytes32 marketId
    ) external view returns (uint256 totalShares, uint256 totalCollateral, uint256 lockedCollateral);

    function anyBucketCapBinds(bytes32 marketId) external view returns (bool);

    function getFreshIndex(bytes32 marketId) external view returns (uint256);

    function getExpiryQueueState(bytes32 marketId) external view returns (uint256 length, uint256 pointer);

    function getExpiryQueueEntry(bytes32 marketId, uint256 index) external view returns (bytes32);
}

contract Views {
    ISwapCore public immutable core;

    constructor(address swapCore) {
        core = ISwapCore(swapCore);
    }

    function _fetchSwap(bytes32 id) private view returns (Types.SwapPosition memory pos) {
        (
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
        ) = core.swapPositions(id);

        pos.marketId = marketId;
        pos.userAddress = userAddress;
        pos.settled = settled;
        pos.isEarlyExit = isEarlyExit;
        pos.collateralBalance = collateralBalance;
        pos.notionalAmount = notionalAmount;
        pos.baseRate = baseRate;
        pos.swapRate = swapRate;
        pos.entryTimestamp = entryTimestamp;
        pos.entryFloatingIndex = entryFloatingIndex;
        pos.poolCollateralBacking = poolCollateralBacking;
        pos.utilFee = utilFee;
        pos.riskPremium = riskPremium;
        pos.liquidationBounty = liquidationBounty;
    }

    /**
     * @notice View a single swap position by ID
     * @param swapId The swap ID to look up
     * @return swap The swap position data
     */
    function viewSwap(bytes32 swapId) external view returns (Types.SwapPosition memory swap) {
        return _fetchSwap(swapId);
    }

    function viewLPPoolSharesByAddress(
        address user,
        bytes32[] calldata _marketIds
    ) external view returns (bytes32[] memory marketIds, uint256[] memory shares, uint256[] memory sharePrices) {
        // First pass: count markets where user has LP shares
        uint256 total;
        for (uint256 i = 0; i < _marketIds.length; i++) {
            Types.Market memory market = _fetchMarket(_marketIds[i]);
            if (market.exists) {
                uint256 userShares = core.getLpShares(_marketIds[i], user);
                if (userShares > 0) {
                    total++;
                }
            }
        }

        marketIds = new bytes32[](total);
        shares = new uint256[](total);
        sharePrices = new uint256[](total);

        // Second pass: populate with actual data
        uint256 k;
        for (uint256 i = 0; i < _marketIds.length; i++) {
            Types.Market memory market = _fetchMarket(_marketIds[i]);
            if (market.exists) {
                uint256 userShares = core.getLpShares(_marketIds[i], user);
                if (userShares > 0) {
                    marketIds[k] = _marketIds[i];
                    shares[k] = userShares;
                    sharePrices[k] = core.getPoolSharePrice(_marketIds[i]);
                    k++;
                }
            }
        }
    }

    function viewLPPositions(
        address lpAddress,
        bytes32[] calldata _marketIds
    )
        external
        view
        returns (
            bytes32[] memory marketIds,
            Types.LpPosition[] memory positions,
            uint256[] memory values,
            uint256[] memory sharePrices,
            Types.Market[] memory markets,
            string[] memory descriptions
        )
    {
        // First pass: count markets where LP has shares
        uint256 total;
        for (uint256 i = 0; i < _marketIds.length; i++) {
            Types.Market memory market = _fetchMarket(_marketIds[i]);
            if (market.exists) {
                uint256 lpShares = core.getLpShares(_marketIds[i], lpAddress);
                if (lpShares > 0) {
                    total++;
                }
            }
        }

        marketIds = new bytes32[](total);
        positions = new Types.LpPosition[](total);
        values = new uint256[](total);
        sharePrices = new uint256[](total);
        markets = new Types.Market[](total);
        descriptions = new string[](total);

        // Second pass: populate with actual data
        uint256 k;
        for (uint256 i = 0; i < _marketIds.length; i++) {
            Types.Market memory market = _fetchMarket(_marketIds[i]);
            if (market.exists) {
                uint256 lpShares = core.getLpShares(_marketIds[i], lpAddress);
                if (lpShares > 0) {
                    marketIds[k] = _marketIds[i];
                    positions[k] = core.getLpPosition(_marketIds[i], lpAddress);
                    values[k] = core.getLpValue(_marketIds[i], lpAddress);
                    sharePrices[k] = core.getPoolSharePrice(_marketIds[i]);
                    markets[k] = market;
                    try IRateOracle(market.referenceRateOracle).description() returns (string memory desc) {
                        descriptions[k] = desc;
                    } catch {
                        descriptions[k] = "";
                    }
                    k++;
                }
            }
        }
    }

    /**
     * @notice Get swap term for a specific market (gas optimized)
     * @param marketId The market ID to get swap term for
     * @return swapTerm The swap term in seconds
     */
    function getSwapTerm(bytes32 marketId) external view returns (uint32 swapTerm) {
        (, , , , uint32 term, , , , , , , , , , , , , , , , , ) = core.markets(marketId);

        return term;
    }

    function _fetchMarket(bytes32 marketId) private view returns (Types.Market memory market) {
        (
            market.baseSwapRateOracle,
            market.referenceRateOracle,
            market.swapToken,
            market.leverageMultiplier,
            market.swapTerm
        ) = _getMarketBasicData(marketId);

        uint8 rateType;
        (
            rateType,
            market.numBuckets,
            market.exists,
            market.correspondingMarketId,
            market.pool
        ) = _getMarketCoreData(marketId);
        market.rateType = Types.RateType(rateType);

        (
            market.utilFeeSlopeWad,
            market.kinkUtilization,
            market.maxKinkFeeWad,
            market.earlyExitAllowed,
            market.earlyExitFee,
            market.liquidationIncentive,
            market.terminated,
            market.marketOwner,
            market.bucketInterval,
            market.riskPremiumOracle,
            market.lpWhitelistEnabled,
            market.minCollateral
        ) = _getMarketConfigData(marketId);
    }

    function _getMarketBasicData(
        bytes32 marketId
    )
        private
        view
        returns (
            address baseSwapRateOracle,
            address referenceRateOracle,
            address swapToken,
            uint64 leverageMultiplier,
            uint32 swapTerm
        )
    {
        (
            baseSwapRateOracle, // 0
            referenceRateOracle, // 1
            swapToken, // 2
            leverageMultiplier, // 3
            swapTerm, // 4
            , // 5: rateType
            , // 6: numBuckets
            , // 7: exists
            , // 8: correspondingMarketId
            , // 9: pool
            , // 10: utilFeeSlopeWad
            , // 11: kinkUtilization
            , // 12: maxKinkFeeWad
            , // 13: earlyExitAllowed
            , // 14: earlyExitFee
            , // 15: liquidationIncentive
            , // 16: terminated
            , // 17: marketOwner
            , // 18: bucketInterval
            , // 19: riskPremiumOracle
            , // 20: lpWhitelistEnabled
              // 21: minCollateral
        ) = core.markets(marketId);
    }

    function _getMarketCoreData(
        bytes32 marketId
    )
        private
        view
        returns (
            uint8 rateType,
            uint32 numBuckets,
            bool exists,
            bytes32 correspondingMarketId,
            Types.Pool memory pool
        )
    {
        (
            , // 0: baseSwapRateOracle
            , // 1: referenceRateOracle
            , // 2: swapToken
            , // 3: leverageMultiplier
            , // 4: swapTerm
            rateType, // 5
            numBuckets, // 6
            exists, // 7
            correspondingMarketId, // 8
            pool, // 9
            , // 10: utilFeeSlopeWad
            , // 11: kinkUtilization
            , // 12: maxKinkFeeWad
            , // 13: earlyExitAllowed
            , // 14: earlyExitFee
            , // 15: liquidationIncentive
            , // 16: terminated
            , // 17: marketOwner
            , // 18: bucketInterval
            , // 19: riskPremiumOracle
            , // 20: lpWhitelistEnabled
              // 21: minCollateral
        ) = core.markets(marketId);
    }

    function _getMarketConfigData(
        bytes32 marketId
    )
        private
        view
        returns (
            uint256 utilFeeSlopeWad,
            uint256 kinkUtilization,
            uint256 maxKinkFeeWad,
            bool earlyExitAllowed,
            uint256 earlyExitFee,
            uint256 liquidationIncentive,
            bool terminated,
            address marketOwner,
            uint32 bucketInterval,
            address riskPremiumOracle,
            bool lpWhitelistEnabled,
            uint88 minCollateral
        )
    {
        (
            ,
            ,
            ,
            ,
            ,
            ,
            ,
            ,
            ,
            ,
            utilFeeSlopeWad,
            kinkUtilization,
            maxKinkFeeWad,
            earlyExitAllowed,
            earlyExitFee,
            liquidationIncentive,
            terminated,
            marketOwner,
            bucketInterval,
            riskPremiumOracle,
            lpWhitelistEnabled,
            minCollateral
        ) = core.markets(marketId);
    }

    /**
     * @notice View all markets with pagination and optional active filter
     * @param offset Starting index into the market id list
     * @param limit Maximum number of markets to return
     * @param onlyActive If true, only return markets where terminated = false
     * @return markets Page of market data
     * @return marketIds Page of market IDs corresponding 1:1 with markets
     * @return total Total number of markets matching the filter (useful for pagination)
     */
    function viewAllMarkets(
        uint256 offset,
        uint256 limit,
        bool onlyActive
    ) external view returns (Types.Market[] memory markets, bytes32[] memory marketIds, uint256 total) {
        bytes32[] memory allMarketIds = core.getAllMarketIds();

        // If filtering by active, first collect all active market IDs
        bytes32[] memory filteredIds;
        if (onlyActive) {
            // First pass: count active markets
            uint256 activeCount = 0;
            for (uint256 i = 0; i < allMarketIds.length; i++) {
                Types.Market memory m = _fetchMarket(allMarketIds[i]);
                if (!m.terminated) {
                    activeCount++;
                }
            }

            // Second pass: collect active market IDs
            filteredIds = new bytes32[](activeCount);
            uint256 idx = 0;
            for (uint256 i = 0; i < allMarketIds.length; i++) {
                Types.Market memory m = _fetchMarket(allMarketIds[i]);
                if (!m.terminated) {
                    filteredIds[idx++] = allMarketIds[i];
                }
            }
        } else {
            filteredIds = allMarketIds;
        }

        total = filteredIds.length;
        if (offset >= total) {
            return (new Types.Market[](0), new bytes32[](0), total);
        }

        uint256 end = offset + limit;
        if (end > total) end = total;
        uint256 count = end - offset;

        markets = new Types.Market[](count);
        marketIds = new bytes32[](count);
        for (uint256 i = 0; i < count; i++) {
            bytes32 id = filteredIds[offset + i];
            markets[i] = _fetchMarket(id);
            marketIds[i] = id;
        }
    }

    /// @notice Fetch market data for a specific set of market IDs
    function viewMarkets(bytes32[] calldata marketIds) external view returns (Types.Market[] memory markets) {
        markets = new Types.Market[](marketIds.length);
        for (uint256 i = 0; i < marketIds.length; i++) {
            markets[i] = _fetchMarket(marketIds[i]);
        }
    }

    function isUSDCMarket(bytes32 marketId) internal view returns (bool) {
        Types.Market memory market = _fetchMarket(marketId);
        // Base mainnet USDC; a market counts as USDC when its swapToken matches.
        address usdc = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;

        return market.swapToken == usdc;
    }

    function viewTotalLPCollateral(bytes32[] calldata _marketIds) external view returns (uint256 totalCollateral) {
        totalCollateral = 0;
        for (uint256 i = 0; i < _marketIds.length; i++) {
            if (isUSDCMarket(_marketIds[i])) {
                Types.Market memory market = _fetchMarket(_marketIds[i]);
                totalCollateral += market.pool.totalCollateral;
            }
        }

        return totalCollateral;
    }

    /**
     * @notice Get the base rate for a market from its base swap rate oracle
     * @param marketId The market ID to get the base rate for
     * @return The base rate in WAD format
     */
    function getBaseRate(bytes32 marketId) external view returns (int256) {
        Types.Market memory market = _fetchMarket(marketId);
        require(market.exists, "Market does not exist");

        // Get base rate from the market's base swap rate oracle (validated + WAD normalized)
        return Utils.getBaseRateOracle(market.baseSwapRateOracle, market.swapTerm);
    }

    /**
     * @notice Calculate the swap rate for a given market and notional amount
     * @dev Replicates the rate calculation logic from SwapCore.buySwap for UI preview
     * @dev For BUY_FLOATING markets, the returned swapRate is a PREVIEW of the rate
     *      the buyer would effectively receive AT THIS INSTANT; SwapCore never stores
     *      this value. swap.swapRate is always 0 for BUY_FLOATING — the actual floating
     *      rate is derived at settlement from cumulative index growth. For display only.
     * @param marketId The market to buy the swap in
     * @param notionalAmount The notional amount of the swap
     * @return The calculated swap rate in WAD
     */
    function calculateSwapRate(
        bytes32 marketId,
        uint256 notionalAmount
    ) external view returns (int256) {
        Types.Market memory market = _fetchMarket(marketId);
        require(market.exists, "Market does not exist");

        // Get base rate from market's own oracle (validated + WAD normalized)
        int256 baseRate = Utils.getBaseRateOracle(market.baseSwapRateOracle, market.swapTerm);

        // Utilization fee priced against seasoned (EMA) liquidity, matching SwapCore.buySwap exactly.
        uint256 utilizationFee = _seasonedUtilizationFee(marketId, market, notionalAmount, baseRate);

        // Get risk premium from oracle (validated + WAD normalized, returns 0 if oracle not set)
        uint256 riskPremium = Utils.getRiskPremiumOracleRate(market.riskPremiumOracle);

        // Calculate final swap rate
        // BUY_FLOATING + Cumulative: swapRate is 0, matching buySwap() — the floating leg
        // settles via cumulative index ratios at maturity, not a spot rate at entry.
        int256 swapRate;
        if (market.rateType == Types.RateType.BUY_FIXED) {
            swapRate = SwapFormulas.calculateSwapInterestRate(baseRate, utilizationFee);
            swapRate += SwapFormulas.safeCast(riskPremium);
        } else {
            (, , Types.RateConvention convention, ) = core.getOracleIndexData(market.referenceRateOracle);
            if (convention != Types.RateConvention.Cumulative) {
                int256 referenceRate = Utils.getOracleRate(market.referenceRateOracle);
                swapRate = SwapFormulas.calculateSwapInterestRate(referenceRate, utilizationFee);
                swapRate += SwapFormulas.safeCast(riskPremium);
            }
        }

        return swapRate;
    }

    /**
     * @notice LP collateral buys can still lock right now under the market's buy-rate limit, as
     *         VirtualShareLib.consumeBuyRateLimit would compute it. Compare against the LP collateral a
     *         buy locks (SwapFormulas.calculateLPCollateral), not its notional.
     * @return maxWad The live limit (a queued loosening past its eta counts as live); 0 = disabled
     * @return remaining Unused budget in token units; type(uint256).max while disabled
     */
    function previewBuyRateLimit(bytes32 marketId) external view returns (uint64 maxWad, uint256 remaining) {
        Types.Market memory market = _fetchMarket(marketId);
        require(market.exists, "Market does not exist");
        Types.BuyRateLimit memory l;
        (l.maxWad, l.pendingMaxWad, l.pendingEta, l.lastUpdate, l.used) = core.buyRateLimit(marketId);
        maxWad = SwapFormulas.liveBuyRateMax(l, block.timestamp);
        if (maxWad == 0) return (0, type(uint256).max);
        (uint256 avg, uint64 last) = core.utilAcc(marketId);
        uint256 spotTotal = market.pool.totalCollateral;
        uint256 projected =
            SwapFormulas.projectUtilAvg(avg, last, spotTotal, core.UTIL_AVG_WINDOW(), block.timestamp);
        (uint256 budget, uint256 used) = SwapFormulas.buyRateBudget(
            l.used, l.lastUpdate, projected < spotTotal ? projected : spotTotal, maxWad, block.timestamp
        );
        remaining = budget > used ? budget - used : 0;
    }

    /**
     * @notice Read-only preview of the utilization fee SwapCore.buySwap would charge for
     *         `notionalAmount`, priced against seasoned (EMA) liquidity exactly as the live path.
     * @dev Off-chain callers must use this rather than reimplementing the curve: the fee is priced
     *      against a seasoned totalCollateral EMA whose accumulator is not otherwise reproducible
     *      off-chain (it depends on the stored anchor and block.timestamp). Returns the fee rate in WAD.
     * @param marketId The market to price against
     * @param notionalAmount Trade notional in token decimals
     * @return utilizationFee Fee rate in WAD
     */
    function previewUtilizationFee(
        bytes32 marketId,
        uint256 notionalAmount
    ) external view returns (uint256 utilizationFee) {
        Types.Market memory market = _fetchMarket(marketId);
        require(market.exists, "Market does not exist");
        int256 baseRate = Utils.getBaseRateOracle(market.baseSwapRateOracle, market.swapTerm);
        return _seasonedUtilizationFee(marketId, market, notionalAmount, baseRate);
    }

    /**
     * @dev Seasons the stored totalCollateral EMA to now (read-only, no write) and runs the same
     *      pure SwapFormulas core the buy path runs, so the quote can't drift from the charged fee.
     *      `core.utilAcc`/`UTIL_AVG_WINDOW` are read live to avoid a hardcoded window copy.
     */
    function _seasonedUtilizationFee(
        bytes32 marketId,
        Types.Market memory market,
        uint256 notionalAmount,
        int256 baseRate
    ) private view returns (uint256) {
        (uint256 avg, uint64 last) = core.utilAcc(marketId);
        uint256 spotTotal = market.pool.totalCollateral;
        uint256 projected = SwapFormulas.projectUtilAvg(
            avg,
            last,
            spotTotal,
            core.UTIL_AVG_WINDOW(),
            block.timestamp
        );
        uint256 seasonedTotalColl = projected < spotTotal ? projected : spotTotal;

        return SwapFormulas.seasonedUtilizationFee(
            seasonedTotalColl,
            market.pool.lockedCollateral,
            notionalAmount,
            baseRate,
            market.swapTerm,
            market.leverageMultiplier,
            market.utilFeeSlopeWad,
            market.kinkUtilization,
            market.maxKinkFeeWad
        );
    }

    // ============ Liquidity ============

    /// @notice Returns the maximum notional a new swap can use, based on available LP collateral
    function getCalculatedAvailableLiquidity(bytes32 marketId) external view returns (uint256) {
        Types.Market memory market = _fetchMarket(marketId);
        int256 baseRate = Utils.getBaseRateOracle(market.baseSwapRateOracle, market.swapTerm);
        uint256 totalLpC = core.totalLPAvailableCollateral(marketId);
        return SwapFormulas.calculateAvailableLiquidity(
            totalLpC,
            baseRate,
            market.swapTerm,
            market.leverageMultiplier
        );
    }

    // ============ Base-Rate Oracle Tenor Requirements ============

    /// @dev Single `markets(...)` read of just the fields needed to decide whether a market still
    ///      constrains its base-rate oracle, and at what tenor. A market constrains the oracle
    ///      while it can take new buys (`!terminated` — `buySwap` reads the base rate at the full
    ///      `swapTerm`) OR still has live exposure to mark to market (`pool.lockedCollateral > 0`,
    ///      whose remaining tenors flow through the per-bucket MtM batch). Fully wound-down
    ///      terminated markets no longer constrain it. Cheaper than `_fetchMarket` (one external
    ///      call, not three) since the scans below run over every market.
    function _baseRateConstraint(bytes32 id)
        private
        view
        returns (bool constrains, address baseOracle, uint256 swapTerm)
    {
        bool exists;
        Types.Pool memory pool;
        bool terminated;
        uint32 term;
        (
            baseOracle, // 0: baseSwapRateOracle
            , // 1: referenceRateOracle
            , // 2: swapToken
            , // 3: leverageMultiplier
            term, // 4: swapTerm
            , // 5: rateType
            , // 6: numBuckets
            exists, // 7: exists
            , // 8: correspondingMarketId
            pool, // 9: pool
            , // 10: utilFeeSlopeWad
            , // 11: kinkUtilization
            , // 12: maxKinkFeeWad
            , // 13: earlyExitAllowed
            , // 14: earlyExitFee
            , // 15: liquidationIncentive
            terminated, // 16: terminated
            , // 17: marketOwner
            , // 18: bucketInterval
            , // 19: riskPremiumOracle
            , // 20: lpWhitelistEnabled
              // 21: minCollateral
        ) = core.markets(id);
        swapTerm = term;
        constrains = exists && !(terminated && pool.lockedCollateral == 0);
    }

    /// @notice Longest base-rate tenor that markets still backed by `oracle` require it to serve.
    /// @dev Governance aid for the timelocked `BaseTimelockedOracle.setTenorBuckets` /
    ///      `activateTenorBucketsChange` flow: before shortening a base-rate oracle's curve,
    ///      confirm the proposed longest bucket is >= this value. Shortening below it makes the
    ///      oracle's `getRates` fail closed for the affected tenors and reverts every base-rate
    ///      read for those markets (E611) — freezing LP share price / supply / withdraw and
    ///      adapter NAV. See {_baseRateConstraint} for what counts as "still constraining".
    ///
    ///      `oracle` is matched against the address stored on the market (`baseSwapRateOracle`);
    ///      for wrapped deployments pass the wrapper address that markets point at (its downstream
    ///      is reachable via `wrapper.downstream()`). Returns 0 if nothing constrains `oracle`.
    ///
    ///      Risk-premium oracles are intentionally NOT covered: they are read only at entry, at
    ///      the wrapper's fixed `defaultTenorSeconds`, so their required tenor is that constant,
    ///      not a market `swapTerm`.
    ///
    ///      O(allMarketIds.length) (one `markets(...)` read each), O(1) memory, no accumulation
    ///      (no overflow at any market count). Off-chain helper like the rest of this contract.
    function maxRequiredTenorForBaseRateOracle(address oracle) external view returns (uint256 maxTenor) {
        bytes32[] memory ids = core.getAllMarketIds();
        for (uint256 i = 0; i < ids.length; i++) {
            (bool constrains, address baseOracle, uint256 swapTerm) = _baseRateConstraint(ids[i]);
            if (constrains && baseOracle == oracle && swapTerm > maxTenor) maxTenor = swapTerm;
        }
    }

    /// @notice Per-market base-rate tenors that still constrain `oracle` (diagnostic companion to
    ///         {maxRequiredTenorForBaseRateOracle}). Each entry is a constraining market's
    ///         `swapTerm`; a market pair contributes one entry per side.
    /// @dev Same matching / "still constrains" rules as {maxRequiredTenorForBaseRateOracle}. Builds
    ///      an array in memory; for very large market sets prefer that O(1)-memory max or the
    ///      paginated overload below.
    function requiredTenorsForBaseRateOracle(address oracle) external view returns (uint256[] memory tenors) {
        bytes32[] memory ids = core.getAllMarketIds();
        uint256[] memory tmp = new uint256[](ids.length);
        uint256 c;
        for (uint256 i = 0; i < ids.length; i++) {
            (bool constrains, address baseOracle, uint256 swapTerm) = _baseRateConstraint(ids[i]);
            if (constrains && baseOracle == oracle) tmp[c++] = swapTerm;
        }
        tenors = new uint256[](c);
        for (uint256 i = 0; i < c; i++) tenors[i] = tmp[i];
    }

    /// @notice Paginated variant of {requiredTenorsForBaseRateOracle} for very large market sets.
    /// @param oracle Base-rate oracle address as stored on markets (`baseSwapRateOracle`).
    /// @param offset Start index into `allMarketIds` to scan from.
    /// @param limit Max number of `allMarketIds` entries to scan this call (0 = scan to the end).
    /// @return tenors Constraining `swapTerm`s found within the scanned window.
    /// @return nextOffset Index to pass as `offset` next call; equals `allMarketIds.length` when done.
    /// @dev Pages over the raw `allMarketIds` index space (not over matches), so a window may
    ///      return fewer entries than it scanned, or none.
    function requiredTenorsForBaseRateOracle(address oracle, uint256 offset, uint256 limit)
        external
        view
        returns (uint256[] memory tenors, uint256 nextOffset)
    {
        bytes32[] memory ids = core.getAllMarketIds();
        uint256 n = ids.length;
        if (offset >= n) return (new uint256[](0), n);
        // offset < n here (early return above), so `n - offset` cannot underflow. Clamp instead
        // of computing `offset + limit`, which would overflow and revert for a very large `limit`
        // when the intent is simply to scan to the end.
        uint256 end = (limit == 0 || limit > n - offset) ? n : offset + limit;

        uint256[] memory tmp = new uint256[](end - offset);
        uint256 c;
        for (uint256 i = offset; i < end; i++) {
            (bool constrains, address baseOracle, uint256 swapTerm) = _baseRateConstraint(ids[i]);
            if (constrains && baseOracle == oracle) tmp[c++] = swapTerm;
        }
        tenors = new uint256[](c);
        for (uint256 i = 0; i < c; i++) tenors[i] = tmp[i];
        nextOffset = end;
    }

    // ============ Virtual Settlement Share Price ============

    /**
     * @notice Returns an accurate LP share price that virtually settles expired unsettled swaps
     * @dev Delegates to SwapCore.getVirtualSharePrice() (Fair mode) which has direct storage access.
     * @param marketId The market to query
     * @return sharePrice Share price in WAD (1e18 = 1:1 with underlying)
     */
    function getPoolSharePriceVirtual(bytes32 marketId) external view returns (uint256 sharePrice) {
        return core.getVirtualSharePrice(marketId, Types.PriceMode.Fair);
    }

    /**
     * @notice Returns the LP's profit-vest state for UI display.
     * @dev `capActive` is true when a withdrawal right now would be silently capped at
     *      `entryPrice`. Short-circuits the oracle call once the vest has expired.
     *
     *      Returns `(0, 0, false)` for any position with `shares == 0` — non-existent
     *      markets, never-touched LPs, and fully-exited positions where stale
     *      `entryPrice`/`vestEndTimestamp` linger in storage. Reading those stale
     *      fields would mislead UIs that gate a re-deposit on `capActive`, since the
     *      next deposit refreshes the anchor via the `shares == 0` branch in
     *      `SwapCore.supplyCollateral`.
     * @return entryPrice         sharePrice anchored at the deposit that began the
     *                            current vest window — the ceiling for burn pricing
     *                            while `capActive` is true (WAD)
     * @return vestEndTimestamp   Unix seconds after which the cap no longer applies
     * @return capActive          True iff `block.timestamp < vestEndTimestamp` and
     *                            the current burn price (getPoolBurnPrice — the mark
     *                            withdrawCollateral actually uses) exceeds `entryPrice`
     */
    function getLpVestState(
        bytes32 marketId,
        address lpAddress
    ) external view returns (uint256 entryPrice, uint64 vestEndTimestamp, bool capActive) {
        Types.LpPosition memory lpPos = core.getLpPosition(marketId, lpAddress);
        if (lpPos.shares == 0) return (0, 0, false);
        entryPrice = lpPos.entryPrice;
        vestEndTimestamp = lpPos.vestEndTimestamp;
        capActive = block.timestamp < vestEndTimestamp && core.getPoolBurnPrice(marketId) > entryPrice;
    }

    // ============ LP Pool Pricing & Vesting ============

    /// @dev Mirrors SwapCore._revertIfExpiredUnsettled / VirtualShareLib.hasExpiredUnsettledAtHead
    ///      through core externals: skip deleted (zero) and settled queue entries from the pointer,
    ///      bounded to Utils.MAX_POINTER_ADVANCE; the first unsettled entry blocks iff expired.
    ///      Queue end reached ⇒ safe; scan bound hit ⇒ blocked conservatively.
    function _expiredUnsettledAtHead(bytes32 marketId, uint256 swapTerm) private view returns (bool) {
        (uint256 len, uint256 ptr) = core.getExpiryQueueState(marketId);
        uint256 scanned = 0;
        while (ptr < len && scanned < Utils.MAX_POINTER_ADVANCE) {
            bytes32 sid = core.getExpiryQueueEntry(marketId, ptr);
            if (sid == bytes32(0)) {
                ptr++;
                scanned++;
                continue;
            }
            Types.SwapPosition memory pos = _fetchSwap(sid);
            if (pos.settled) {
                ptr++;
                scanned++;
                continue;
            }
            return pos.entryTimestamp + swapTerm <= block.timestamp;
        }
        return ptr < len;
    }

    /**
     * @notice `lpAddress`'s pro-rata claim on the market's still-withheld settlement vesting, in
     *         swap token decimals. The pool-level total is `core.vestingOutstanding(marketId)`;
     *         each LP owns `shares / totalShares` of it. This is display/valuation data, not a
     *         separately claimable balance — the value drips back into the share price by `dripEnd`.
     * @dev Rounding mirrors VirtualShareLib.deductVesting exactly (floor the per-share deduction,
     *      then multiply by shares and floor again — the VirtualShareLib._vestingClaim identity),
     *      so `burn value + claim` never exceeds the undeducted book value. At the MIN_SHARE_PRICE
     *      floor the deduction may itself have been clamped, in which case the raw pro-rata figure
     *      reported here can exceed what the deducted price actually withheld.
     *      Returns 0 (rather than E300) for unknown markets and share-less LPs.
     */
    function lpVestingClaim(bytes32 marketId, address lpAddress) public view returns (uint256) {
        uint256 shares = core.getLpShares(marketId, lpAddress);
        if (shares == 0) return 0;
        uint256 outstanding = core.vestingOutstanding(marketId);
        if (outstanding == 0) return 0;
        (uint256 totalShares, , ) = core.getPoolMetrics(marketId);
        if (totalShares == 0) return 0;
        return Math.mulDiv(shares, Math.mulDiv(outstanding, SwapFormulas.WAD, totalShares), SwapFormulas.WAD);
    }

    /**
     * @notice Exact shares `supplyCollateral` would mint for `collateralAmount` this block,
     *         replicating its rounding and amount-math guards. Reverts with the SAME errors the
     *         live call would: E300 (no market), E400 (zero amount / dust deposit), E414
     *         (underwater floor with active swaps), E415 (expired-unsettled swaps), E728 (index
     *         at floor).
     * @dev Caller-shaped guards are deliberately NOT replicated: authorization (E206) and the LP
     *      whitelist (E201) depend on who sends the transaction, not on the amount math. Parity
     *      with the live call holds when both execute against the same block/oracle state — the
     *      live path refreshes the oracle index before pricing, this preview prices off
     *      `getFreshIndex`'s bit-equivalent read-only simulation. A quote and a transaction
     *      landing in different blocks can diverge; that is what `minSharesOut` is for.
     * @param marketId The market to supply to
     * @param collateralAmount Deposit amount in swap token decimals
     * @return sharesOut Shares minted: `floor(amount × WAD / mintPrice)`; `amount` on an empty pool
     * @return mintPrice Price applied in WAD (WAD for an empty pool)
     */
    function previewSupply(
        bytes32 marketId,
        uint256 collateralAmount
    ) external view returns (uint256 sharesOut, uint256 mintPrice) {
        Types.Market memory market = _fetchMarket(marketId);
        if (!market.exists) revert Errors.E300();
        if (_expiredUnsettledAtHead(marketId, market.swapTerm)) revert Errors.E415();
        if (collateralAmount == 0) revert Errors.E400();
        if (core.getFreshIndex(marketId) <= SwapFormulas.MIN_INDEX) revert Errors.E728();

        if (market.pool.totalShares == 0) {
            return (collateralAmount, SwapFormulas.WAD);
        }

        (uint256 mint, uint256 burnPrice) = core.getPoolMintAndBurnPrice(marketId);
        if (burnPrice == Utils.MIN_SHARE_PRICE && market.pool.lockedCollateral > 0) {
            revert Errors.E414();
        }
        mintPrice = mint;
        sharesOut = Math.mulDiv(collateralAmount, SwapFormulas.WAD, mintPrice);
        if (sharesOut == 0) revert Errors.E400();
    }

    /**
     * @notice Exact outcome `withdrawCollateral(marketId, amount, lpAddress, ...)` would produce
     *         this block. Pass `type(uint256).max` (or any value >= the position's full value) for
     *         a full exit. Replicates the profit-vest cap, the full/partial rounding split, and
     *         every last-LP branch; reverts with the SAME errors the live call would: E300, E400
     *         (zero amount / zero shares), E405 (insufficient available collateral), E407 (no
     *         shares in pool), E413 (same-block deposit), E415, E416 (last share locked), E417
     *         (capped full last-LP exit), E419 (undripped vesting on full last-LP exit).
     * @dev Caller slippage params (`minCollateralOut` → E412, `maxSharesToRedeem` → E418) and
     *      authorization (E206) / receiver (E103) checks are not replicated — feed this preview's
     *      outputs into those params instead. Same block/oracle parity contract as previewSupply.
     * @param marketId The market to withdraw from
     * @param lpAddress The LP whose position is withdrawn
     * @param amount Withdrawal amount in swap token decimals (>= full value ⇒ full exit)
     * @return sharesBurned Shares the call burns (after any last-LP retain-1 adjustment)
     * @return amountOut Tokens received (includes the last-LP dust sweep when it applies)
     * @return capApplied True iff the profit-vest cap bound the price
     * @return effectivePrice Price actually applied: `min(getPoolBurnPrice, entryPrice)` (WAD)
     */
    function previewWithdraw(
        bytes32 marketId,
        address lpAddress,
        uint256 amount
    ) external view returns (uint256 sharesBurned, uint256 amountOut, bool capApplied, uint256 effectivePrice) {
        Types.Market memory market = _fetchMarket(marketId);
        if (!market.exists) revert Errors.E300();
        if (_expiredUnsettledAtHead(marketId, market.swapTerm)) revert Errors.E415();
        if (amount == 0) revert Errors.E400();

        Types.LpPosition memory lpPos = core.getLpPosition(marketId, lpAddress);
        if (lpPos.lastDepositBlock == block.number) revert Errors.E413();

        uint256 totalShares = market.pool.totalShares;
        if (totalShares == 0) revert Errors.E407();

        uint256 sharePrice = core.getPoolBurnPrice(marketId);
        if (block.timestamp < lpPos.vestEndTimestamp && sharePrice > lpPos.entryPrice) {
            sharePrice = lpPos.entryPrice;
            capApplied = true;
        }

        uint256 fullValue = Math.mulDiv(lpPos.shares, sharePrice, SwapFormulas.WAD);
        if (amount >= fullValue) {
            sharesBurned = lpPos.shares;
            amountOut = fullValue;
        } else {
            sharesBurned = Math.mulDiv(amount, SwapFormulas.WAD, sharePrice, Math.Rounding.Ceil);
            amountOut = amount;
        }

        if (totalShares == sharesBurned) {
            if (market.pool.lockedCollateral > 0) {
                if (sharesBurned == 1) revert Errors.E416();
                sharesBurned -= 1;
                amountOut = Math.mulDiv(sharesBurned, sharePrice, SwapFormulas.WAD);
            } else if (capApplied) {
                revert Errors.E417();
            } else if (core.vestingOutstanding(marketId) > 0) {
                // Exactly the live guard `v.amount > 0 && now < v.dripEnd`: the outstanding
                // amount's ceil rounding keeps >= 1 atom withheld until dripEnd.
                revert Errors.E419();
            } else {
                amountOut = market.pool.totalCollateral;
            }
        }

        if (sharesBurned == 0) revert Errors.E400();
        if (amountOut > core.totalLPAvailableCollateral(marketId)) revert Errors.E405();
        effectivePrice = sharePrice;
    }

    struct LpDashboardEntry {
        bytes32 marketId;
        Types.LpPosition position;
        uint256 burnValue; // every share (incl. a last-LP retained one) at the burn price, per-LP vest cap applied
        uint256 fairValue; // shares × fairPrice / WAD — informational midpoint, non-transactable
        uint256 mintPrice;
        uint256 burnPrice; // pool burn price BEFORE the per-LP cap (burnValue embeds the cap)
        uint256 fairPrice;
        bool capActive; // a withdrawal right now would be silently capped at position.entryPrice
        uint256 vestingClaim; // this LP's pro-rata share of vestingOutstanding
        uint256 vestingOutstanding; // pool-level still-withheld settlement vesting
        Types.Market market;
        string description; // referenceRateOracle.description(), "" when it reverts
    }

    /// @notice Batched LP dashboard payload: everything an LP position row needs in one call.
    ///         Successor to viewLPPositions, which predates mint/burn price separation and
    ///         settlement vesting and reports only the informational fair midpoint.
    /// @dev Skips markets that don't exist and positions with zero shares, like viewLPPositions.
    function viewLPDashboard(
        address lpAddress,
        bytes32[] calldata _marketIds
    ) external view returns (LpDashboardEntry[] memory entries) {
        uint256 total;
        for (uint256 i = 0; i < _marketIds.length; i++) {
            Types.Market memory market = _fetchMarket(_marketIds[i]);
            if (market.exists && core.getLpShares(_marketIds[i], lpAddress) > 0) {
                total++;
            }
        }

        entries = new LpDashboardEntry[](total);

        uint256 k;
        for (uint256 i = 0; i < _marketIds.length; i++) {
            bytes32 id = _marketIds[i];
            Types.Market memory market = _fetchMarket(id);
            if (!market.exists) continue;
            Types.LpPosition memory lpPos = core.getLpPosition(id, lpAddress);
            if (lpPos.shares == 0) continue;

            LpDashboardEntry memory e;
            e.marketId = id;
            e.position = lpPos;
            e.market = market;
            e.burnValue = core.getLpValue(id, lpAddress);
            (e.mintPrice, e.burnPrice) = core.getPoolMintAndBurnPrice(id);
            e.fairPrice = core.getPoolSharePrice(id);
            e.fairValue = Math.mulDiv(lpPos.shares, e.fairPrice, SwapFormulas.WAD);
            e.capActive = block.timestamp < lpPos.vestEndTimestamp && e.burnPrice > lpPos.entryPrice;
            e.vestingOutstanding = core.vestingOutstanding(id);
            // market.pool.totalShares > 0 is implied by lpPos.shares > 0.
            e.vestingClaim = e.vestingOutstanding == 0
                ? 0
                : Math.mulDiv(
                    lpPos.shares,
                    Math.mulDiv(e.vestingOutstanding, SwapFormulas.WAD, market.pool.totalShares),
                    SwapFormulas.WAD
                );
            try IRateOracle(market.referenceRateOracle).description() returns (string memory desc) {
                e.description = desc;
            } catch {
                e.description = "";
            }
            entries[k++] = e;
        }
    }

    struct MarketPoolState {
        uint256 mintPrice; // what supplyCollateral mints at (WAD; 1e18 on an empty pool)
        uint256 burnPrice; // what withdrawCollateral burns at, before the per-LP cap (WAD)
        uint256 fairPrice; // informational netted-fair midpoint (WAD)
        uint256 vestingOutstanding; // still-withheld settlement vesting (token decimals)
        uint256 totalShares;
        uint256 totalCollateral;
        uint256 lockedCollateral;
        uint256 availableCollateral; // totalCollateral - lockedCollateral (vesting NOT subtracted)
        uint256 utilizationWad; // lockedCollateral × WAD / totalCollateral (0 on an empty pool)
        bool capBinds; // any occupied bucket has a binding buyer-side cap (pending liquidation)
        bool lpOpsBlocked; // supply/withdraw would revert E415 (expired-unsettled swaps)
    }

    /// @notice Single-call market-page payload: transactable + informational prices, vesting,
    ///         pool aggregates, utilization, and the LP-gate flags.
    /// @dev Prices are still returned in states where the transactions themselves revert (E414
    ///      underwater floor, E415 expired-unsettled) — gate on `lpOpsBlocked` / previewSupply.
    function viewMarketPoolState(bytes32 marketId) external view returns (MarketPoolState memory s) {
        Types.Market memory market = _fetchMarket(marketId);
        if (!market.exists) revert Errors.E300();

        (s.mintPrice, s.burnPrice) = core.getPoolMintAndBurnPrice(marketId);
        s.fairPrice = core.getPoolSharePrice(marketId);
        s.vestingOutstanding = core.vestingOutstanding(marketId);
        s.totalShares = market.pool.totalShares;
        s.totalCollateral = market.pool.totalCollateral;
        s.lockedCollateral = market.pool.lockedCollateral;
        s.availableCollateral = core.totalLPAvailableCollateral(marketId);
        if (s.totalCollateral > 0) {
            s.utilizationWad = Math.mulDiv(s.lockedCollateral, SwapFormulas.WAD, s.totalCollateral);
        }
        s.capBinds = core.anyBucketCapBinds(marketId);
        s.lpOpsBlocked = _expiredUnsettledAtHead(marketId, market.swapTerm);
    }

    // ============ Oracle Index Views ============

    struct OracleIndexInfo {
        address oracle;
        uint256 currentIndex;
        uint256 lastUpdate;
        Types.RateConvention convention;
        int256 cumulativeRateTime;
    }

    /// @notice Get index data for a market's reference rate oracle
    function viewMarketOracleIndex(bytes32 marketId) external view returns (OracleIndexInfo memory info) {
        Types.Market memory market = _fetchMarket(marketId);
        require(market.exists, "Market does not exist");
        info = _fetchOracleIndex(market.referenceRateOracle);
    }

    /**
     * @notice Returns the "current" reference rate for a market, normalized to WAD.
     *         For Spot conventions, returns the live `getRate()` reading. For Cumulative,
     *         derives a continuously-compounded annualized rate from the cumulative index
     *         growth over `windowSeconds` (uses `RateIndexLib.getIndexAt` snapshots).
     * @dev    Window choice is up to the caller — shorter is more responsive but requires
     *         denser snapshots (someone calling `updateMarketRateIndex` regularly).
     *         `isValid` is NOT a staleness gate. Past the last snapshot `getIndexAt` linearly
     *         extrapolates from the last stored pair, so a stale-but-RISING history still yields
     *         `isValid = true` off extrapolated data. The ratio collapses to <= 1 on a flat,
     *         single-snapshot, or FALLING history (the decreasing extrapolation branch, including
     *         its MIN_INDEX pin). And a window whose start predates the first snapshot is not
     *         extrapolated at all — `getIndexAt` returns the oldest stored value flat, so the rate
     *         is annualized over a window the data does not cover. Callers needing freshness must
     *         check `viewMarketOracleIndex` themselves.
     *
     *         Not every failure surfaces as `isValid = false`. Under the SPOT conventions the WAD
     *         normalization runs inside the try's success block, which `catch` does not cover, so an
     *         oracle whose `decimals()` drives `Utils.normalizeToWadSigned` out of range reverts this
     *         view outright rather than returning `(0, false)` — except `decimals() == 95` exactly,
     *         where the normalization neither reverts nor flags: the view returns a sign-flipped
     *         rate with `isValid = true` (see `Utils.normalizeToWadSigned`).
     * @param marketId       The market whose reference rate oracle to read
     * @param windowSeconds  Trailing window for cumulative-convention derivation (ignored for spot)
     * @return rateWad       Annualized rate in WAD (1e18 = 100%)
     * @return isValid       False when the market doesn't exist; under the SPOT conventions, when
     *                       the oracle reverts or reports an invalid response; under CUMULATIVE,
     *                       when `windowSeconds` is 0 or exceeds `block.timestamp`, either index
     *                       reads 0, or the index did not strictly increase (`idxNow <= idxPast`).
     *                       Note the gate is on the raw indices, not the WAD ratio: a one-wei
     *                       increase floors `ratioWad` to 1e18 and returns `(0, true)`.
     */
    function viewCurrentReferenceRate(bytes32 marketId, uint256 windowSeconds)
        external
        view
        returns (int256 rateWad, bool isValid)
    {
        Types.Market memory market = _fetchMarket(marketId);
        if (!market.exists) return (0, false);
        address oracle = market.referenceRateOracle;
        (, , Types.RateConvention convention, ) = core.getOracleIndexData(oracle);

        // Spot conventions: direct oracle read; window is ignored.
        if (convention != Types.RateConvention.Cumulative) {
            try IRateOracle(oracle).getRate() returns (int256 rate, bool ok) {
                if (!ok) return (0, false);
                try IRateOracle(oracle).decimals() returns (uint8 d) {
                    return (Utils.normalizeToWadSigned(rate, d), true);
                } catch { return (0, false); }
            } catch { return (0, false); }
        }

        // Cumulative: window-derived rate from index growth.
        if (windowSeconds == 0 || block.timestamp < windowSeconds) return (0, false);

        uint256 idxNow = core.getIndexAt(marketId, block.timestamp);
        uint256 idxPast = core.getIndexAt(marketId, block.timestamp - windowSeconds);
        if (idxNow == 0 || idxPast == 0 || idxNow <= idxPast) return (0, false);

        uint256 ratioWad = (idxNow * 1e18) / idxPast;
        int256 lnRatio = FixedPointMathLib.lnWad(int256(ratioWad));
        return (lnRatio * int256(uint256(365 days)) / int256(windowSeconds), true);
    }

    /// @notice Get index data by oracle address
    function viewOracleIndex(address oracle) external view returns (OracleIndexInfo memory info) {
        return _fetchOracleIndex(oracle);
    }

    /// @notice Get index data for all unique reference rate oracles across all markets
    /// @param offset Starting index into the market list
    /// @param limit Maximum number of markets to scan
    /// @return infos Array of OracleIndexInfo, one per unique reference rate oracle found in the page
    /// @return total Total number of markets (for pagination)
    function viewAllOracleIndexes(
        uint256 offset,
        uint256 limit
    ) external view returns (OracleIndexInfo[] memory infos, uint256 total) {
        bytes32[] memory ids = core.getAllMarketIds();
        total = ids.length;
        if (offset >= total) return (new OracleIndexInfo[](0), total);

        uint256 end = offset + limit;
        if (end > total) end = total;

        // Collect unique oracle addresses from this page
        address[] memory oracles = new address[](end - offset);
        uint256 uniqueCount;
        for (uint256 i = offset; i < end; i++) {
            // Only read the referenceRateOracle field (slot 1) instead of full market
            (, address oracle, , , , , , bool exists, , , , , , , , , , , , , , ) = core.markets(ids[i]);
            if (!exists) continue;
            bool dup;
            for (uint256 j; j < uniqueCount; j++) {
                if (oracles[j] == oracle) { dup = true; break; }
            }
            if (!dup) { oracles[uniqueCount++] = oracle; }
        }

        infos = new OracleIndexInfo[](uniqueCount);
        for (uint256 i; i < uniqueCount; i++) {
            infos[i] = _fetchOracleIndex(oracles[i]);
        }
    }

    function _fetchOracleIndex(address oracle) private view returns (OracleIndexInfo memory info) {
        info.oracle = oracle;
        (info.currentIndex, info.lastUpdate, info.convention, info.cumulativeRateTime) =
            core.getOracleIndexData(oracle);
    }
}
