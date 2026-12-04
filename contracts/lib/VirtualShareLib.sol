// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { Types } from "../interfaces/Types.sol";
import { SwapFormulas } from "./SwapFormulas.sol";
import { Errors } from "./Errors.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { RateIndexLib } from "./RateIndexLib.sol";
import { Utils } from "./Utils.sol";
import { PoolInternalsLib } from "./PoolInternalsLib.sol";
import { BucketBoundsLib } from "./BucketBoundsLib.sol";

/**
 * @title VirtualShareLib
 * @notice Virtual-settlement share-price math, split out from Utils. Entry point is
 *         computeVirtualSharePrice, called by SwapCore.getVirtualSharePrice via DELEGATECALL.
 */
library VirtualShareLib {
    uint256 private constant WAD = 1e18;

    /// @dev Lazily-loaded current reference index, read through _freshIndex. A wound-down market
    ///      (every expired swap bracketed by a stored snapshot, no active notional left) prices
    ///      entirely from getIndexAt, so the reference oracle is never read and NAV stays answerable
    ///      during an outage. The oracle is read — and so reverts on an outage — only when the math
    ///      needs a current index: an unbracketed expiry or active-bucket MTM. A memory struct so the
    ///      at-most-one-read cache is shared by reference across the helper split.
    struct FreshIndex {
        uint256 value;
        bool loaded;
    }

    function _freshIndex(
        FreshIndex memory fresh,
        address oracle,
        RateIndexLib.RateIndex storage rateIndex
    ) private view returns (uint256) {
        if (!fresh.loaded) {
            fresh.value = Utils.getFreshIndex(oracle, rateIndex);
            fresh.loaded = true;
        }
        return fresh.value;
    }

    /// @notice Computes LP share price after virtually settling expired swaps.
    /// @dev Runs via DELEGATECALL from SwapCore, so storage refs resolve to SwapCore's state.
    ///      Walks the expiry queue, virtually settles expired swaps, then computes share price
    ///      from adjusted memory buckets. Falls back to BucketBoundsLib.calculateLpSharePrice when no
    ///      expired swaps exist. Single entry point for all modes so SwapCore needs only one
    ///      delegatecall stub (EIP-170 headroom). Conservative shares one guard/walk pass and
    ///      diverges only at the leaf: min(fair, accrued-only) over the same settled buckets.
    function computeVirtualSharePrice(
        Types.Market storage market,
        mapping(uint256 => Types.Bucket) storage storageBuckets,
        mapping(bytes32 => Types.SwapPosition) storage swapPositions,
        bytes32[] storage queue,
        uint256 queuePointer,
        RateIndexLib.RateIndex storage rateIndex,
        Types.PriceMode mode,
        Types.VestingReserve storage vesting
    ) public view returns (uint256) {
        uint256 price = _rawVirtualSharePrice(
            market, storageBuckets, swapPositions, queue, queuePointer, rateIndex, mode
        );
        // Subtract the still-withheld early-exit vesting so the virtual mark (vault adapter surface)
        // is continuous across an early exit, exactly as getPoolSharePrice is.
        return deductVesting(price, vesting, market.pool.totalShares);
    }

    function _rawVirtualSharePrice(
        Types.Market storage market,
        mapping(uint256 => Types.Bucket) storage storageBuckets,
        mapping(bytes32 => Types.SwapPosition) storage swapPositions,
        bytes32[] storage queue,
        uint256 queuePointer,
        RateIndexLib.RateIndex storage rateIndex,
        Types.PriceMode mode
    ) internal view returns (uint256) {
        if (!market.exists) revert Errors.E300();
        if (market.pool.totalShares == 0) return WAD;

        // Idle pool (lockedCollateral == 0): no swap collateral is locked, so no unsettled
        // swaps exist and every bucket is empty. With no positions to virtually settle,
        // unrealizedPnL is zero and the share price is exactly totalCollateral/totalShares
        // (floored) — the same value the oracle-priced path below would compute, but without
        // a reference-oracle read. Pricing this path off the oracle would needlessly couple
        // NAV reads to oracle liveness. Matches the idle branch in withdrawal/valuation.
        if (market.pool.lockedCollateral == 0) {
            uint256 idlePrice = Math.mulDiv(market.pool.totalCollateral, WAD, market.pool.totalShares);
            return idlePrice < Utils.MIN_SHARE_PRICE ? Utils.MIN_SHARE_PRICE : idlePrice;
        }

        address oracle = market.referenceRateOracle;
        Types.RateConvention convention = RateIndexLib.getConvention(rateIndex, oracle);

        // Lazily-loaded current index — see FreshIndex.
        FreshIndex memory fresh;

        // The queue walk lives in its own private helper so each function's frame stays within
        // the via-IR stack limit. An empty memBuckets means no expired swap was found.
        (Types.Bucket[] memory memBuckets, int256 collateralDelta) = _virtuallySettleExpiredHead(
            market, storageBuckets, swapPositions, queue, queuePointer, rateIndex, fresh, convention
        );

        if (memBuckets.length == 0) {
            uint256[] memory expiryIndices = new uint256[](uint256(market.numBuckets) * Utils.NUM_RATE_BANDS);
            (uint256[] memory occupiedIds, uint256 occupiedCount) =
                Utils.occupiedBucketIds(storageBuckets, market.numBuckets);
            for (uint256 k = 0; k < occupiedCount; k++) {
                uint256 i = occupiedIds[k];
                if (storageBuckets[i].lpNotional == 0) continue;
                uint256 expiryTime =
                    storageBuckets[i].weightedEntryTime / storageBuckets[i].lpNotional + market.swapTerm;
                if (block.timestamp > expiryTime) {
                    expiryIndices[i] = _resolveIndexAtOrVirtual(rateIndex, oracle, expiryTime, fresh);
                }
            }
            // No expired swaps ⇒ every unsettled position is still active (idle pool handled above),
            // so the price marks live buckets to the current index. Load it; an outage reverts here.
            uint256 freshIndex = _freshIndex(fresh, oracle, rateIndex);
            if (mode == Types.PriceMode.Conservative) {
                uint256 fair = BucketBoundsLib.calculateLpSharePrice(
                    storageBuckets, market, freshIndex, expiryIndices, convention, false
                );
                uint256 accrued = BucketBoundsLib.calculateLpSharePrice(
                    storageBuckets, market, freshIndex, expiryIndices, convention, true
                );
                return fair < accrued ? fair : accrued;
            }
            return BucketBoundsLib.calculateLpSharePrice(
                storageBuckets, market, freshIndex, expiryIndices, convention, mode == Types.PriceMode.AccruedOnly
            );
        }

        if (mode == Types.PriceMode.Conservative) {
            uint256 fair = _calculateLpSharePriceFromMemory(
                memBuckets, market, rateIndex, fresh, collateralDelta, convention, false
            );
            uint256 accrued = _calculateLpSharePriceFromMemory(
                memBuckets, market, rateIndex, fresh, collateralDelta, convention, true
            );
            return fair < accrued ? fair : accrued;
        }
        return _calculateLpSharePriceFromMemory(
            memBuckets, market, rateIndex, fresh, collateralDelta, convention, mode == Types.PriceMode.AccruedOnly
        );
    }

    /// @dev Walks the head of the expiry queue and virtually settles every expired unsettled swap
    ///      into memory copies of the buckets. Returns an empty `memBuckets` when no expired swap
    ///      exists (the caller then prices from storage buckets). Split out of
    ///      computeVirtualSharePrice to keep both frames within the via-IR stack limit.
    function _virtuallySettleExpiredHead(
        Types.Market storage market,
        mapping(uint256 => Types.Bucket) storage storageBuckets,
        mapping(bytes32 => Types.SwapPosition) storage swapPositions,
        bytes32[] storage queue,
        uint256 ptr,
        RateIndexLib.RateIndex storage rateIndex,
        FreshIndex memory fresh,
        Types.RateConvention convention
    ) private view returns (Types.Bucket[] memory memBuckets, int256 collateralDelta) {
        // memBuckets is compact — one entry per occupied sub-bucket, not the full
        // numBuckets * NUM_RATE_BANDS space — so memory scales with live positions, not bucket
        // capacity (this path is reachable from a state-changing adapter allocate/deallocate).
        // occupiedIds (ascending) is built lazily on the first expired swap; _indexOfBucket maps a
        // swap's sub-bucket id to its compact slot.
        uint256[] memory occupiedIds;
        uint256 occupiedCount;

        // queue.length is re-read each iteration; the walk breaks at the first live non-expired
        // swap, so the extra SLOADs are bounded by the settled/expired prefix, normally tiny.
        while (ptr < queue.length) {
            bytes32 sid = queue[ptr++];
            if (sid == bytes32(0)) continue;

            Types.SwapPosition memory swap = swapPositions[sid];
            if (swap.settled || swap.notionalAmount == 0) continue;
            if (swap.entryTimestamp + market.swapTerm > block.timestamp) break;

            if (memBuckets.length == 0) {
                (occupiedIds, occupiedCount) = Utils.occupiedBucketIds(storageBuckets, market.numBuckets);
                // occupiedCount >= 1: the expired swap that got us here still contributes to its
                // bucket's aggregate, so that bucket is occupied. A non-empty memBuckets is also the
                // sentinel the caller uses to mean "expired swaps were settled".
                memBuckets = new Types.Bucket[](occupiedCount);
                for (uint256 k = 0; k < occupiedCount; k++) {
                    // Hot-field copy: skips only the removal-only certified moments. valuationOnly=false
                    // keeps every netting moment because _virtuallyRemoveSwap decrements them in memory
                    // before the mark (see Utils.copyBucketHot).
                    memBuckets[k] = Utils.copyBucketHot(
                        storageBuckets[occupiedIds[k]], convention, Utils.compoundedAccrualBasis(convention, market.rateType), false
                    );
                }
            }

            uint256 expiryIndex = _resolveIndexAtOrVirtual(
                rateIndex, market.referenceRateOracle, swap.entryTimestamp + market.swapTerm, fresh
            );
            if (expiryIndex == 0) expiryIndex = _freshIndex(fresh, market.referenceRateOracle, rateIndex);

            collateralDelta += _virtuallySettleSwap(swap, market, expiryIndex, convention);
            _virtuallyRemoveSwap(
                memBuckets,
                _indexOfBucket(
                    occupiedIds,
                    occupiedCount,
                    Utils.getBucketId(
                        swap.entryTimestamp,
                        Utils.lpRateOf(market.rateType, swap),
                        market.bucketInterval,
                        market.numBuckets,
                        convention
                    )
                ),
                swap,
                market.rateType,
                convention
            );
        }
    }

    /// @dev Binary-searches the ascending `ids[0..count)` for `subBucketId`, returning its compact
    ///      memBuckets slot. occupiedBucketIds emits ids in ascending order (words ascending,
    ///      lowest bit first), so the array is sorted. The id is always present — it is the
    ///      sub-bucket of a swap that contributed to the aggregate when the set was built — so the
    ///      revert is an unreachable internal-invariant guard, not an expected path.
    function _indexOfBucket(
        uint256[] memory ids,
        uint256 count,
        uint256 subBucketId
    ) private pure returns (uint256) {
        uint256 lo = 0;
        uint256 hi = count; // exclusive
        while (lo < hi) {
            uint256 mid = (lo + hi) >> 1;
            uint256 v = ids[mid];
            if (v == subBucketId) return mid;
            if (v < subBucketId) lo = mid + 1;
            else hi = mid;
        }
        revert Errors.E730();
    }

    /// @dev Resolves the index at `targetTime` from a real snapshot when one exists at or after
    ///      it, falling back to virtual extrapolation from the current index otherwise. Only the
    ///      fallback reads the oracle (via the `fresh` cache) — a bracketed target stays oracle-free.
    function _resolveIndexAtOrVirtual(
        RateIndexLib.RateIndex storage rateIndex,
        address oracle,
        uint256 targetTime,
        FreshIndex memory fresh
    ) private view returns (uint256) {
        if (RateIndexLib.hasSnapshotAtOrAfter(rateIndex, oracle, targetTime)) {
            return RateIndexLib.getIndexAt(rateIndex, oracle, targetTime);
        }
        return RateIndexLib.getIndexAtVirtual(
            rateIndex, oracle, targetTime, block.timestamp, _freshIndex(fresh, oracle, rateIndex)
        );
    }

    /// @dev Computes the collateral delta from virtually settling a single expired swap.
    function _virtuallySettleSwap(
        Types.SwapPosition memory swap,
        Types.Market storage market,
        uint256 expiryIndex,
        Types.RateConvention convention
    ) private view returns (int256 delta) {
        int256 floatingRate = SwapFormulas.deriveRateFromIndex(
            swap.entryFloatingIndex, expiryIndex, market.swapTerm, convention
        );

        int256 fixedPayment;
        int256 floatingPayment;
        if (market.rateType == Types.RateType.BUY_FIXED) {
            fixedPayment = SwapFormulas.calculateSwapPayment(
                swap.notionalAmount, swap.swapRate, market.swapTerm, 0, 0
            );
            floatingPayment = SwapFormulas.calculateSwapPayment(
                swap.notionalAmount, floatingRate, market.swapTerm, 0, 0
            );
        } else {
            fixedPayment = SwapFormulas.calculateSwapPayment(
                swap.notionalAmount, swap.baseRate, market.swapTerm, 0, 0
            );
            floatingPayment = SwapFormulas.calculateSwapPayment(
                swap.notionalAmount, floatingRate, market.swapTerm,
                swap.utilFee, swap.riskPremium
            );
        }

        (uint256 netObligation, bool buyerOwes) =
            SwapFormulas.calculateNetObligation(fixedPayment, floatingPayment);
        if (market.rateType == Types.RateType.BUY_FLOATING) buyerOwes = !buyerOwes;

        if (buyerOwes) {
            uint256 settled = swap.collateralBalance >= netObligation ? netObligation : swap.collateralBalance;
            delta = SwapFormulas.safeCast(settled);
        } else {
            uint256 settled = swap.poolCollateralBacking >= netObligation ? netObligation : swap.poolCollateralBacking;
            delta = -SwapFormulas.safeCast(settled);
        }
    }

    /// @dev Virtually removes a swap's contribution from an in-memory bucket.
    /// @param slot COMPACT index into memBuckets (position in the occupied set), NOT the raw
    ///        sub-bucket id — memBuckets is compacted to occupied entries. Callers must map a
    ///        sub-bucket id through _indexOfBucket first; passing a raw id reads the wrong bucket
    ///        or overruns the array.
    function _virtuallyRemoveSwap(
        Types.Bucket[] memory memBuckets,
        uint256 slot,
        Types.SwapPosition memory swap,
        Types.RateType,
        Types.RateConvention convention
    ) private pure {
        Types.Bucket memory bucket = memBuckets[slot];

        if (swap.notionalAmount <= bucket.lpNotional) {
            bucket.lpNotional -= swap.notionalAmount;
        } else {
            bucket.lpNotional = 0;
        }

        int256 lpRate = swap.baseRate; // the banding/moment key — see Utils.lpRateOf
        bucket.weightedLpRate -= lpRate * SwapFormulas.safeCast(swap.notionalAmount);

        uint256 weightedTime = swap.entryTimestamp * swap.notionalAmount;
        if (weightedTime <= bucket.weightedEntryTime) {
            bucket.weightedEntryTime -= weightedTime;
        } else {
            bucket.weightedEntryTime = 0;
        }

        uint256 inverseIndex = Math.mulDiv(
            swap.notionalAmount, SwapFormulas.INITIAL_INDEX, swap.entryFloatingIndex
        );
        if (inverseIndex <= bucket.weightedInverseIndex) {
            bucket.weightedInverseIndex -= inverseIndex;
        } else {
            bucket.weightedInverseIndex = 0;
        }

        // Arithmetic index moment — unconditional, mirroring Utils.add/removeSwapFromBucket (every
        // convention maintains it now). This memory path does not re-certify boxes, so the new
        // certified-tightening squares are intentionally NOT reconstructed here (unread on the
        // virtual mark, same rationale as the (baseRate,entryTime) squares in PoolInternalsLib).
        uint256 entryIndexMoment = swap.notionalAmount * swap.entryFloatingIndex;
        if (entryIndexMoment <= bucket.weightedEntryIndex) {
            bucket.weightedEntryIndex -= entryIndexMoment;
        } else {
            bucket.weightedEntryIndex = 0;
        }
        if (convention == Types.RateConvention.SpotCompoundRate) {
            // Signed moment, no clamp — mirrors Utils.removeSwapFromBucket exactly (the shared
            // helper guarantees the virtual subtraction matches the storage one bit-for-bit).
            bucket.weightedLnIndex -= SwapFormulas.lnIndexMoment(swap.notionalAmount, swap.entryFloatingIndex);
        }

        {
            uint256 weightedFee = swap.utilFee * swap.notionalAmount;
            if (weightedFee <= bucket.weightedUtilFee) {
                bucket.weightedUtilFee -= weightedFee;
            } else {
                bucket.weightedUtilFee = 0;
            }
            uint256 weightedPremium = swap.riskPremium * swap.notionalAmount;
            if (weightedPremium <= bucket.weightedRiskPremium) {
                bucket.weightedRiskPremium -= weightedPremium;
            } else {
                bucket.weightedRiskPremium = 0;
            }
            uint256 weightedFeeTime =
                (swap.utilFee + swap.riskPremium) * swap.notionalAmount * swap.entryTimestamp;
            if (weightedFeeTime <= bucket.weightedFeeTime) {
                bucket.weightedFeeTime -= weightedFeeTime;
            } else {
                bucket.weightedFeeTime = 0;
            }

            // Mirror the (baseRate, entryTime) second moments (see Utils.removeSwapFromBucket) so the
            // convexity correction sees moments consistent with the virtually-settled bucket.
            uint256 absRate = SwapFormulas.abs(swap.baseRate);
            uint256 weightedRateSq = Math.mulDiv(swap.notionalAmount, absRate * absRate, WAD);
            if (weightedRateSq <= bucket.weightedRateSq) {
                bucket.weightedRateSq -= weightedRateSq;
            } else {
                bucket.weightedRateSq = 0;
            }
            bucket.weightedRateTime -= swap.baseRate * SwapFormulas.safeCast(swap.notionalAmount * swap.entryTimestamp);
            uint256 weightedTimeSq = swap.notionalAmount * (swap.entryTimestamp * swap.entryTimestamp);
            if (weightedTimeSq <= bucket.weightedTimeSq) {
                bucket.weightedTimeSq -= weightedTimeSq;
            } else {
                bucket.weightedTimeSq = 0;
            }
        }

        if (swap.collateralBalance <= bucket.totalBuyerCollateral) {
            bucket.totalBuyerCollateral -= swap.collateralBalance;
        } else {
            bucket.totalBuyerCollateral = 0;
        }
        if (swap.poolCollateralBacking <= bucket.totalPoolBacking) {
            bucket.totalPoolBacking -= swap.poolCollateralBacking;
        } else {
            bucket.totalPoolBacking = 0;
        }

        // Match storage removeSwapFromBucket: decrement the member count so the convexity correction's
        // memberCount > 1 gate excludes a virtually-reduced single-member remainder. The moment sums
        // above already self-zero the correction there; this keeps the gate consistent with real bucket
        // state rather than relying on that, and never underflows (guarded).
        if (bucket.memberCount > 0) bucket.memberCount -= 1;

        memBuckets[slot] = bucket;
    }

    /// @dev Memory-array variant of share price computation, used after virtual settlement.
    function _calculateLpSharePriceFromMemory(
        Types.Bucket[] memory memBuckets,
        Types.Market memory market,
        RateIndexLib.RateIndex storage rateIndex,
        FreshIndex memory fresh,
        int256 collateralDelta,
        Types.RateConvention convention,
        bool accruedOnly
    ) private view returns (uint256 sharePrice) {
        if (market.pool.totalShares == 0) {
            return WAD;
        }

        int256 unrealizedPnL = _calculateTotalUnrealizedPnLMemory(memBuckets, market, rateIndex, fresh, convention, accruedOnly);

        return BucketBoundsLib._computeSharePrice(market.pool.totalCollateral, market.pool.totalShares, unrealizedPnL, collateralDelta);
    }

    /// @dev Calculates total unrealized P&L from in-memory buckets. Post-virtual-settlement,
    ///      all expired swaps have been removed so every remaining bucket is treated as active.
    function _calculateTotalUnrealizedPnLMemory(
        Types.Bucket[] memory memBuckets,
        Types.Market memory market,
        RateIndexLib.RateIndex storage rateIndex,
        FreshIndex memory fresh,
        Types.RateConvention convention,
        bool accruedOnly
    ) private view returns (int256 totalLpPnL) {
        uint256 numBuckets = memBuckets.length;
        uint256[] memory tenors = new uint256[](numBuckets);
        uint256[] memory activeBucketIds = new uint256[](numBuckets);
        uint256 activeCount = 0;

        for (uint256 i = 0; i < numBuckets; i++) {
            if (memBuckets[i].lpNotional == 0) continue;

            uint256 avgEntryTime = memBuckets[i].weightedEntryTime / memBuckets[i].lpNotional;
            uint256 timeElapsed = block.timestamp > avgEntryTime ? block.timestamp - avgEntryTime : 0;
            if (timeElapsed > market.swapTerm) {
                timeElapsed = market.swapTerm;
            }
            uint256 remainingTenor = market.swapTerm > timeElapsed ? market.swapTerm - timeElapsed : 0;

            if (remainingTenor > 0) {
                tenors[activeCount] = remainingTenor;
                activeBucketIds[activeCount] = i;
                activeCount++;
            }
        }

        if (activeCount == 0) return totalLpPnL;

        // Active notional remains ⇒ a current index is required. Loaded here, not at entry, so the
        // all-expired path returns above without an oracle read.
        uint256 oracleIndex = _freshIndex(fresh, market.referenceRateOracle, rateIndex);

        uint256[] memory trimmedTenors = new uint256[](activeCount);
        for (uint256 i = 0; i < activeCount; i++) {
            trimmedTenors[i] = tenors[i];
        }

        // Twin of BucketBoundsLib.calculateTotalUnrealizedPnL: skipped under accruedOnly, where the projected
        // leg is dropped and the rates are unused — keeps the accrued-only mark computable through a
        // base-oracle outage.
        int256[] memory rates = accruedOnly
            ? new int256[](activeCount)
            : Utils.getBaseRateOracleBatch(market.baseSwapRateOracle, trimmedTenors);

        // Twin of BucketBoundsLib.calculateTotalUnrealizedPnL: accrued-only marks accrue the fixed-leg base
        // on the compounded curve (see Utils.compoundedAccrualBasis); fair mode values the fixed
        // leg over the full term.
        bool compoundAccruedBase = accruedOnly && Utils.compoundedAccrualBasis(convention, market.rateType);

        for (uint256 i = 0; i < activeCount; i++) {
            // Negative-rate gate — twin of BucketBoundsLib.calculateTotalUnrealizedPnL; skipped under
            // accruedOnly since that path drops the projected leg and the rate is unused.
            if (!accruedOnly) Utils.requireNonNegativeCumulativeRate(rates[i], convention);
            // expiryRateDuration 0: every virtually-settled bucket is active by construction.
            totalLpPnL += SwapFormulas.calculateBucketUnrealizedPnL(
                memBuckets[activeBucketIds[i]], market.swapTerm, market.rateType, rates[i], oracleIndex, 0, convention, accruedOnly, compoundAccruedBase, block.timestamp
            );
        }
    }

    /// @notice The market's still-withheld settlement vesting (see PoolInternalsLib).
    /// @dev Passthrough so SwapCore's public view reaches it through a library it ALREADY links.
    ///      Calling PoolInternalsLib directly from SwapCore would add a link requirement to every
    ///      SwapCore deployment site — the deploy script and ~20 Hardhat suites — none of which are
    ///      type-checked against it; the miss surfaces only as an unresolved bytecode placeholder at
    ///      deploy time. This library is linked everywhere SwapCore is, and already links
    ///      PoolInternalsLib for deductVesting below.
    function vestingOutstanding(Types.VestingReserve storage v) public view returns (uint256) {
        return PoolInternalsLib.vestingOutstanding(v);
    }

    /// @notice Subtracts a market's still-withheld early-exit vesting from a raw share price.
    /// @dev NAV_adjusted = NAV − outstanding and price = NAV/shares, so the deduction is exactly
    ///      `outstanding·WAD/totalShares`, re-floored at MIN_SHARE_PRICE. Exact in the un-floored
    ///      regime — the only regime where deposits are allowed (a floored pool with active swaps is
    ///      E414-blocked). Reaches vestingOutstanding via PoolInternalsLib (the settle-path owner).
    function deductVesting(
        uint256 price,
        Types.VestingReserve storage v,
        uint256 totalShares
    ) public view returns (uint256) {
        if (totalShares == 0) return price;
        uint256 outstanding = PoolInternalsLib.vestingOutstanding(v);
        if (outstanding == 0) return price;
        uint256 deduction = Math.mulDiv(outstanding, WAD, totalShares);
        uint256 adj = price > deduction ? price - deduction : 0;
        return adj < Utils.MIN_SHARE_PRICE ? Utils.MIN_SHARE_PRICE : adj;
    }

    /// @notice Full mark-to-market LP share price with the early-exit vesting deduction applied.
    /// @dev DELEGATECALL entry for SwapCore.getPoolSharePrice — bundles the zero-shares / idle-pool /
    ///      oracle branches and the vesting deduction so SwapCore carries one stub (EIP-170 headroom).
    ///      Idle pools (lockedCollateral == 0) price oracle-free at totalCollateral/totalShares, so
    ///      NAV reads stay answerable during a reference-oracle outage. Caller checks market.exists.
    ///      Calls back into BucketBoundsLib.computePoolSharePrice.
    function poolSharePrice(
        Types.Market storage market,
        mapping(uint256 => Types.Bucket) storage buckets,
        RateIndexLib.RateIndex storage rateIndex,
        Types.VestingReserve storage vesting
    ) public view returns (uint256 price) {
        Types.Pool storage pool = market.pool;
        uint256 totalShares = pool.totalShares;
        if (totalShares == 0) return WAD; // Safe default
        if (pool.lockedCollateral == 0) {
            uint256 idlePrice = Math.mulDiv(pool.totalCollateral, WAD, totalShares);
            price = idlePrice < Utils.MIN_SHARE_PRICE ? Utils.MIN_SHARE_PRICE : idlePrice;
        } else {
            price = BucketBoundsLib.computePoolSharePrice(market, buckets, rateIndex);
        }
        return deductVesting(price, vesting, totalShares);
    }

    /// @notice Both prices supplyCollateral needs, in one delegatecall (SwapCore EIP-170 headroom):
    ///         `anchorPrice` is the burn mark (poolBurnPrice) — it seeds the profit-vest anchor and
    ///         drives the E414 floor guard, so the anchor compares like-for-like with the price a
    ///         later withdrawal burns at; `mintPrice` is the ACCRUED-ONLY share price at each
    ///         bucket's conservative UPPER bound, with NO vesting deduction.
    /// @dev Mint-price construction, term by term:
    ///      - Accrued-only basis: the projected remaining leg is excluded, so deposits transact on
    ///        the same basis the liquidation trigger reads — a mint just before a buyer-side
    ///        liquidation pays the executable accrued gain up front and cannot capture the jump
    ///        (liquidation-ordering finding). Projected PnL reaches the share price only as it
    ///        accrues (profit-locking semantics; the vest anchor covers the ramp).
    ///      - Upper bound (BucketBoundsLib): the netted aggregate can UNDERSTATE true NAV when a
    ///        member's loss sits past its own pool backing (cap-after-netting finding); minting at
    ///        the upper bound means a depositor can never underpay against that hidden claim. The
    ///        bound collapses to the exact netted value when no member cap can bind on the accrued
    ///        mark (per-mark gate — the fair mark's gate does not hold it hostage).
    ///      - No liquidation-reward deduction: the burn side's reward slice fires on a box-min
    ///        trigger that any member could reach, so carried into the mint it would let deposits
    ///        into multi-member buckets mint below true value. A deposit made while a pool-side
    ///        liquidation is executable but not yet executed therefore pays for the reward that
    ///        liquidation removes, losing about D·R/(V+D) to the incumbents when it lands (deposit
    ///        D, reward R, pool value V). The shares still match the quote, so minSharesOut does
    ///        not catch it; a wide mint/burn spread (getPoolMintAndBurnPrice) signals it, and
    ///        liquidating first (permissionless, the caller earns R) avoids it.
    ///      - No vesting deduction: a deposit while an early-exit reserve is still draining pays
    ///        full freight for the pending drip, so it cannot skim it from the incumbents it is
    ///        owed to (post-exit JIT dilution) — deduction and add-back cancel exactly.
    ///      Idle pools (lockedCollateral == 0) price oracle-free at book value, undeducted.
    function poolMintAndAnchorPrices(
        Types.Market storage market,
        mapping(uint256 => Types.Bucket) storage buckets,
        RateIndexLib.RateIndex storage rateIndex,
        Types.VestingReserve storage vesting
    ) public view returns (uint256 anchorPrice, uint256 mintPrice) {
        BurnQuote memory q = _burnQuote(market, buckets, rateIndex, vesting);
        return (q.burnPrice, q.mintPrice);
    }

    /// @notice Everything supplyCollateral needs to mint `collateralAmount` for an LP holding
    ///         `lpShares`, off one fold: the anchor/mint pair (poolMintAndAnchorPrices), the shares
    ///         minted at `mintPrice`, and `positionValue` — the LP's shares after the mint at the same
    ///         fold's reported-mark bound on the post-mint totals (see _positionValue), for a caller that books the
    ///         position (KairosMarketAdapter reports it to its vault as the allocation its caps are
    ///         checked against) without a second scan of the book. Never below the exact mark
    ///         getVirtualSharePrice(Conservative) reports for the same shares. An empty pool mints 1:1.
    function quoteDeposit(
        Types.Market storage market,
        mapping(uint256 => Types.Bucket) storage buckets,
        RateIndexLib.RateIndex storage rateIndex,
        Types.VestingReserve storage vesting,
        uint256 collateralAmount,
        uint256 lpShares
    ) public view returns (uint256 anchorPrice, uint256 mintPrice, uint256 sharesToMint, uint256 positionValue) {
        BurnQuote memory q = _burnQuote(market, buckets, rateIndex, vesting);
        anchorPrice = q.burnPrice;
        mintPrice = q.mintPrice;
        sharesToMint = Math.mulDiv(collateralAmount, WAD, mintPrice);
        Types.Pool storage pool = market.pool;
        positionValue = _positionValue(
            pool.totalCollateral + collateralAmount,
            pool.totalShares + sharesToMint,
            lpShares + sharesToMint,
            q.pnlLower,
            q.spread + q.dustWidth,
            vesting
        );
    }

    /// @dev Everything one fused fold says about the pool, in share-price terms. The single body
    ///      behind the mint/anchor pair, the burn price and the LP withdrawal, so no two of them
    ///      can price the same book differently.
    struct BurnQuote {
        uint256 burnPrice; // vesting-deducted min(fair, accrued) lower — what a burn transacts at
        uint256 mintPrice; // accrued-only upper, undeducted — what a mint transacts at
        int256 pnlLower; // the burn's PnL basis (0 on an idle pool)
        int256 accruedLower; // accrued leg's lower PnL sum; with fairUpper, the liquidation-gap signal
        int256 fairUpper; // fair leg's upper PnL sum (lower + spread)
        bool capBinds; // a buyer-side cap binds somewhere in the book
        uint256 spread; // PnL units, pool-wide: how far above the burn basis the exact reported mark can sit, dust aside
        uint256 dustWidth; // PnL units, pool-wide: the dust buckets' bracket — left out of spread (E422), not of a reported position
    }

    function _burnQuote(
        Types.Market storage market,
        mapping(uint256 => Types.Bucket) storage buckets,
        RateIndexLib.RateIndex storage rateIndex,
        Types.VestingReserve storage vesting
    ) private view returns (BurnQuote memory q) {
        Types.Pool storage pool = market.pool;
        uint256 totalShares = pool.totalShares;
        if (totalShares == 0) {
            q.burnPrice = WAD;
            q.mintPrice = WAD;
            return q;
        }

        // Idle pool: both prices come from book value (oracle-free); burn == the idle price
        // vesting-deducted, mint == book value undeducted.
        if (pool.lockedCollateral == 0) {
            uint256 idlePrice = Math.mulDiv(pool.totalCollateral, WAD, totalShares);
            if (idlePrice < Utils.MIN_SHARE_PRICE) idlePrice = Utils.MIN_SHARE_PRICE;
            q.burnPrice = deductVesting(idlePrice, vesting, totalShares);
            q.mintPrice = idlePrice;
            return q;
        }

        // Active pool: one fused pass yields mint upper + both burn lower legs, sharing a single
        // occupancy scan, one expiry-index resolution, and one per-bucket loop.
        address oracle = market.referenceRateOracle;
        uint256 freshIndex = Utils.getFreshIndex(oracle, rateIndex);
        Types.RateConvention convention = RateIndexLib.getConvention(rateIndex, oracle);

        (
            int256 mintUpper,
            int256 accruedLower,
            int256 fairLower,
            bool capBinds,
            uint256 accSpread,
            uint256 fairSpread,
            uint256 dustWidth
        ) = BucketBoundsLib.poolBounds(buckets, market, rateIndex, freshIndex, convention, pool.totalCollateral);
        q.accruedLower = accruedLower;
        q.fairUpper = fairLower + int256(fairSpread);
        q.capBinds = capBinds;
        q.dustWidth = dustWidth;
        q.pnlLower = fairLower < accruedLower ? fairLower : accruedLower;

        // burn == poolBurnPrice(active): min(fair, accrued) lower legs, vesting-deducted.
        q.burnPrice = deductVesting(
            BucketBoundsLib._computeSharePrice(pool.totalCollateral, totalShares, q.pnlLower, 0),
            vesting,
            totalShares
        );
        q.mintPrice = BucketBoundsLib._computeSharePrice(pool.totalCollateral, totalShares, mintUpper, 0);

        // The exact reported mark (getVirtualSharePrice(Conservative): the min of the un-margined
        // netted legs) sits at most `spread` above the burn's PnL basis — the spread of the leg the
        // burn prices on, since the other leg's exact mark is at least its own lower. On a tie the
        // min of the exact legs clears the burn by at most the smaller spread. Dust buckets are the
        // one exception: their bracket is left out of the spreads (BucketBoundsLib.DUST_BUCKET_DIVISOR)
        // and carried on dustWidth instead.
        q.spread = accruedLower < fairLower
            ? accSpread
            : (fairLower < accruedLower ? fairSpread : Math.min(accSpread, fairSpread));
    }

    /// @notice The share price an immediate burn uses: the fair vesting-adjusted mark capped at the
    ///         vesting-adjusted ACCRUED-ONLY mark — the basis the liquidation trigger reads
    ///         (Utils.isSwapLiquidatable) and the boundary a pool-side liquidation realizes. Pricing
    ///         burns at min(fair, accrued) folds an executable pool-side liquidation into the exit
    ///         price, so a withdrawal ordered just before that (permissionless, observable)
    ///         liquidation cannot shift the crystallized loss onto the remaining LPs. This is the
    ///         withdrawal-side twin of the gain-side drip in Utils.liquidateSwap: gains are vested,
    ///         losses reprice the burn. One-directional: when the accrued mark is ABOVE fair (a
    ///         seizable buyer), burns stay at fair — exiting early forgoes the coming (drip-vested)
    ///         gain, which penalizes only the exiter.
    /// @dev Both legs are valued at each bucket's conservative LOWER bound (BucketBoundsLib), so
    ///      neither cap-after-netting overstatement nor the liquidation-incentive slice survives:
    ///      - the accrued leg's bound is liquidation-threshold-aware — when a member could be past
    ///        the pool-side trigger (backing − reward), the bound extends to the FULL backing the
    ///        transfer would remove, so a pre-liquidation burn cannot dodge the reward slice. The
    ///        trigger is tested on bucket aggregates, whose caps and rewards floor separately from
    ///        each member's (Utils.isSwapLiquidatable), so it can sit a few token atoms of the
    ///        member's obligation past that member's own trigger. A burn while the obligation is in
    ///        that gap omits the whole slice and shifts the exiter's share of the reward onto the
    ///        remaining LPs. The gap is a few atoms of obligation, so it is rarely open and closes
    ///        once the obligation moves on or the member is liquidated; accepted;
    ///      - the fair leg's bound covers a member gain netted past its own buyer-collateral cap,
    ///        so an exiter cannot escape the projected-loss penalty through netted overstatement.
    ///      Each leg collapses to its exact netted mark when no member cap can bind on that mark
    ///      (per-mark gate) — the calm-state price is unchanged. Idle pools (lockedCollateral == 0) hold no liquidatable swaps and
    ///      price oracle-free at book value — LP exits remain answerable through a reference-oracle
    ///      outage.
    function poolBurnPrice(
        Types.Market storage market,
        mapping(uint256 => Types.Bucket) storage buckets,
        RateIndexLib.RateIndex storage rateIndex,
        Types.VestingReserve storage vesting
    ) public view returns (uint256 burnPrice) {
        // Delegates to poolMintAndAnchorPrices' anchor leg — ONE body for the burn price upholds
        // the invariants documented above; mintPrice rides the same fused poolBounds pass, so the
        // only extra work is one discarded _computeSharePrice.
        (burnPrice,) = poolMintAndAnchorPrices(market, buckets, rateIndex, vesting);
    }

    /// @notice True iff any occupied bucket has a buyer-side cap binding — a member whose realized LP
    ///         gain exceeds its posted buyer collateral, i.e. a buyer that is liquidatable and whose
    ///         liquidation would seize collateral into the pool. The permissionless-exit gate in
    ///         `withdraw` reads this flag off its own fold; the view serves Views and tests. Unlike
    ///         the netted accrued-vs-fair mark, the per-bucket
    ///         coupled-overshoot check cannot be masked by a second swap's opposite projected leg —
    ///         the coupled fold over-approximates every member's own (gain − cap)⁺, so a
    ///         liquidatable member keeps the overshoot positive regardless of co-members
    ///         (BucketBoundsLib._activeBucketBounds).
    ///         Idle pools (no locked collateral ⇒ no active swaps) return false without an oracle read.
    function anyBucketCapBinds(
        Types.Market storage market,
        mapping(uint256 => Types.Bucket) storage buckets,
        RateIndexLib.RateIndex storage rateIndex
    ) public view returns (bool) {
        if (market.pool.lockedCollateral == 0) return false;
        address oracle = market.referenceRateOracle;
        uint256 freshIndex = Utils.getFreshIndex(oracle, rateIndex);
        Types.RateConvention convention = RateIndexLib.getConvention(rateIndex, oracle);
        (, , , bool capBinds, , , ) =
            BucketBoundsLib.poolBounds(buckets, market, rateIndex, freshIndex, convention, market.pool.totalCollateral);
        return capBinds;
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  LP withdrawal
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice Reciprocal of the FLOOR on the co-LP leak a PERMISSIONLESS adapter exit may forfeit,
    ///         as a fraction of the amount withdrawn (1 ppm); the caller raises it through
    ///         `leakToleranceWad`. `leak/amount` is dimensionless: the floor bounds the share-rounding
    ///         excess at ~1 raw-share value per call on a pool seasoned to ~1 unit per raw share, and
    ///         binds at 1 ppm against the economic slack the burn transacts at (a burn below the
    ///         reported mark, the withheld settlement reserve, floor pricing; the dust-bucket bracket
    ///         is left out, see BucketBoundsLib.DUST_BUCKET_DIVISOR). Pinned by
    ///         MarketAdapterForceDeallocateLeakBoundary.
    uint256 internal constant MAX_WITHDRAW_ROUNDING_LEAK_DENOM = 1_000_000;

    /// @notice Dust band above `entryPrice`, as a fraction of it (1e8 => 0.01 ppm), inside which the
    ///         profit-vest cap does not close the permissionless exit. A maintenance withdrawal's
    ///         rounding nudges the price a few wei above the anchor; a strict `price > entryPrice`
    ///         would slam the escape hatch shut over that dust, while the burn itself stays capped
    ///         at `entryPrice` so an in-band exit forfeits at most the band. An oracle-driven vested
    ///         gain sits orders of magnitude above it and still blocks.
    uint256 internal constant VEST_DUST_TOLERANCE_DENOM = 1e8;

    /// @notice Dust tolerance (WAD share price) for the accrued-over-fair liquidation-gap signal:
    ///         filters wei-level rounding between the two legs without missing any economically
    ///         meaningful buyer-side recovery.
    uint256 internal constant LIQ_GAP_TOLERANCE = 1e9;

    struct WithdrawResult {
        uint256 amount; // tokens paid out
        uint256 sharesRedeemed;
        uint256 sharePrice; // the price the burn transacted at, after the profit-vest cap
        bool capApplied;
        uint256 positionValue; // the LP's remaining shares at the same fold's reported-mark bound (see _positionValue)
    }

    /// @notice Burns `amount` worth of `lpPos`'s shares at the pool burn price and reports what
    ///         remains — ONE occupied-book valuation for the price, the forced-exit guards and the
    ///         post-withdraw value. The single burn implementation behind SwapCore.withdrawCollateral
    ///         and withdrawCollateralWithValuation; the caller has checked the market exists, the
    ///         sender is authorized and no expired-unsettled swap sits at the queue head (E415), and
    ///         performs the token transfer and event afterwards.
    /// @dev `permissionless` runs the adapter's forced-exit policy on the same valuation (a third
    ///      party must not be able to crystallize a discount the vault did not choose):
    ///      - E420 while the profit-vest cap binds beyond the dust band (the un-vested surplus
    ///        would be left to co-LPs);
    ///      - E421 while a buyer-side cap binds anywhere, or the accrued-only leg prices above the
    ///        fair leg — a currently-executable liquidation would lift the pool above the burn;
    ///      - E422 after the burn when `amount` plus the retained claim falls short of the claim
    ///        destroyed by more than `leakToleranceWad` of `amount`, floored at
    ///        1 / MAX_WITHDRAW_ROUNDING_LEAK_DENOM. Both marks value the position at the mark it is
    ///        REPORTED at — the fold's burn basis plus the spread the exact netted mark can sit
    ///        above it (BurnQuote.spread) plus the pro-rata claim on the withheld settlement
    ///        reserve — so a bracketed or margined burn, the reserve and floor pricing all surface
    ///        as a shortfall instead of cancelling on both sides. The dust-bucket discount is the
    ///        one slack left out (BucketBoundsLib.DUST_BUCKET_DIVISOR bounds it). Sole-LP pools are
    ///        exempt: nothing leaves the position.
    ///      `leakToleranceWad` is what the caller lets the forced exit hand its co-LPs, as a WAD
    ///      fraction of `amount`: the vault adapter passes the vault's forceDeallocatePenalty. The
    ///      forcer pays that penalty into the vault, but VaultV2 books it only as interest, at up to
    ///      the vault's maxRate and shared with its fee recipient and later depositors, while the
    ///      forfeit lowers realAssets() at once. Remaining depositors are repaid over time and only
    ///      at a nonzero maxRate; at a maxRate of zero the forfeit is a permanent loss. A caller only
    ///      ever loosens the guard on its own position.
    ///      `positionValue` is the remaining shares at the fold's reported-mark bound (_positionValue)
    ///      on the post-burn totals, plus the position's share of the dust-bucket width the leak
    ///      check leaves out. It never sits below what getVirtualSharePrice(Conservative) reports for
    ///      the same shares: equal within the netting margin on a netted book, up to the bracket
    ///      width above it on a bracketed one. The vault adapter books it as the allocation its caps are checked against,
    ///      which is why it must not under-state the mark.
    function withdraw(
        Types.Market storage market,
        mapping(uint256 => Types.Bucket) storage buckets,
        RateIndexLib.RateIndex storage rateIndex,
        Types.VestingReserve storage vesting,
        Types.LpPosition storage lpPos,
        Types.UtilAccumulator storage acc,
        uint256 utilAvgWindow,
        uint256 amount,
        uint256 minCollateralOut,
        uint256 maxSharesToRedeem,
        bool permissionless,
        uint256 leakToleranceWad
    ) public returns (WithdrawResult memory r) {
        if (amount == 0) revert Errors.E400();
        // 1-block vesting: no same-block deposit + withdraw (flash-loan protection).
        if (lpPos.lastDepositBlock == block.number) revert Errors.E413();
        Types.Pool storage pool = market.pool;
        if (pool.totalShares == 0) revert Errors.E407();

        // The index refresh a non-idle pool's pricing depends on happens in the CALLER
        // (SwapCore._withdraw), which pokes pokeable oracles as it updates — something a library
        // cannot do, having no way to reach updateMarketRateIndex. Idle pools (lockedCollateral == 0
        // ⟹ no active swaps ⟹ empty buckets) price oracle-free at totalCollateral / totalShares and
        // are refreshed by neither. Any new caller of this function owes the same refresh.
        BurnQuote memory q = _burnQuote(market, buckets, rateIndex, vesting);

        uint256 heldBefore;
        if (permissionless) {
            _requireForcedExitOpen(q, lpPos, pool);
            heldBefore = Math.mulDiv(lpPos.shares, q.burnPrice, WAD)
                + Math.mulDiv(lpPos.shares, q.spread, pool.totalShares)
                + _vestingClaim(lpPos.shares, vesting, pool.totalShares);
        }

        // Profit-vest cap: while the window is active, burn at min(sharePrice, entryPrice). One-
        // directional (below-anchor exits take the full loss) and uniform across the position.
        r.sharePrice = q.burnPrice;
        if (block.timestamp < lpPos.vestEndTimestamp && r.sharePrice > lpPos.entryPrice) {
            r.sharePrice = lpPos.entryPrice;
            r.capApplied = true;
        }

        // Any amount >= the full position value is a full withdrawal (floor rounding leaves dust to
        // the pool); a smaller amount is exact, with ceil rounding on the shares burned.
        uint256 fullValue = Math.mulDiv(lpPos.shares, r.sharePrice, WAD);
        if (amount >= fullValue) {
            r.sharesRedeemed = lpPos.shares;
            r.amount = fullValue;
        } else {
            r.sharesRedeemed = Math.mulDiv(amount, WAD, r.sharePrice, Math.Rounding.Ceil);
            r.amount = amount;
        }

        // Last-LP guard: totalShares must not reach 0 while lockedCollateral > 0 (retain 1 share);
        // on an idle pool a capped full exit (E417) or an undripped reserve (E419) would orphan
        // value with no shares to own it, otherwise sweep the rounding dust.
        if (pool.totalShares == r.sharesRedeemed) {
            if (pool.lockedCollateral > 0) {
                if (r.sharesRedeemed == 1) revert Errors.E416();
                r.sharesRedeemed -= 1;
                r.amount = Math.mulDiv(r.sharesRedeemed, r.sharePrice, WAD);
            } else if (r.capApplied) {
                revert Errors.E417();
            } else if (vesting.amount > 0 && block.timestamp < vesting.dripEnd) {
                revert Errors.E419();
            } else {
                r.amount = pool.totalCollateral;
            }
        }

        if (r.sharesRedeemed == 0) revert Errors.E400();
        // Share-burn slippage (amount-mode dual of minCollateralOut); checked after the last-LP
        // guard, which can only lower the burn.
        if (maxSharesToRedeem != 0 && r.sharesRedeemed > maxSharesToRedeem) revert Errors.E418();
        if (minCollateralOut > 0 && r.amount < minCollateralOut) revert Errors.E412();
        // Withheld vesting is not carved out of capacity: every burn is priced net of it, so LPs in
        // aggregate can never pull more than NAV − outstanding.
        if (r.amount > pool.totalCollateral - pool.lockedCollateral) revert Errors.E405();

        // Fold the pre-withdrawal total into the utilization EMA before it shrinks, then ratchet
        // the EMA DOWN to the post-withdrawal pool so a withdraw→redeposit cycle cannot re-enter
        // fresh liquidity as already seasoned (contracts/CLAUDE.md gotcha 15).
        Utils.accrueUtilAvg(acc, pool.totalCollateral, utilAvgWindow);
        lpPos.shares -= r.sharesRedeemed;
        pool.totalShares -= r.sharesRedeemed;
        pool.totalCollateral -= r.amount;
        if (acc.avgTotalCollateral > pool.totalCollateral) {
            acc.avgTotalCollateral = pool.totalCollateral;
        }

        uint256 remaining =
            _positionValue(pool.totalCollateral, pool.totalShares, lpPos.shares, q.pnlLower, q.spread, vesting);
        // Sole-LP pools are exempt: whatever stays behind returns to the position's own shares.
        if (permissionless && pool.totalShares != lpPos.shares) {
            // Already re-based on the post-burn totals: the burned shares took only the burn basis
            // out, so their slice of the spread now sits with every remaining share.
            uint256 heldAfter = remaining + _vestingClaim(lpPos.shares, vesting, pool.totalShares);
            if (heldBefore > r.amount + heldAfter) {
                uint256 leak = heldBefore - r.amount - heldAfter;
                if (leakToleranceWad < WAD / MAX_WITHDRAW_ROUNDING_LEAK_DENOM) {
                    leakToleranceWad = WAD / MAX_WITHDRAW_ROUNDING_LEAK_DENOM;
                }
                if (leak > Math.mulDiv(r.amount, leakToleranceWad, WAD)) revert Errors.E422();
            }
        }
        // The reported value adds the dust width the leak check leaves out: the mark can sit that
        // far above the basis too. Dust means active buckets, so the last-LP guard kept a share.
        r.positionValue = remaining;
        if (q.dustWidth != 0) r.positionValue += Math.mulDiv(lpPos.shares, q.dustWidth, pool.totalShares);
    }

    /// @dev The forced-exit guards that run BEFORE the burn, on the fold that prices it.
    function _requireForcedExitOpen(
        BurnQuote memory q,
        Types.LpPosition storage lpPos,
        Types.Pool storage pool
    ) private view {
        if (block.timestamp < lpPos.vestEndTimestamp) {
            uint256 entry = lpPos.entryPrice;
            uint256 band = entry / VEST_DUST_TOLERANCE_DENOM;
            if (band == 0) band = 1;
            if (q.burnPrice > entry + band) revert Errors.E420();
        }
        // (1) A buyer-side cap binds: not maskable by a co-member's opposite projection. (2) The
        // accrued-only leg certainly above the fair leg — its LOWER bound clearing the fair leg's
        // UPPER: defense in depth for a mispriced projection with no executable liquidation. The
        // fold yields brackets, not exact marks, and the fair bracket is the wider one, so comparing
        // the two lowers would close the exit on any dispersed book. Directional — the pool-side
        // over-mark (accrued < fair) is a NAV concern, not a forced-exit risk. Idle pools price both
        // legs at book value; the vesting deduction shifts both prices alike (its floor clamp could
        // only hide a gap) and is left out.
        if (q.capBinds) revert Errors.E421();
        if (pool.lockedCollateral != 0) {
            uint256 totalShares = pool.totalShares;
            uint256 accruedPrice =
                BucketBoundsLib._computeSharePrice(pool.totalCollateral, totalShares, q.accruedLower, 0);
            uint256 fairPrice = BucketBoundsLib._computeSharePrice(pool.totalCollateral, totalShares, q.fairUpper, 0);
            if (accruedPrice > fairPrice + LIQ_GAP_TOLERANCE) revert Errors.E421();
        }
    }

    /// @dev A position's pro-rata claim on the still-withheld settlement reserve. The reserve's
    ///      tokens already sit in pool.totalCollateral and drip into the share price on a fixed
    ///      schedule that a position staying put collects in full, so a burn destroys it. Mirrors
    ///      deductVesting's per-share rounding; counted even at the MIN_SHARE_PRICE floor, where
    ///      the deduction was clamped and the claim IS the position's value.
    function _vestingClaim(
        uint256 shares,
        Types.VestingReserve storage vesting,
        uint256 totalShares
    ) private view returns (uint256) {
        if (shares == 0 || totalShares == 0) return 0;
        uint256 outstanding = PoolInternalsLib.vestingOutstanding(vesting);
        if (outstanding == 0) return 0;
        return Math.mulDiv(shares, Math.mulDiv(outstanding, WAD, totalShares), WAD);
    }

    /// @dev `shares` at the fold's reported-mark bound in a pool holding `totalCollateral` /
    ///      `totalShares`: the deducted burn price re-based on the fold's PnL (the burn or mint that
    ///      moved the totals left the buckets untouched, so the PnL still holds) plus the shares'
    ///      slice of `spread` (PnL units, pool-wide), the caller's bound on how far the reported mark
    ///      can sit above that basis. Basis + spread is the formal upper endpoint on a bracketed
    ///      bucket but only the un-margined netted point on a netted one (BucketBoundsLib.poolBounds),
    ///      so the result bounds getVirtualSharePrice(Conservative) for the same shares, not the
    ///      fold's upper endpoint.
    function _positionValue(
        uint256 totalCollateral,
        uint256 totalShares,
        uint256 shares,
        int256 pnlLower,
        uint256 spread,
        Types.VestingReserve storage vesting
    ) private view returns (uint256) {
        if (shares == 0) return 0;
        uint256 price = deductVesting(
            BucketBoundsLib._computeSharePrice(totalCollateral, totalShares, pnlLower, 0), vesting, totalShares
        );
        return Math.mulDiv(shares, price, WAD) + Math.mulDiv(shares, spread, totalShares);
    }

    /// @notice True iff the first still-unsettled swap at/after the queue pointer has expired (or the
    ///         bounded scan is exhausted without proving safety). SwapCore keeps the E415 revert so it
    ///         stays in that contract's ABI. Skips deleted (zero) and settled entries, bounded to
    ///         Utils.MAX_POINTER_ADVANCE iterations.
    function hasExpiredUnsettledAtHead(
        bytes32[] storage queue,
        uint256 ptr,
        mapping(bytes32 => Types.SwapPosition) storage swapPositions,
        uint256 swapTerm
    ) public view returns (bool) {
        uint256 len = queue.length;
        uint256 scanned = 0;
        while (ptr < len && scanned < Utils.MAX_POINTER_ADVANCE) {
            bytes32 sid = queue[ptr];
            if (sid == bytes32(0) || swapPositions[sid].settled) {
                ptr++;
                scanned++;
                continue;
            }
            // First unsettled entry: block iff it has already expired.
            return swapPositions[sid].entryTimestamp + swapTerm <= block.timestamp;
        }
        // Reached the queue end with nothing unsettled ⇒ safe; scan bound hit ⇒ block conservatively.
        return ptr < len;
    }

    /// @notice Buyer-side value of an unsettled swap as if it were settled this block.
    /// @dev Live, early-exitable swaps are valued by which outcome is executable this block:
    ///        - Pool liquidatable (accrued pool-side obligation >= poolBacking - liquidatorReward):
    ///          the buyer payout `liquidateSwap` would realize — collateral + bounty +
    ///          (poolBacking - liquidatorReward). Anyone can fire it this block, so this, not the
    ///          voluntary early-exit quote, bounds what the buyer can realize.
    ///        - Buyer liquidatable: 0 (liquidator takes the bounty, pool absorbs the collateral).
    ///          The value therefore steps down by about the bounty in the block the threshold is
    ///          crossed. That is deliberate: until then the bounty is still recoverable (at expiry,
    ///          or by early exit where enabled), so writing it down earlier would under-mark the
    ///          position and let a deposit priced on this value mint below what existing holders
    ///          can realize.
    ///        - Neither liquidatable: the more conservative of
    ///            (1) the accrued mark-to-market, and
    ///            (2) the closeout value (see `getBuyerCloseoutValue`): what an immediate
    ///                `exitSwapEarly` would return before the early-exit fee (and, on an
    ///                earlyExitGainCapped market, before the payout cap), since holding to expiry
    ///                pays neither.
    ///          The accrued-only value (1) ignores the still-locked remaining term, so after an
    ///          adverse base-rate move it can report close to full collateral even though a
    ///          voluntary early exit — the only realization route while nothing is liquidatable —
    ///          would return far less. Taking the min marks NAV to that closeout.
    ///      Applying the min ONLY while neither side is liquidatable is load-bearing: once the pool
    ///      is liquidatable the closeout can quote below the accrued value while the higher
    ///      liquidation payout is already claimable by anyone, so the min would report below what is
    ///      realizable and let a vault pricing deposit shares on it mint against collateral already
    ///      owed to existing shareholders.
    ///      The closeout leg is skipped where no early-exit route exists or applies:
    ///      expired swaps (settle on the expiry index, not early-exit math) and markets with
    ///      `earlyExitAllowed == false`. It DOES apply to same-block (just-opened) positions:
    ///      their accrued MtM is zero so the accrued value is full collateral + bounty, but an
    ///      immediate closeout already owes the whole remaining-term obligation — so the markdown
    ///      must not wait a block (getBuyerCloseoutValue handles the zero-elapsed division).
    ///      A stale base-rate oracle makes the closeout leg revert (E611) rather than
    ///      silently fall back to the overstated accrued value — now including the entry block.
    ///
    ///      Relies on getSwapNetAmount already capping netAmount at the relevant side's collateral,
    ///      and on its accrued basis matching isSwapLiquidatable's (same _calculateAccruedPayments,
    ///      same fresh index) so `netAmount >= poolBacking - liquidatorReward` is exactly the pool-side
    ///      liquidation trigger. If either the cap or that trigger is refactored, update this function:
    ///      a silent divergence would misclassify which outcome is executable and misprice NAV.
    ///
    ///      Convention note: both the accrued leg (1) and the closeout leg (2) accrue the fixed
    ///      leg on the compounded curve on the Cumulative BUY_FIXED side (see _calculateAccruedPayments;
    ///      calculateEarlyExitSettlement applies the same correction and derives the remaining
    ///      fixed leg as the residual so the full-term payoff is preserved). The closeout floor
    ///      still dominates when a remaining-term move is adverse, since it also carries the
    ///      remaining leg.
    ///      Reaches getSwapNetAmount and the closeout's oracle/early-exit helpers via Utils (all
    ///      public); SwapCore delegatecalls this directly.
    /// @param swapId The swap identifier
    /// @return buyerValue Amount the buyer would receive at settlement
    function getBuyerSettlementValue(
        bytes32 swapId,
        mapping(bytes32 => Types.SwapPosition) storage swapPositions,
        mapping(bytes32 => Types.Market) storage markets,
        RateIndexLib.RateIndex storage rateIndex,
        mapping(bytes32 => bool) storage earlyExitGainCapped
    ) public view returns (uint256 buyerValue) {
        Types.SwapPosition storage swap = swapPositions[swapId];
        if (swap.entryTimestamp == 0) revert Errors.E500();
        if (swap.settled) revert Errors.E501();

        Types.Market storage market = markets[swap.marketId];
        if (!market.exists) revert Errors.E300();

        (uint256 netAmount, uint8 netRecipient) = Utils.getSwapNetAmount(swapId, swapPositions, markets, rateIndex);

        uint256 totalBuyerValue = swap.collateralBalance + swap.liquidationBounty;
        bool expired = block.timestamp >= swap.entryTimestamp + market.swapTerm;

        // Set when a live swap can already be liquidated this block. There the involuntary
        // liquidation payout, not the voluntary early-exit closeout, is the value realizable
        // for the buyer, so the closeout min below is skipped.
        bool liquidatable = false;

        if (netRecipient == 1) {
            // Pool owes buyer. netAmount already capped at poolCollateralBacking.
            if (expired) {
                // Post-expiry: no liquidator can fire, buyer receives full pool-side payment.
                buyerValue = totalBuyerValue + netAmount;
            } else {
                // Live: pool-side liquidator would claim poolBacking * liquidationIncentive
                // before the buyer is paid. Conservative cap.
                uint256 maxPoolRecovery =
                    swap.poolCollateralBacking - (swap.poolCollateralBacking * market.liquidationIncentive) / WAD;
                // netAmount >= maxPoolRecovery is the pool-side liquidation trigger (see the
                // precondition note). When it holds, the capped value equals the buyer's realized
                // liquidateSwap payout — collateral + bounty + (poolBacking - liquidatorReward) — so
                // report that and skip the closeout min below.
                liquidatable = netAmount >= maxPoolRecovery;
                buyerValue = totalBuyerValue + (netAmount > maxPoolRecovery ? maxPoolRecovery : netAmount);
            }
        } else {
            // Buyer owes (or wash). netAmount already capped at collateralBalance.
            if (expired || netAmount < swap.collateralBalance) {
                // Post-expiry: bounty always returned, even if buyer fully wiped.
                // Live + not at liquidation threshold: same formula.
                buyerValue = totalBuyerValue - netAmount;
            }
            // else: live + buyer-liquidatable. Liquidator claims bounty, pool
            // absorbs collateral. Both unrecoverable, buyerValue = 0.
        }

        // Live, early-exitable swaps: mark NAV down to the closeout value (getBuyerCloseoutValue)
        // when that is lower than the accrued value above. This is what makes NAV reflect an
        // adverse remaining-term base-rate move that the accrued MtM is blind to.
        // Applies from the entry block onward: a same-block position accrues no MtM yet, so the
        // accrued value is full collateral + bounty, while the closeout already carries the whole
        // remaining-term fee/rate obligation — leaving the markdown off for one block would let a
        // vault pricing shares on this value quote an entry-block redemption above the value every
        // later block reports (getBuyerCloseoutValue handles swapDuration == 0). Skipped for
        // expired / non-early-exit swaps, where no early-exit route exists (see the function-level
        // note). Also skipped when buyerValue is already 0 (live + buyer-liquidatable): the closeout
        // payout is unsigned so the min cannot go below 0, yet getBuyerCloseoutValue would still
        // read the base oracle and revert E611 if stale — needlessly bricking realAssets() (which
        // sums every swap) for a position already conservatively valued at zero.
        // And skipped once the pool is liquidatable (see the function-level note): the executable
        // liquidation payout already set above, not the lower closeout, is what the buyer realizes.
        if (buyerValue > 0 && !expired && !liquidatable && market.earlyExitAllowed) {
            uint256 closeoutValue = getBuyerCloseoutValue(swap, market, rateIndex, earlyExitGainCapped);
            if (closeoutValue < buyerValue) {
                buyerValue = closeoutValue;
            }
        }
    }

    /// @notice Read-only closeout value of a live swap this block: the early-exit payout before the
    ///         early-exit fee and the earlyExitGainCapped payout cap.
    /// @dev Runs the `isEarlyExit` branch of `settleSwap`'s math without mutating swap, bucket,
    ///      pool, escrow, or payout state:
    ///        1. derives the current floating rate from a fresh reference index — the
    ///           view-safe equivalent of the `rateIndex.update()` settlement performs;
    ///        2. reads the remaining-tenor base rate (reverts E611 if the oracle is stale —
    ///           NAV must not fall back to an overstated accrued value);
    ///        3. runs the same `calculateEarlyExitSettlement` math, including adverse
    ///           remaining-term payments, then backs out the fee (or capped-market retained net);
    ///        4. converts the obligation into the payout exactly as `settleSwap` does —
    ///           collateral net of any payment (capped at posted margin), or plus any pool-side
    ///           receipt (capped at pool backing), always plus the bounty.
    ///      Maturity settlement charges neither the fee nor the cap, so including either would step
    ///      NAV up at expiry. The value therefore exceeds the `buyerCollateralReleased` an immediate
    ///      `exitSwapEarly` would produce by what the pool retains on that exit (before caps): an
    ///      allocator early exit realizes below the mark. At the entry block itself (`swapDuration == 0`) no exit
    ///      is executable — `exitSwapEarly` reverts E506 — so the value is the one-block-forward
    ///      closeout: the floating-rate derivation (which divides by elapsed time) is skipped and
    ///      the closeout is valued from the full-term remaining leg, marking a freshly-opened
    ///      position down rather than leaving it at full collateral + bounty. Caller must ensure
    ///      the swap is live (not expired).
    function getBuyerCloseoutValue(
        Types.SwapPosition storage swap,
        Types.Market storage market,
        RateIndexLib.RateIndex storage rateIndex,
        mapping(bytes32 => bool) storage earlyExitGainCapped
    ) internal view returns (uint256 buyerValue) {
        uint256 swapDuration = block.timestamp - swap.entryTimestamp;
        uint256 remainingTenor = market.swapTerm - swapDuration;

        // Remaining-tenor base rate (projected fixed-leg rate). Reverts E611 if stale.
        int256 projectedRate = Utils.getBaseRateOracle(market.baseSwapRateOracle, remainingTenor);

        // Current floating rate from a fresh reference index — view-safe equivalent of the
        // rateIndex.update() that _settleSwaps runs on the early-exit path. The same fresh index and
        // convention feed calculateEarlyExitSettlement's Cumulative cross-term, so the closeout value
        // stays identical to what an immediate exitSwapEarly would settle this block.
        uint256 freshIndex = Utils.getFreshIndex(market.referenceRateOracle, rateIndex);
        Types.RateConvention convention = RateIndexLib.getConvention(rateIndex, market.referenceRateOracle);
        // At swapDuration == 0 (same-block entry) the derivation divides elapsed into the index
        // ratio and would revert. The rate it produces only feeds the accrued leg, which is itself
        // zero over zero elapsed, so leave it at 0: the closeout is then driven entirely by the
        // full-term remaining leg (projectedRate) and the early-exit fee — the correct entry-block
        // markdown. freshIndex is still passed on for the cross-term, which is ~0 here anyway.
        int256 currentFloatingRate;
        if (swapDuration != 0) {
            currentFloatingRate = SwapFormulas.deriveRateFromIndex(
                swap.entryFloatingIndex,
                freshIndex,
                swapDuration,
                convention
            );
        }

        (uint256 netObligation, bool buyerOwes, uint256 earlyExitFee) = Utils.calculateEarlyExitSettlement(
            market,
            swap,
            swapDuration,
            currentFloatingRate,
            projectedRate,
            freshIndex,
            convention,
            earlyExitGainCapped
        );

        // Value the closeout without the early-exit fee (or, on a capped market with the buyer owed,
        // the retained net, which calculateEarlyExitSettlement reports in the same slot). Maturity
        // settlement charges neither, so a fee-bearing mark would step up at expiry, a jump a vault
        // deposit could be timed around. Restored before the caps below, as settlement applies them.
        netObligation = buyerOwes ? netObligation - earlyExitFee : netObligation + earlyExitFee;

        uint256 collateralAndBounty = swap.collateralBalance + swap.liquidationBounty;
        if (buyerOwes) {
            // Buyer payout, mirroring settleSwap's release logic.
            uint256 paid = netObligation > swap.collateralBalance ? swap.collateralBalance : netObligation;
            buyerValue = collateralAndBounty - paid;
        } else {
            // Buyer owed. Backing-capped, as settlement pays.
            uint256 received =
                netObligation > swap.poolCollateralBacking ? swap.poolCollateralBacking : netObligation;
            buyerValue = collateralAndBounty + received;
        }
    }

    // ============ Buy rate limit (Types.BuyRateLimit) ============

    /// @dev Mirrored in SwapEvents so they appear in the SwapCore ABI.
    event BuyRateLimitSet(bytes32 indexed marketId, uint64 maxWad);
    event BuyRateLimitQueued(bytes32 indexed marketId, uint64 maxWad, uint64 eta);

    /// @notice Market-owner setter behind SwapCore.setBuyRateLimit. Tightening (a lower nonzero
    ///         fraction, or enabling) applies at once and cancels any queued loosening; loosening
    ///         (a higher fraction, or 0 = disabled) is queued for BUY_RATE_LOOSEN_DELAY. Re-setting the
    ///         live value is how an owner cancels a queued loosening. Enabling starts from a full
    ///         budget: buys made while disabled are not counted.
    function setBuyRateLimit(Types.BuyRateLimit storage l, bytes32 marketId, uint64 maxWad) public {
        if (maxWad > WAD) revert Errors.E732();
        uint64 live = _activateBuyRateLimit(l, marketId);
        if (live != 0 && (maxWad == 0 || maxWad > live)) {
            uint64 eta = uint64(block.timestamp + SwapFormulas.BUY_RATE_LOOSEN_DELAY);
            l.pendingMaxWad = maxWad;
            l.pendingEta = eta;
            emit BuyRateLimitQueued(marketId, maxWad, eta);
        } else {
            l.maxWad = maxWad;
            l.pendingMaxWad = 0;
            l.pendingEta = 0;
            emit BuyRateLimitSet(marketId, maxWad);
        }
    }

    /// @notice Charges a buy's locked LP collateral against the market's buy-rate budget; E423 if it
    ///         doesn't fit. No-op while disabled.
    /// @dev The budget is sized off the seasoned min(EMA, spot) totalCollateral, projected read-only
    ///      from `acc` — the same JIT-resistant basis the utilization fee prices on, so a deposit made
    ///      just before a buy (supplyCollateral accrues on the pre-deposit total) can't raise it.
    function consumeBuyRateLimit(
        Types.BuyRateLimit storage l,
        Types.UtilAccumulator storage acc,
        bytes32 marketId,
        uint256 totalCollateral,
        uint256 utilAvgWindow,
        uint256 amount
    ) public {
        uint256 maxWad = _activateBuyRateLimit(l, marketId);
        if (maxWad == 0) return;
        uint256 avg = SwapFormulas.projectUtilAvg(
            acc.avgTotalCollateral, acc.lastUpdate, totalCollateral, utilAvgWindow, block.timestamp
        );
        (uint256 budget, uint256 used) = SwapFormulas.buyRateBudget(
            l.used, l.lastUpdate, avg < totalCollateral ? avg : totalCollateral, maxWad, block.timestamp
        );
        used += amount;
        if (used > budget) revert Errors.E423();
        l.used = used;
        l.lastUpdate = uint64(block.timestamp);
    }

    /// @dev Promotes a matured queued loosening into maxWad (emitting BuyRateLimitSet, so indexers never
    ///      have to schedule the eta) and returns the live limit.
    function _activateBuyRateLimit(Types.BuyRateLimit storage l, bytes32 marketId) private returns (uint64) {
        uint64 eta = l.pendingEta;
        if (eta == 0 || block.timestamp < eta) return l.maxWad;
        uint64 live = l.pendingMaxWad;
        l.maxWad = live;
        l.pendingMaxWad = 0;
        l.pendingEta = 0;
        emit BuyRateLimitSet(marketId, live);
        return live;
    }
}
