// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { Types } from "../interfaces/Types.sol";
import { IRateOracle, ITenorRateOracle, ICumulativeRateOracle, ICompoundedTenorQuote, ISharedRingBaseRate } from "../interfaces/External.sol";
import { SwapFormulas } from "./SwapFormulas.sol";
import { Errors } from "./Errors.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { RateIndexLib } from "./RateIndexLib.sol";
import { OraclePokeLib } from "./OraclePokeLib.sol";
import { PoolInternalsLib } from "./PoolInternalsLib.sol";

/// @dev Minimal self-call surface for the expired-swap view fallback in `getSwapNetAmount`.
///      Declared locally (rather than importing the full `ISwapCore`) to avoid colliding with
///      the ad-hoc `ISwapCore` interfaces declared in Views.sol and mocks that also pull in Utils.
interface IFreshIndexProvider {
    function getFreshIndex(bytes32 marketId) external view returns (uint256);
}
// import "hardhat/console.sol";

/**
 * @title Utils
 * @notice Library for market operations, position management, settlement, and liquidation
 * @dev All internal math uses WAD (1e18) precision for consistency across token decimals
 */
library Utils {
    using SafeERC20 for IERC20;

    // ============ Constants ============

    uint256 internal constant WAD = 1e18; // Standard WAD precision for all internal math
    uint256 internal constant MIN_SHARE_PRICE = 1e12; // Minimum share price to prevent overflow/precision issues

    /// @notice FLOORS bucketInterval at swapTerm / MAX_ACTIVE_WINDOWS to cap the O(occupied sub-bucket)
    /// mint/burn valuation scan and keep a worst-case LP withdraw includable in a single transaction.
    /// floor(swapTerm/bucketInterval) full interval-spans ⇒ at most MAX_ACTIVE_WINDOWS+1 active windows,
    /// and total occupied sub-buckets at (MAX_ACTIVE_WINDOWS+1) * NUM_RATE_BANDS = 7×9 = 63. The ladder
    /// is uniform across conventions (see rateBandIndex), so every convention shares this one ceiling:
    /// Cumulative bars negative fixed legs (E512) but reaches the low cap via sub-1.5% base rates, and
    /// every convention reaches the full top of the ladder.
    ///
    /// Sizing is against EIP-7825's 16,777,216 per-TRANSACTION gas cap (the binding limit post-Fusaka;
    /// block limits are larger), measured in ISOLATED execution: a withdraw transaction starts with an
    /// empty EIP-2929 access set, so every bucket slot the scan reads is COLD (2100 gas). Warm-state
    /// measurements (setup and scan in one execution context) understate the on-chain cost by ~25% and
    /// must not be used for sizing. The CI-gated budgets and current measured numbers live in
    /// MaxOccupancyGasBudget (Cumulative) and SpotOccupancyGasBudget (both Spot conventions — the
    /// SpotCompound book is the book-wide worst case since its exp/ln leg is the most expensive per
    /// bucket) — CI enforces them under --gas-report, which executes isolated.
    ///
    /// Reaching worst-case occupancy costs an attacker one gate-failing swap per sub-bucket spread over
    /// a full term, EACH bucket posting > totalCollateral/1e6 of real collateral — the dust-bucket
    /// short-circuit (BucketBoundsLib.DUST_BUCKET_DIVISOR) prices economically-negligible buckets at
    /// their own aggregate-collateral bracket for ~2 SLOADs each, so minimum-collateral spam cannot
    /// inflate the scan. Affects ONLY LP supply/withdraw (buys, liquidations and settlement are
    /// per-swap). The ceiling rests on E415: occupancy clears only when a bucket's last swap leaves,
    /// never on the passage of time, so only the gate keeps expired cohorts out of the scan — readers
    /// outside it do not inherit the bound. Within-bucket
    /// entry-index/time variance carries no accuracy requirement at any width — it is covered by
    /// SwapFormulas.nettingMargin + the varB convexity correction (see lp-withdraw-tax-findings.md) —
    /// so this constant is purely a gas ceiling.
    uint256 internal constant MAX_ACTIVE_WINDOWS = 6; // 7 active windows × 9 bands = 63 sub-bucket ceiling

    /// @notice Maximum leverage multiplier (WAD). Bounds the collateral thinness a buyer takes on.
    uint256 internal constant MAX_LEVERAGE = 12e18;

    /// @notice Entry-rate bands per time bucket. Cohorting by (time window, rate band) rather than
    /// time alone keeps each sub-bucket's entry-rate spread bounded, which tightens the per-member
    /// value boxes BucketBoundsLib reads (min/max lpRate). Correctness of share-mutating NAV does
    /// NOT rest on the banding: mints/burns price at BucketBoundsLib's conservative [lower, upper]
    /// bounds, which contain the exact per-swap-clamped PnL for ANY within-bucket rate spread
    /// (verified by the BucketBounds containment fuzz) — the bands only narrow the bound's spread,
    /// they do not gate its soundness. Interior bands have bounded rate width; the two open end caps
    /// (≤ 0, and the high cap) do not, and there the aggregate-collateral intersection keeps the bound
    /// finite — see rateBandIndex and the BucketRateBands / BucketBounds regressions.
    /// The ladder and id space are uniform across conventions (see rateBandIndex).
    uint256 internal constant NUM_RATE_BANDS = 9; // geometric ladder (ρ≈1.52) over (1.5,28]% in 7 narrow bands, + low cap ≤1.5% + high cap >28% (see rateBandIndex)

    /// @notice Upper bound on numBuckets (E703). Bounds the O(occupied buckets) mint/burn valuation
    /// scan (poolBounds prices every active bucket in one fused pass), so the block-gas headroom is
    /// linear in this cap. Since market creation is permissionless, an attacker picks numBuckets AND
    /// per-bucket heterogeneity; this ceiling (with the hoisted bounded-cost per-bucket enumeration —
    /// see BucketBoundsLib.MAX_CORNERS) keeps supplyCollateral / withdrawCollateral well under a block
    /// even for a fully heterogeneous book. Active buckets are further bounded by the E729 window
    /// ceiling (MAX_ACTIVE_WINDOWS).
    uint256 internal constant MAX_NUM_BUCKETS = 181;

    /// @notice Base key for occupancy bitmap words in the buckets mapping: word w lives at
    /// OCCUPANCY_KEY_BASE + w and stores a 256-bit set of non-empty sub-bucket ids in its lpNotional
    /// field (so valuation loops iterate occupied sub-buckets, not empties). Real sub-bucket ids are
    /// < numBuckets * NUM_RATE_BANDS <= MAX_NUM_BUCKETS * NUM_RATE_BANDS, far below 2^128, so the
    /// reserved words never collide with a real bucket.
    uint256 internal constant OCCUPANCY_KEY_BASE = 1 << 128;

    /// @notice Upper bound on swapTerm. Must stay below 2^31 seconds so the E705 check's
    /// uint32 sum `swapTerm + bucketInterval` cannot overflow (bucketInterval <= swapTerm).
    uint256 internal constant MAX_SWAP_TERM = 10 * 365 days;

    // ============ Precision Helpers ============

    /**
     * @notice Converts token amount to WAD precision for internal calculations
     * @param amount Token amount in its native decimals
     * @param decimals Token's decimal places
     * @return Amount in WAD precision (18 decimals)
     */
    function toWad(uint256 amount, uint8 decimals) internal pure returns (uint256) {
        if (decimals == 18) return amount;
        if (decimals > 18) return amount / (10 ** (decimals - 18));
        return amount * (10 ** (18 - decimals));
    }

    /**
     * @notice Normalizes a signed value to WAD (18 decimals) from a given decimal precision
     * @dev Precondition: decimals != 95. There the scale factor 10**77 fits uint256 but exceeds
     *      int256 max, so the cast wraps negative and the result comes back sign-flipped with no
     *      revert (96+ panics on the exponentiation instead). Bounded paths enforce decimals <= 27
     *      via tryNormalizeRateInBounds; the direct callers read decimals() from the market's own
     *      oracles, which can already misreport the rate itself.
     * @param value The signed value to normalize
     * @param decimals The current decimal precision of the value
     * @return The value normalized to 18 decimals (WAD)
     */
    function normalizeToWadSigned(int256 value, uint8 decimals) internal pure returns (int256) {
        if (decimals > 18) {
            return value / int256(10 ** (decimals - 18));
        } else if (decimals < 18) {
            return value * int256(10 ** (18 - decimals));
        } else {
            return value;
        }
    }

    /**
     * @notice Normalizes a raw oracle rate to WAD and enforces the MAX_RATE_WAD magnitude bound.
     * @dev Used by the spot-rate CRT paths (RateIndexLib.update, getFreshIndex) where the WAD rate is
     *      accumulated as `rate * elapsed` in checked arithmetic. A reading past the bound is a broken
     *      oracle; this reverts Errors.E725 rather than letting it flow toward an opaque Panic(0x11).
     *
     *      For a sub-18-decimal oracle the WAD value is the raw reading scaled UP by 10**(18-decimals),
     *      and an out-of-range reading would overflow that multiply inside normalizeToWadSigned BEFORE a
     *      post-normalization check could run. So the bound is applied to the raw reading first, comparing
     *      against MAX_RATE_WAD rescaled by DIVISION (never the overflowing multiply). decimals in
     *      [18, MAX_RATE_ORACLE_DECIMALS] normalize by divide/no-op (cannot overflow) and are bounded
     *      on the result. Decimals above that band are rejected up front: a feed that finely-grained is
     *      misconfigured, and the guard also keeps the scale factor 10**(decimals-18) from overflowing
     *      uint256 (which happens near 95 decimals) before the bound could apply. Self-contained — does
     *      not rely on the matching decimals cap enforced at market creation.
     * @param rate The raw signed rate as reported by the oracle
     * @param decimals The oracle's decimal precision
     * @return rateWad The reading normalized to WAD, guaranteed |rateWad| <= MAX_RATE_WAD
     */
    function normalizeRateInBounds(int256 rate, uint8 decimals) internal pure returns (int256 rateWad) {
        bool ok;
        (rateWad, ok) = tryNormalizeRateInBounds(rate, decimals);
        if (!ok) revert Errors.E725();
    }

    /// @notice Fail-soft twin of normalizeRateInBounds: same bounds and guards, but returns ok == false
    ///         instead of reverting E725 when the reading/decimals are out of range. Never reverts.
    function tryNormalizeRateInBounds(int256 rate, uint8 decimals) internal pure returns (int256 rateWad, bool ok) {
        if (decimals > SwapFormulas.MAX_RATE_ORACLE_DECIMALS) return (0, false);
        if (decimals < 18) {
            int256 maxRaw = int256(SwapFormulas.MAX_RATE_WAD / (10 ** (18 - decimals)));
            if (rate > maxRaw || rate < -maxRaw) return (0, false);
        }
        rateWad = normalizeToWadSigned(rate, decimals);
        if (rateWad > int256(SwapFormulas.MAX_RATE_WAD) || rateWad < -int256(SwapFormulas.MAX_RATE_WAD)) {
            return (0, false);
        }
        ok = true;
    }

    // ============ Market Initialization ============

    /**
     * @notice Generates a unique swap ID
     * @param marketId The market identifier
     * @param userAddress The user's address
     * @param timestamp Current timestamp
     * @param nonce Unique nonce for this swap
     * @return The generated swap ID
     */
    function generateSwapId(
        bytes32 marketId,
        address userAddress,
        uint256 timestamp,
        uint256 nonce
    ) public pure returns (bytes32) {
        // Generate a unique bytes32 hash instead of a string
        return keccak256(abi.encodePacked(marketId, userAddress, timestamp, nonce));
    }

    /**
     * @notice Validates market parameters for creation
     * @param params The market creation parameters
     */
    function validateMarketParams(Types.CreateMarketParams memory params) public pure {
        if (params.referenceRateOracle == address(0)) revert Errors.E710();
        if (params.baseSwapRateOracle == address(0)) revert Errors.E711();
        if (params.swapToken == address(0)) revert Errors.E712();
        if (params.leverageMultiplier == 0 || params.leverageMultiplier > MAX_LEVERAGE) revert Errors.E713();
        if (params.liquidationIncentive > 5e16) revert Errors.E714();
        if (params.swapTerm == 0 || params.swapTerm > MAX_SWAP_TERM) revert Errors.E715();
        if (params.kinkUtilization >= 1e18) revert Errors.E716();
        if (params.earlyExitFee > 1e18) revert Errors.E717();
        if (params.utilFeeSlopeWad > 10e18) revert Errors.E718();
        if (params.maxKinkFeeWad > 10e18) revert Errors.E719();
        if (params.numBuckets == 0 || params.numBuckets > MAX_NUM_BUCKETS) revert Errors.E703();
        if (params.bucketInterval < 1200 || params.bucketInterval > params.swapTerm) revert Errors.E704();
        if (uint256(params.numBuckets) * uint256(params.bucketInterval) < params.swapTerm + params.bucketInterval) revert Errors.E705();
        // DoS ceiling: FLOOR bucketInterval so active windows (and thus the O(occupied sub-bucket)
        // withdraw scan) stay bounded — bucketInterval * MAX_ACTIVE_WINDOWS must cover swapTerm. One
        // uniform ceiling: the band ladder is convention-uniform, so every convention shares the same
        // 63-sub-bucket worst case — see MAX_ACTIVE_WINDOWS.
        if (uint256(params.bucketInterval) * MAX_ACTIVE_WINDOWS < params.swapTerm) revert Errors.E729();
        if (params.rateType != Types.RateType.BUY_FIXED && params.rateType != Types.RateType.BUY_FLOATING) revert Errors.E720();
        if (params.minCollateral == 0) revert Errors.E721();
    }

    /**
     * @notice Probes all three of a market's oracle slots for current health at market creation.
     * @dev Reference rate oracle (E606), base swap rate oracle (getRateByTenor + getRates batch,
     *      E600/E603, plus the quote-semantics gate below, E613/E614), and the optional risk
     *      premium oracle (E602/E605). Lives in Utils so SwapCore doesn't have to carry the
     *      bytecode.
     *
     *      The reference probe runs on EVERY creation, not just the first market on a given
     *      oracle: RateIndexLib.initialize() reads the oracle only on first use and is
     *      idempotent thereafter, so without this a later market could reuse a now-paused,
     *      stale or cut-off reference oracle and be recorded while unusable. The convention
     *      branch mirrors initialize()'s health check exactly so first-use and reuse gate
     *      identically.
     *
     *      Quote-semantics gate: a compounded-equivalent (bumped) tenor quote is the right
     *      model in exactly one slot — the BUY_FIXED side of a Cumulative market, where
     *      settlement pays the floating leg from realized cumulative-index growth (compounds
     *      over the term) while applying the stored fixed rate straight-line. The quote must
     *      upper-bound that growth: a raw quote (e.g. RawIndexBaseRateV1) undershoots it by
     *      convexity, draining LP backing. Everywhere else an explicit compounded attestation
     *      is rejected — on the Cumulative BUY_FLOATING side a bumped quote can exceed what a
     *      sub-exponentially-compounding reference index realizes, overpaying buyers from the
     *      pool, and the Spot conventions settle the floating leg linearized (see
     *      SwapFormulas.deriveRateFromIndex) so a bumped quote misprices either slot. A
     *      missing/reverting attestation fails closed only on Cumulative, where both quote
     *      shapes are plausible and every oracle must declare; on Spot conventions only an
     *      explicit bump is rejected, so unattested oracles pass. A Spot slot needs a simple
     *      annual rate, which no attestation certifies: an un-bumped continuously compounded
     *      quote (e.g. RawIndexBaseRateV1) also passes, so quote representation on Spot
     *      markets rests on the creator's oracle choice. The gate
     *      validates attestations, not behavior, and binds at creation; interim accrual then
     *      derives its curve shape from the market's own convention and side (see
     *      _calculateAccruedPayments), so a post-creation change in the oracle's attestation
     *      cannot re-shape the valuation of live swaps. UpgradableTenorRateOracle additionally
     *      freezes the attestation for the wrapper's life, keeping the rates a retargeted
     *      downstream serves consistent with the shape markets validated here.
     */
    function probeOraclesForMarketCreation(
        address referenceRateOracle,
        Types.RateConvention rateConvention,
        address baseSwapRateOracle,
        Types.RateType rateType,
        uint32 swapTerm,
        address riskPremiumOracle
    ) public view {
        if (rateConvention == Types.RateConvention.Cumulative) {
            try ICumulativeRateOracle(referenceRateOracle).getCumulativeIndex() returns (uint256 ci, bool ok) {
                if (!ok || ci == 0) revert Errors.E606();
            } catch { revert Errors.E606(); }
        } else {
            // update() reads decimals() to normalize getRate(), but only once elapsed != 0
            // (the same-block path short-circuits first). Probe it at creation so an oracle
            // whose decimals() reverts is rejected here, not after time advances — when it
            // would brick update() and every buySwap/withdraw/settle that calls it.
            // dec > 27 is a sanity ceiling on the protocol's unit band (WAD 18 … RAY 27;
            // real spot feeds use 18), well below the ~95-decimal point where the
            // normalization scale factor actually overflows.
            try IRateOracle(referenceRateOracle).getRate() returns (int256, bool ok) {
                if (!ok) revert Errors.E606();
                try IRateOracle(referenceRateOracle).decimals() returns (uint8 dec) {
                    if (dec > SwapFormulas.MAX_RATE_ORACLE_DECIMALS) revert Errors.E606();
                } catch { revert Errors.E606(); }
            } catch { revert Errors.E606(); }
        }

        try ITenorRateOracle(baseSwapRateOracle).getRateByTenor(swapTerm) returns (int256, bool ok) {
            if (!ok) revert Errors.E603();
        } catch { revert Errors.E600(); }

        // Production share-price / NAV math uses the batch getRates interface. Probe
        // it here so an oracle missing the batch selector can't pass creation.
        uint256[] memory probe = new uint256[](1);
        probe[0] = swapTerm;
        try ITenorRateOracle(baseSwapRateOracle).getRates(probe) returns (int256[] memory rates, bool ok) {
            if (!ok || rates.length != probe.length) revert Errors.E603();
        } catch { revert Errors.E600(); }

        // Quote-semantics gate (see @dev): a compounded-equivalent attestation is required
        // in the Cumulative BUY_FIXED slot and rejected in every other convention-slot
        // combination. A missing/reverting attestation (catch) fails closed only on
        // Cumulative; Spot conventions accept unattested oracles, whose un-bumped quotes
        // are the only correct shape there.
        {
            bool isFixedSide = rateType == Types.RateType.BUY_FIXED;
            bool isCumulative = rateConvention == Types.RateConvention.Cumulative;
            try ICompoundedTenorQuote(baseSwapRateOracle).isCompoundedTenorQuote() returns (bool compounded) {
                if (compounded != (isCumulative && isFixedSide)) {
                    if (isFixedSide) revert Errors.E613();
                    revert Errors.E614();
                }
            } catch {
                if (isCumulative) {
                    if (isFixedSide) revert Errors.E613();
                    revert Errors.E614();
                }
            }
        }

        if (riskPremiumOracle != address(0)) {
            try IRateOracle(riskPremiumOracle).getRate() returns (int256, bool ok) {
                if (!ok) revert Errors.E605();
            } catch { revert Errors.E602(); }
        }
    }

    /**
     * @notice Enforces that a market pair's fixed and floating base-rate oracles derive from ONE
     *         shared observation ring — the independent-ring inversion guard.
     * @dev The quote-semantics gate in `probeOraclesForMarketCreation` validates each side's SHAPE
     *      (compounded on the Cumulative BUY_FIXED slot, raw on BUY_FLOATING) but not that both shapes
     *      are transforms of ONE realized reading. Two independent rings over the same source can
     *      diverge — a sparse fixed ring interpolating a rate-change boundary while a fresh raw ring
     *      captures it — so the compounded (fixed) quote can fall BELOW the raw (floating) quote. A
     *      trader then opens equal-notional BUY_FIXED + BUY_FLOATING positions whose floating legs
     *      cancel on the shared reference index, and the residual base inversion drains both LP pools.
     *      (Transient LP liquidity rides on this: it only turns a profit once the pair is already
     *      profitable, which requires the inversion.) Requiring one shared ring makes
     *      `compounded ≥ raw` hold at
     *      every block — see `ISharedRingBaseRate`, `RawIndexBaseRateV1`, `RawMorphoBaseRateV1`.
     *
     *      Rule: if EITHER slot advertises a `baseRateRing()` (i.e. is a ring-based oracle — the
     *      IndexBaseRateV1 / MorphoBaseRateV1 families or their raw views, wrapped or not), BOTH must
     *      resolve to the SAME non-zero ring, else revert E615. Convention-agnostic and fails closed on
     *      the Cumulative compounded/raw split (where the quote gate already forces the fixed side to be
     *      a ring family). A pair where NEITHER side is ring-based (both `address(0)`, e.g. Chainlink-fed
     *      oracles) is left untouched. Called once per pair from `createMarket`, which holds both slot
     *      addresses. Self-attested trust model, like the quote gate: guards against wiring two
     *      independent rings, not against an oracle that lies about its ring.
     * @param fixedBaseSwapRateOracle  The BUY_FIXED market's base swap rate oracle
     * @param floatingBaseSwapRateOracle The BUY_FLOATING market's base swap rate oracle
     */
    function enforceSharedBaseRing(
        address fixedBaseSwapRateOracle,
        address floatingBaseSwapRateOracle
    ) public view {
        address fixedRing = _baseRateRingOf(fixedBaseSwapRateOracle);
        address floatingRing = _baseRateRingOf(floatingBaseSwapRateOracle);
        if (fixedRing == address(0) && floatingRing == address(0)) return;
        if (fixedRing == address(0) || floatingRing == address(0) || fixedRing != floatingRing) {
            revert Errors.E615();
        }
    }

    /// @dev Reads an oracle's base-rate ring identity, returning `address(0)` when it advertises none
    ///      (unimplemented / reverting getter). A wrapped ring oracle returns the frozen underlying
    ///      ring via `UpgradableTenorRateOracle.baseRateRing`.
    function _baseRateRingOf(address oracle) internal view returns (address ring) {
        try ISharedRingBaseRate(oracle).baseRateRing() returns (address r) {
            return r;
        } catch {
            return address(0);
        }
    }

    /**
     * @notice Generates a unique market ID from parameters
     * @dev The ID is a COMPLETE commitment to the market's creation-time configuration: every
     *      caller-chosen field of `CreateMarketParams` is hashed, so two markets that differ in
     *      any configured way can never share an ID, and an ID can be independently re-derived
     *      from the `MarketCreated` parameters to prove what was configured.
     *
     *      Committed to, in encode order:
     *        creator, referenceRateOracle, baseSwapRateOracle, swapToken, leverageMultiplier,
     *        swapTerm, rateType, utilFeeSlopeWad, kinkUtilization, maxKinkFeeWad,
     *        earlyExitAllowed, earlyExitFee, liquidationIncentive, numBuckets, bucketInterval,
     *        riskPremiumOracle, lpWhitelistEnabled, minCollateral, rateConvention,
     *        earlyExitGainCapped, timestamp, nonce.
     *
     *      `params.correspondingMarketId` is the one field deliberately NOT hashed, and cannot
     *      be: the paired fixed/floating IDs are mutually referential, so each is still
     *      `bytes32(0)` when the other is hashed (see `SwapCore.createMarket`, which back-fills
     *      the cross-references only after both IDs exist). Hashing it would commit a constant
     *      zero and add nothing.
     *
     *      `creator` prevents front-running and `nonce` (SwapCore's monotonic `globalNonce`)
     *      guarantees uniqueness even for byte-identical configs in the same block — so this is
     *      a commitment, not a deterministic address: do NOT rely on it being reproducible
     *      without the creation-time timestamp and nonce.
     * @param params The market creation parameters
     * @param timestamp Current timestamp
     * @param creator The address creating the market (prevents front-running)
     * @param nonce Unique nonce for this market creation
     * @return The generated market ID
     */
    function generateMarketId(
        Types.CreateMarketParams memory params,
        uint256 timestamp,
        address creator,
        uint256 nonce
    ) public pure returns (bytes32) {
        // Split into two encodes concatenated before hashing: every field is a static type, so
        // abi.encode(a..m, n..z) == bytes.concat(abi.encode(a..m), abi.encode(n..z)) byte-for-byte
        // (no dynamic heads/offsets) — a single 22-argument encode exceeds the via-IR stack.
        bytes memory head = abi.encode(
            creator,
            params.referenceRateOracle,
            params.baseSwapRateOracle,
            params.swapToken,
            params.leverageMultiplier,
            params.swapTerm,
            params.rateType,
            params.utilFeeSlopeWad,
            params.kinkUtilization,
            params.maxKinkFeeWad
        );
        bytes memory tail = abi.encode(
            // Slotted next to their struct neighbours so the encode order reads as the
            // params struct does; both are creation-time-immutable market config.
            params.earlyExitAllowed,
            params.earlyExitFee,
            params.liquidationIncentive,
            params.numBuckets,
            params.bucketInterval,
            params.riskPremiumOracle,
            params.lpWhitelistEnabled,
            params.minCollateral,
            params.rateConvention,
            params.earlyExitGainCapped,
            timestamp,
            nonce
        );
        return keccak256(bytes.concat(head, tail));
    }

    /**
     * @notice Initializes a new market with default values
     * @param marketId The unique identifier for the new market
     * @param allMarketIds Storage array to track all created market IDs
     * @param market The market storage pointer to initialize
     * @param params The market creation parameters
     * @param earlyExitGainCapped SwapCore.earlyExitGainCapped, written only when the cap is on
     */
    function initializeMarket(
        bytes32 marketId,
        bytes32[] storage allMarketIds,
        Types.Market storage market,
        Types.CreateMarketParams memory params,
        mapping(bytes32 => bool) storage earlyExitGainCapped
    ) public {
        // Market parameters
        market.baseSwapRateOracle = params.baseSwapRateOracle;
        market.referenceRateOracle = params.referenceRateOracle;
        market.swapToken = params.swapToken;
        market.leverageMultiplier = params.leverageMultiplier;
        market.swapTerm = params.swapTerm;
        market.rateType = params.rateType;

        // Note: cumulativeFloatingIndex and lastUpdate are now at oracle level
        // Oracle index initialization happens in SwapCore._initializeMarket

        // Initialize market existence
        market.exists = true;

        market.correspondingMarketId = params.correspondingMarketId;
        market.pool.totalShares = 0;
        market.pool.totalCollateral = 0;
        market.pool.lockedCollateral = 0;

        market.utilFeeSlopeWad = params.utilFeeSlopeWad;
        market.kinkUtilization = params.kinkUtilization;
        market.maxKinkFeeWad = params.maxKinkFeeWad;

        market.earlyExitFee = params.earlyExitFee;
        market.earlyExitAllowed = params.earlyExitAllowed;
        market.liquidationIncentive = params.liquidationIncentive;

        // admin controls
        market.terminated = false;
        market.marketOwner = msg.sender;

        // Initialize bucket parameters from params
        market.numBuckets = params.numBuckets;
        market.bucketInterval = params.bucketInterval;

        // Initialize risk premium oracle (can be address(0) for no premium)
        market.riskPremiumOracle = params.riskPremiumOracle;

        // Initialize per-market LP whitelist setting (immutable after creation)
        market.lpWhitelistEnabled = params.lpWhitelistEnabled;

        // Early-exit payout cap (immutable after creation). false is the storage default.
        if (params.earlyExitGainCapped) {
            earlyExitGainCapped[marketId] = true;
            emit EarlyExitGainCapped(marketId);
        }

        // Minimum collateral required from both buyer and LP per swap (in swap token decimals)
        market.minCollateral = params.minCollateral;

        allMarketIds.push(marketId);
    }

    // ============ Settlement ============

    /**
     * @notice Validates swap parameters (both amounts in token decimals)
     * @param notionalAmount The notional amount in token decimals
     * @param availableLiquidity The available liquidity in token decimals
     */
    function validateSwapParams(uint256 notionalAmount, uint256 availableLiquidity) internal pure {
        if (notionalAmount == 0) revert Errors.E509();
        if (availableLiquidity < notionalAmount) revert Errors.E508();
    }

    /// @notice Gas forwarded to the adjudicating `updateMarketRateIndex` self-call inside the
    ///         dead-oracle settlement fallback. Sized from the worst case the update can
    ///         legitimately spend BEFORE the oracle read even happens — all three market
    ///         oracle slots pokeable and due, each poke capped at
    ///         `OraclePokeLib.POKE_GAS_LIMIT` — plus a generous 1M allowance for
    ///         `rateIndex.update` itself (wrapper-chained oracle reads + snapshot append)
    ///         and call/frame overhead. Derived from the poke constant so the two cannot
    ///         drift apart: a failure with this budget means the update genuinely cannot
    ///         succeed, not that the pokes ate the budget or the caller starved it.
    uint256 internal constant ADJUDICATION_CALL_GAS = 3 * OraclePokeLib.POKE_GAS_LIMIT + 1_000_000;

    /// @notice Minimum gas that must remain before the fallback adjudication runs:
    ///         ADJUDICATION_CALL_GAS grossed up for EIP-150's 63/64 forwarding, plus headroom
    ///         for the remaining settlement work after a failed retry. Below this,
    ///         resolveExpiryIndex reverts E451 so a gas-starved transaction can never force
    ///         extrapolated settlement.
    uint256 internal constant MIN_FALLBACK_ADJUDICATION_GAS = (ADJUDICATION_CALL_GAS * 64) / 63 + 500_000;

    /// @notice Minimum lookback anchoring the slope of the dead-oracle extrapolation
    ///         fallback. Adjacent snapshots can be as little as MIN_SNAPSHOT_GAP (12s)
    ///         apart, so an adjacent-pair slope is an instantaneous rate; anchoring at
    ///         least this far behind the final snapshot prices the outage-to-maturity
    ///         gap at the trailing average rate instead.
    uint256 internal constant FALLBACK_SLOPE_WINDOW = 1 days;

    /// @notice Resolves the reference-oracle index at a swap's maturity for normal-expiry
    ///         settlement, with a permissionless dead-oracle fallback after the admin-set
    ///         grace period (without it, a reference oracle that dies before a post-maturity
    ///         snapshot exists would permanently lock settlement and freeze LP ops market-wide).
    /// @dev Inside the grace window a REAL index is attempted first: the caller
    ///      (`_settleSwaps`) makes a best-effort `updateMarketRateIndex` self-call in this
    ///      same transaction before calling this, so `lastUpdate < actualExpiry` here means
    ///      that attempt just failed. Inside `admin.settlementGracePeriodSec()` of maturity
    ///      this reverts E450, giving keepers/governance time to restore the oracle (e.g.
    ///      by repointing an upgradable wrapper's downstream, whose timelock is shorter
    ///      than the minimum grace).
    ///
    ///      Past the grace window the caller SKIPS that uncapped attempt (a gas-burning
    ///      oracle dependency could otherwise eat all but 1/64 of the transaction's gas
    ///      and make the E451 gate below unpassable at any gas limit). Instead the update
    ///      is attempted here with a guaranteed gas budget (E451 if the caller cannot fund
    ///      it) whenever no dedup-stable snapshot at or after maturity exists — the same
    ///      condition under which the in-grace update can still move the expiry bracket,
    ///      and under which the expired-swap views price a virtual update. That includes a
    ///      post-maturity snapshot still inside its MIN_SNAPSHOT_GAP window: skipping the
    ///      update there would let the realized index depend on whether someone called
    ///      `updateMarketRateIndex` (which overwrites that snapshot) before settling. If the
    ///      update fails over such a snapshot, settlement resolves on it as stored.
    ///
    ///      With no post-maturity snapshot at all, that update ADJUDICATES the failure
    ///      before any fallback (gas starvation of the caller's best-effort attempt can
    ///      never force the fallback). If it succeeds, the real snapshot now brackets
    ///      maturity and settlement resolves on real data with no fallback effects. Only
    ///      when the update fails DESPITE the guaranteed budget — a genuinely dead, invalid,
    ///      or garbage-value oracle — does settlement proceed at a wide-slope extrapolation
    ///      of the frozen snapshot history (slope anchored FALLBACK_SLOPE_WINDOW behind the
    ///      final snapshot; deterministic no matter when settlement finally lands, since a
    ///      failing oracle appends no further snapshots).
    ///      Engaging the fallback permanently terminates BOTH halves of the market pair
    ///      for NEW swaps (same effect and event as `terminateMarket`, applied to the
    ///      settling market and its `correspondingMarketId` twin): the adjudication verdict
    ///      is about the shared reference oracle, not one market — neither half may sell
    ///      new positions priced against that oracle's history, even if the oracle later
    ///      resumes valid-flagged reads. Existing positions keep settling normally on
    ///      both halves.
    /// @param rateIndex Global rate index storage
    /// @param markets All markets — the settling market's terminated flag is set on
    ///        fallback, and its `correspondingMarketId` twin's (the pair shares the
    ///        adjudicated reference oracle)
    /// @param marketId Market id (for the adjudication retry and event attribution)
    /// @param actualExpiry The swap's maturity timestamp (entryTimestamp + swapTerm)
    /// @param swapId Swap being settled (for event attribution)
    /// @param inGrace Whether settlement is inside `actualExpiry + admin.settlementGracePeriodSec()`,
    ///        as decided by the caller for its own best-effort update
    /// @return expiryIndex The index to settle the floating leg against
    function resolveExpiryIndex(
        RateIndexLib.RateIndex storage rateIndex,
        mapping(bytes32 => Types.Market) storage markets,
        bytes32 marketId,
        uint256 actualExpiry,
        bytes32 swapId,
        bool inGrace
    ) public returns (uint256 expiryIndex) {
        Types.Market storage market = markets[marketId];
        address refOracle = market.referenceRateOracle;
        uint256 lastUpdate = RateIndexLib.getLastUpdate(rateIndex, refOracle);
        if (inGrace) {
            if (lastUpdate < actualExpiry) revert Errors.E450();
        } else if (!RateIndexLib.hasSnapshotAtOrAfter(rateIndex, refOracle, actualExpiry)) {
            // Update with a guaranteed gas budget.
            // (Utils runs via DELEGATECALL, so address(this) is SwapCore; the raw call
            // avoids a circular Utils -> SwapCore import. updateMarketRateIndex is
            // deliberately self-callable — see the caller's try/catch self-call.)
            if (gasleft() < MIN_FALLBACK_ADJUDICATION_GAS) revert Errors.E451();
            (bool updated, ) = address(this).call{ gas: ADJUDICATION_CALL_GAS }(
                // 0xb28b598a == bytes4(keccak256("updateMarketRateIndex(bytes32)"))
                abi.encodeWithSelector(0xb28b598a, marketId)
            );
            // A failed update over an existing post-maturity snapshot settles on it as stored.
            if (!updated && lastUpdate < actualExpiry) {
                // Extrapolate with the slope anchored FALLBACK_SLOPE_WINDOW behind the
                // final snapshot (at the interpolated index there, through the cached
                // current index — equal to the final snapshot's value), pricing the
                // missing interval at the trailing average rate. When the history is
                // younger than the window, the anchor clamps to the oldest snapshot
                // (slope = observed growth over its true span, so a young oracle still
                // settles at its trailing average rate, not a window-diluted one); a
                // single-snapshot history degrades to zero growth.
                uint256 firstTs = RateIndexLib.getFirstSnapshotTimestamp(rateIndex, refOracle);
                uint256 anchorTs = firstTs + FALLBACK_SLOPE_WINDOW < lastUpdate
                    ? lastUpdate - FALLBACK_SLOPE_WINDOW
                    : firstTs;
                if (anchorTs >= lastUpdate) anchorTs = lastUpdate - 1;
                expiryIndex = RateIndexLib.extrapolate(
                    anchorTs,
                    RateIndexLib.getIndexAt(rateIndex, refOracle, anchorTs),
                    lastUpdate,
                    RateIndexLib.getIndex(rateIndex, refOracle),
                    actualExpiry
                );
                if (!market.terminated) {
                    market.terminated = true;
                    emit MarketAdminChange(marketId, "terminateMarket", true);
                }
                // The twin prices new swaps against the same reference oracle and the same
                // extrapolation-scarred index history, so the verdict applies to it equally.
                // Checked independently of the settling market's flag: this market may have
                // been terminated by an earlier fallback (or by the market owner) while the
                // twin was not.
                bytes32 twinId = market.correspondingMarketId;
                Types.Market storage twin = markets[twinId];
                if (twin.exists && !twin.terminated) {
                    twin.terminated = true;
                    emit MarketAdminChange(twinId, "terminateMarket", true);
                }
                emit ExpiryIndexExtrapolated(swapId, refOracle, actualExpiry, lastUpdate, expiryIndex);
                return expiryIndex;
            }
            // Either the update landed (a real snapshot now exists at block.timestamp >=
            // maturity) or it failed over an existing post-maturity snapshot: resolve on
            // real data — no extrapolation, no termination.
        }
        expiryIndex = RateIndexLib.getIndexAt(rateIndex, refOracle, actualExpiry);
    }

    /**
     * @notice Settles a single swap position
     * @dev Buyer collateral is transferred to their wallet on settlement, or escrowed if the
     *      recipient cannot receive tokens (e.g. blacklisted)
     * @param swap The swap position storage reference
     * @param market The market storage pointer
     * @param buckets Mapping of market buckets
     * @param projectedRate The projected base rate to use for early exit calculations (prevents manipulation)
     * @param oracleIndex The current reference rate index; read on early exit only (normal expiry
     *        resolves off expiryIndex and never reads this)
     * @param expiryIndex The resolved oracle index at maturity; must be non-zero for normal expiry
     *        (E450 otherwise — there is no fallback), and is ignored on early exit
     * @param swapId The swap identifier (used for escrow keying)
     * @param escrowedCollateral Mapping to store escrowed collateral if transfer fails
     * @param convention The reference oracle's rate convention. Governs index-to-rate derivation and,
     *        via removeSwapFromBucket, whether the SpotCompound log-index moment is decremented.
     *        (getBucketId takes it but ignores it — see rateBandIndex.)
     * @param vesting The market's vesting reserve, credited with a POSITIVE early-exit settlement
     *        jump, clamped at the pool's un-withheld collateral
     * @param earlyExitGainCapped SwapCore.earlyExitGainCapped; read on a buyer-owed early exit only
     * @return amountSettled The amount settled
     * @return buyerCollateralReleased The buyer collateral released
     * @return lpCollateralReleased Gross locked LP backing cleared (equals the pool.lockedCollateral
     *         reduction); when the pool pays the buyer, amountSettled of it funds the payout
     * @return collateralZeroed Whether collateral was zeroed
     * @return floatingPaymentAbs Absolute floating payment for event emission
     * @return fixedPaymentAbs Absolute fixed payment for event emission
     * @return totalPaymentsMade Total payment amount for event emission
     * @return netRecipient Who receives the net payment (0 = LP, 1 = buyer) for event emission
     * @return earlyExitFee The early exit fee actually retained by the pool — may be less than the
     *         configured fee (even 0) when the buyer payout is capped at the LP backing; 0 for normal settlement
     * @return floatingRate The derived floating leg rate, annualized over the settled duration
     */
    function settleSwap(
        Types.SwapPosition storage swap,
        Types.Market storage market,
        mapping(uint256 => Types.Bucket) storage buckets,
        int256 projectedRate,
        uint256 oracleIndex,
        uint256 expiryIndex,
        bytes32 swapId,
        mapping(bytes32 => uint256) storage escrowedCollateral,
        Types.RateConvention convention,
        Types.VestingReserve storage vesting,
        mapping(bytes32 => bool) storage earlyExitGainCapped,
        bool marketHasExpiredUnsettled
    )
        public
        returns (
            uint256 amountSettled,
            uint256 buyerCollateralReleased,
            uint256 lpCollateralReleased,
            bool collateralZeroed,
            uint256 floatingPaymentAbs,
            uint256 fixedPaymentAbs,
            uint256 totalPaymentsMade,
            uint8 netRecipient,
            uint256 earlyExitFee,
            int256 floatingRate
        )
    {
        Types.Pool storage pool = market.pool;

        // Calculate swap duration
        uint256 swapDuration = market.swapTerm;
        if (swap.isEarlyExit) {
            swapDuration = block.timestamp - swap.entryTimestamp;
        }

        // Derive floating rate from oracle index, annualized over swapDuration.
        // For normal expiry: use expiryIndex with swapTerm (deterministic, no post-expiry drift).
        // For early exit: use current oracleIndex with actual elapsed time.
        uint256 effectiveIndex;
        if (!swap.isEarlyExit) {
            if (expiryIndex == 0) revert Errors.E450();
            effectiveIndex = expiryIndex;
        } else {
            effectiveIndex = oracleIndex;
        }
        int256 floatingPaymentRate = SwapFormulas.deriveRateFromIndex(
            swap.entryFloatingIndex,
            effectiveIndex,
            swapDuration,
            convention
        );
        floatingRate = floatingPaymentRate;

        int256 fixedPaymentSigned;
        int256 floatingPaymentSigned;
        uint256 netObligation;
        bool buyerOwes;

        if (swap.isEarlyExit) {
            // Early exit - settle full remaining contract value
            (netObligation, buyerOwes, earlyExitFee) = calculateEarlyExitSettlement(
                market,
                swap,
                swapDuration,
                floatingPaymentRate,
                projectedRate,
                effectiveIndex,
                convention,
                earlyExitGainCapped
            );

            // For record keeping, value the accrued legs on the same compounded-aware curve the
            // early-exit settlement uses, so SwapClosed reports the settled accrued fixed leg.
            (fixedPaymentSigned, floatingPaymentSigned) = _calculateAccruedPayments(
                market,
                swap,
                swapDuration,
                floatingPaymentRate,
                convention
            );
        } else {
            // Normal expiry - use helper function for payment calculation
            (fixedPaymentSigned, floatingPaymentSigned) = _calculatePayments(
                market,
                swap,
                swapDuration,
                floatingPaymentRate
            );

            (netObligation, buyerOwes) = SwapFormulas.calculateNetObligation(fixedPaymentSigned, floatingPaymentSigned);
            // Adjust buyerOwes based on market type
            if (market.rateType == Types.RateType.BUY_FLOATING) {
                buyerOwes = !buyerOwes;
            }
        }

        // Return absolute values for event emission (no longer stored)
        floatingPaymentAbs = SwapFormulas.abs(floatingPaymentSigned);
        fixedPaymentAbs = SwapFormulas.abs(fixedPaymentSigned);
        netRecipient = buyerOwes ? 0 : 1;

        uint256 settlementAmount = 0;
        uint256 poolValueIncrease = 0;
        uint256 poolValueDecrease = 0;

        // Save original collateral values before settlement modifies them (for bucket collateral tracking)
        uint256 originalBuyerCollateral = swap.collateralBalance;
        uint256 originalPoolBacking = swap.poolCollateralBacking;

        if (buyerOwes) {
            // Buyer pays to pool
            uint256 availableCollateral = swap.collateralBalance;

            settlementAmount = availableCollateral >= netObligation ? netObligation : availableCollateral;

            swap.collateralBalance -= settlementAmount;

            // Pool gains
            poolValueIncrease = settlementAmount;
            amountSettled = settlementAmount;

            // SwapClosed event accounting ONLY — does not change settlement (amounts above are final).
            // Here calculateEarlyExitSettlement folded the fee INTO netObligation, so the pre-fee
            // obligation is `netObligation - earlyExitFee`. The buyer pays principal first, fee last;
            // when the collateral cap binds, only the slice of settlementAmount above the pre-fee
            // obligation is actually retained. Buyer-owes always has netObligation >= earlyExitFee
            // (the fee is added on top of the closeout), so the saturating subtraction is
            // defense-in-depth only. No-op for normal expiry (earlyExitFee == 0). Mirrors the
            // pool-pays adjustment below.
            uint256 preFeeObligation = netObligation > earlyExitFee ? netObligation - earlyExitFee : 0;
            earlyExitFee = settlementAmount > preFeeObligation ? settlementAmount - preFeeObligation : 0;
        } else {
            // Pool pays to buyer
            uint256 availableBacking = swap.poolCollateralBacking;

            settlementAmount = availableBacking >= netObligation ? netObligation : availableBacking;

            swap.collateralBalance += settlementAmount;

            // Pool losses
            poolValueDecrease = settlementAmount;
            amountSettled = settlementAmount;

            // SwapClosed event accounting ONLY — does not change settlement (amounts above are final).
            // calculateEarlyExitSettlement computed the fee on the pre-cap obligation and subtracted it
            // from netObligation, so the pre-fee obligation is `netObligation + earlyExitFee`. When the
            // payout is capped at the LP backing the cap erases part/all of that fee; emit what the pool
            // actually retained, not the nominal fee. On an earlyExitGainCapped market the whole payout
            // is netted (netObligation == 0, see calculateEarlyExitSettlement) and the emitted fee is
            // the retained payout itself, backing-capped. No-op for normal expiry (earlyExitFee == 0).
            uint256 grossObligation = netObligation + earlyExitFee;
            uint256 grossPay = availableBacking >= grossObligation ? grossObligation : availableBacking;
            earlyExitFee = grossPay - settlementAmount;
        }

        // Mark as settled
        totalPaymentsMade = settlementAmount;
        swap.settled = true;

        // Remove swap from bucket aggregation
        removeSwapFromBucket(buckets, swap, market, originalBuyerCollateral, originalPoolBacking, convention);

        // COLLATERAL RELEASE
        uint256 lockedCollateralReduction = 0;

        // Pool collateral release
        if (swap.poolCollateralBacking > 0) {
            lockedCollateralReduction = swap.poolCollateralBacking;
            lpCollateralReleased = swap.poolCollateralBacking;
            swap.poolCollateralBacking = 0;
        }

        // EFFECTS: Update all state before external calls (CEI pattern)
        // Prepare buyer collateral release
        uint256 collateralToRelease = 0;
        address swapToken = market.swapToken;
        // Return remaining collateral + prefunded liquidation bounty to buyer
        collateralToRelease = swap.collateralBalance + swap.liquidationBounty;
        if (collateralToRelease > 0) {
            buyerCollateralReleased = collateralToRelease;
            swap.collateralBalance = 0;
            swap.liquidationBounty = 0;
        }

        // Apply pool updates
        collateralZeroed = _applyPoolValueChanges(pool, poolValueIncrease, poolValueDecrease);
        _applyLockedCollateralReduction(pool, lockedCollateralReduction);

        // Early-exit NAV-crystallization guard. An early exit can realize value beyond this swap's
        // conservative (min of accrued-only / fair) mark — a forfeited buyer-favorable remaining leg
        // (which the fair mark priced as a loss and settlement drops), the unaccrued remaining-term
        // fee (which both marks exclude and settlement collects), or a pool-favorable remaining leg
        // (which fair prices in but the accrued-basis mint/burn bounds do not). Crediting that jump
        // straight to totalCollateral lets a share minted an instant earlier skim it after the
        // profit-vest window. Instead, divert the excess into the vesting reserve (withheld from NAV
        // reads, not moved out of totalCollateral) and stream it back over the canceled remaining
        // term, keeping the transactable (mint/burn-basis) share prices continuous across the exit.
        // Normal expiry values over the full term, where the bases coincide, so its jump is ~0 and
        // this is skipped. The buyer's payment and the pool's total retained value are unchanged —
        // only the LP-side recognition timing shifts.
        if (swap.isEarlyExit) {
            PoolInternalsLib.vestSettlementJump(
                vesting, market, swap, pool, buckets, convention, swapId,
                PoolInternalsLib.EarlyExitVestCtx({
                    projectedRate: projectedRate,
                    effectiveIndex: effectiveIndex,
                    realizedNavChange: SwapFormulas.safeCast(poolValueIncrease) - SwapFormulas.safeCast(poolValueDecrease),
                    originalBuyerCollateral: originalBuyerCollateral,
                    originalPoolBacking: originalPoolBacking,
                    bucketId: storedSwapBucketId(swap, market, convention),
                    compoundAccrued: compoundedAccrualBasis(convention, market.rateType),
                    // Early exit sources projectedRate from getBaseRateOracle, which REVERTS on a stale
                    // base quote (the whole exit reverts), so reaching here guarantees a live quote.
                    baseQuoteLive: true,
                    marketHasExpiredUnsettled: marketHasExpiredUnsettled
                }),
                false
            );
        }

        // INTERACTIONS: External calls last (CEI pattern)
        // Transfer buyer collateral to buyer's wallet, or escrow for later claim if recipient can't receive
        if (collateralToRelease > 0) {
            bool transferred = _transferOrEscrow(IERC20(swapToken), swap.userAddress, collateralToRelease, swapId, escrowedCollateral);
            if (!transferred) {
                buyerCollateralReleased = 0;
            }
        }
    }

    /**
     * @notice Calculates settlement amount for early exit based on full contract termination value.
     *         On an earlyExitGainCapped market the buyer's payout is capped at their collateral +
     *         bounty: a buyer-favorable net is retained by the pool in full, so only losses settle.
     * @param market The market storage reference
     * @param swap The swap position storage reference
     * @param swapDuration Duration that has elapsed
     * @param currentFloatingRate Current derived floating rate
     * @param projectedRate The projected rate to use for remaining payments (prevents manipulation)
     * @param earlyExitGainCapped SwapCore.earlyExitGainCapped; read only when the buyer is owed
     * @return netObligation The net settlement amount
     * @return buyerOwes Whether the buyer owes the net amount
     * @return earlyExitFee The nominal early exit fee, or on a capped market with the buyer owed, the
     *         whole retained net. Both before the collateral/backing caps settleSwap applies
     */
    function calculateEarlyExitSettlement(
        Types.Market storage market,
        Types.SwapPosition storage swap,
        uint256 swapDuration,
        int256 currentFloatingRate,
        int256 projectedRate,
        uint256 currentIndex,
        Types.RateConvention convention,
        mapping(bytes32 => bool) storage earlyExitGainCapped
    ) internal view returns (uint256 netObligation, bool buyerOwes, uint256 earlyExitFee) {
        // Calculate accrued payments to date using wrapper (payments can be negative)
        (int256 accruedFixedPayment, int256 accruedFloatingPayment) = _calculatePayments(
            market,
            swap,
            swapDuration,
            currentFloatingRate
        );

        // Calculate remaining payments using projected rate and wrapper
        uint256 timeRemaining = market.swapTerm - swapDuration;

        // Reject a negative projected floating rate on a Cumulative market before it prices the
        // remaining leg — covers exitSwapEarly settlement and the adapter NAV closeout
        // (getBuyerCloseoutValue). See requireNonNegativeCumulativeRate.
        requireNonNegativeCumulativeRate(projectedRate, convention);

        (int256 remainingFixedPayment, int256 remainingFloatingPayment) = _calculatePayments(
            market,
            swap,
            timeRemaining,
            projectedRate
        );

        // On the Cumulative BUY_FIXED side the fixed leg accrues on the convex curve implied by its
        // compounded-equivalent base quote (see _calculateAccruedPayments); straight-line proration overstates it
        // before maturity. Swap the accrued fixed leg for the compounded value and shift the same
        // delta into the remaining fixed leg so their sum stays the contractual full-term payoff
        // (the maturity settlement basis). Otherwise a forfeited remaining leg (projectedFavorsBuyer)
        // settles the overstated accrued leg and leaks the gap to the buyer. The delta is exactly
        // zero for non-compounded markets, leaving their settlement byte-identical.
        (int256 correctedAccruedFixed, ) = _calculateAccruedPayments(
            market,
            swap,
            swapDuration,
            currentFloatingRate,
            convention
        );
        remainingFixedPayment += accruedFixedPayment - correctedAccruedFixed;
        accruedFixedPayment = correctedAccruedFixed;

        // Cumulative convention: the accrued floating leg is multiplicative growth
        // (notional·(currentIndex/entryIndex − 1)), but the remaining leg above is priced as simple
        // interest from `now`. Correct it so accrued + remaining equal the compounded full-term
        // floating leg: compound the raw BUY_FLOATING base quote over the remaining interval and
        // apply the realized-growth cross-term to the compounded base (see
        // SwapFormulas.cumulativeRemainingCorrection). Additive conventions (SpotRate/
        // SpotCompoundRate) contribute 0 — their legs are already consistent. Only the rate-driven
        // base compounds; the util/risk fee portion of the remaining leg stays simple and is
        // excluded. Applied before projectedFavorsBuyer so the forfeit/owe classification sees the
        // corrected leg.
        remainingFloatingPayment += SwapFormulas.cumulativeRemainingCorrection(
            swap.notionalAmount,
            projectedRate,
            timeRemaining,
            swap.entryFloatingIndex,
            currentIndex,
            convention,
            market.rateType
        );

        // Determine if projected remaining payments favor the buyer or the pool
        // Buyer benefits from projected remaining when:
        // - BUY_FIXED: floating > fixed (buyer receives floating, pays fixed)
        // - BUY_FLOATING: fixed > floating (buyer receives fixed, pays floating)
        bool projectedFavorsBuyer = (market.rateType == Types.RateType.BUY_FIXED &&
            remainingFloatingPayment > remainingFixedPayment) ||
            (market.rateType == Types.RateType.BUY_FLOATING && remainingFixedPayment > remainingFloatingPayment);

        // If projected remaining payments favor the buyer, they forfeit them (set to zero)
        // If projected remaining payments favor the pool (buyer owes), buyer must still pay
        int256 totalFixedPayment;
        int256 totalFloatingPayment;

        if (projectedFavorsBuyer) {
            // Buyer forfeits projected gains - only settle accrued payments
            totalFixedPayment = accruedFixedPayment;
            totalFloatingPayment = accruedFloatingPayment;
        } else {
            // Buyer must pay projected losses - include remaining
            totalFixedPayment = accruedFixedPayment + remainingFixedPayment;
            totalFloatingPayment = accruedFloatingPayment + remainingFloatingPayment;
        }

        (netObligation, buyerOwes) = SwapFormulas.calculateNetObligation(totalFixedPayment, totalFloatingPayment);
        // Adjust buyerOwes based on market type
        if (market.rateType == Types.RateType.BUY_FLOATING) {
            buyerOwes = !buyerOwes;
        }

        if (!buyerOwes && earlyExitGainCapped[swap.marketId]) {
            // Capped market, buyer owed: the payout is capped at the buyer's own collateral + bounty.
            // The pool retains the whole net and reports it as earlyExitFee (settleSwap backing-caps
            // it). Stays pool-pays with a zero obligation; flipping to buyer-owes would hide the
            // retained amount from the event.
            earlyExitFee = netObligation;
            netObligation = 0;
        } else {
            // The fee is added to what the buyer owes, or taken from what they are owed. utilFee and
            // riskPremium are already in the remaining legs via _calculatePayments, so no swap fee.
            // mulDiv: the payment legs are themselves mulDiv'd, so netObligation can approach
            // abs(int256) under extreme-but-valid rates/notional/tenor and a plain product with the
            // fee rate can exceed uint256 — reverting here would brick early exit AND every adapter
            // NAV read that routes through getBuyerCloseoutValue, even though the final payout is
            // capped at collateral/backing. earlyExitFee <= WAD (E717) bounds the result at
            // netObligation, keeping the downstream sums in range.
            earlyExitFee = Math.mulDiv(netObligation, market.earlyExitFee, WAD);
            if (buyerOwes) {
                netObligation += earlyExitFee;
            } else {
                // earlyExitFee <= netObligation (rate <= WAD, floored), so a 100% fee zeroes the
                // obligation but stays pool-pays, where settleSwap reports the fee retained by netting.
                netObligation -= earlyExitFee;
            }
        }
    }

    /**
     * @notice Helper function to calculate payments for a given duration and rate
     * @param market The market storage reference
     * @param swap The swap position storage reference
     * @param duration The time duration for payment calculation
     * @param floatingRate The floating rate to use (can be negative)
     * @return fixedPayment The calculated fixed payment (can be negative)
     * @return floatingPayment The calculated floating payment (can be negative)
     */
    function _calculatePayments(
        Types.Market storage market,
        Types.SwapPosition storage swap,
        uint256 duration,
        int256 floatingRate
    ) internal view returns (int256 fixedPayment, int256 floatingPayment) {
        // Payments are returned in swap token decimals (same as notional)
        if (market.rateType == Types.RateType.BUY_FIXED) {
            // BUY_FIXED: fees are already baked into swapRate, no additional fee params needed
            fixedPayment = SwapFormulas.calculateSwapPayment(swap.notionalAmount, swap.swapRate, duration, 0, 0);
            floatingPayment = SwapFormulas.calculateSwapPayment(swap.notionalAmount, floatingRate, duration, 0, 0);
        } else {
            // BUY_FLOATING: fixed leg uses baseRate (not swapRate) because fees are on the floating leg
            fixedPayment = SwapFormulas.calculateSwapPayment(swap.notionalAmount, swap.baseRate, duration, 0, 0);
            floatingPayment = SwapFormulas.calculateSwapPayment(
                swap.notionalAmount,
                floatingRate,
                duration,
                swap.utilFee,
                swap.riskPremium
            );
        }
    }

    /**
     * @notice Accrued-only payment split for interim valuations (liquidation gate, net-amount view).
     * @dev Same shape as `_calculatePayments`, but the fixed leg accrues on the compounded curve
     *      implied by the stored full-tenor rate on the Cumulative BUY_FIXED side — whose base quote
     *      is a compounded-equivalent (bumped) rate, matching the convex realized index growth of
     *      the floating leg. Straight-line proration of a compounded-equivalent quote overstates the
     *      fixed leg before maturity (the chord sits above the convex curve), which can flag a
     *      fairly-priced swap as liquidatable mid-life. The Cumulative BUY_FLOATING side quotes an
     *      un-bumped rate, and additive conventions (SpotRate/SpotCompoundRate) linearize the
     *      floating leg — the fixed leg stays straight-line for both. At elapsed == term the
     *      compounded value collapses to the straight line, so settlement — which values over the
     *      full term via `_calculatePayments` — is unaffected and never routes through here.
     */
    function _calculateAccruedPayments(
        Types.Market storage market,
        Types.SwapPosition storage swap,
        uint256 elapsed,
        int256 floatingRate,
        Types.RateConvention convention
    ) internal view returns (int256 fixedPayment, int256 floatingPayment) {
        bool isFixed = market.rateType == Types.RateType.BUY_FIXED;
        uint256 notional = swap.notionalAmount;
        // Fees ride the fixed leg for BUY_FIXED, the floating leg for BUY_FLOATING — always
        // linear. See SwapFormulas.accruedFixedLeg.
        bool compound = compoundedAccrualBasis(convention, market.rateType);
        fixedPayment = SwapFormulas.accruedFixedLeg(
            notional,
            swap.baseRate,
            isFixed ? swap.utilFee : 0,
            isFixed ? swap.riskPremium : 0,
            elapsed,
            market.swapTerm,
            compound
        );
        floatingPayment = SwapFormulas.calculateSwapPayment(
            notional,
            floatingRate,
            elapsed,
            isFixed ? 0 : swap.utilFee,
            isFixed ? 0 : swap.riskPremium
        );
    }

    /// @dev True iff the fixed leg accrues on the compounded curve for interim valuations: the
    ///      Cumulative BUY_FIXED side, whose base quote is a compounded-equivalent (bumped) rate —
    ///      the shape the creation gate attests per slot (probeOraclesForMarketCreation,
    ///      E613/E614). Derived from immutable market fields, never re-read from the oracle, so
    ///      post-creation oracle behavior cannot re-shape the accrual of live swaps. The un-bumped
    ///      BUY_FLOATING quote and Spot conventions stay straight-line. Single source of the basis
    ///      rule for every accrued-only valuation path, so their marks cannot diverge.
    function compoundedAccrualBasis(
        Types.RateConvention convention,
        Types.RateType rateType
    ) internal pure returns (bool) {
        return convention == Types.RateConvention.Cumulative && rateType == Types.RateType.BUY_FIXED;
    }

    // ============ Pool Helpers ============

    /**
     * @notice Apply pool collateral changes with underflow protection
     * @param pool The pool storage reference
     * @param increase Amount to increase pool collateral by
     * @param decrease Amount to decrease pool collateral by
     * @return collateralZeroed True if the decrease drove positive pool collateral to
     *         zero — an exact drain (decrease == collateral) or an underwater decrease
     *         (decrease > collateral). False when the pool was already empty.
     */
    function _applyPoolValueChanges(
        Types.Pool storage pool,
        uint256 increase,
        uint256 decrease
    ) internal returns (bool collateralZeroed) {
        // Handle pool collateral decreases
        if (decrease > 0) {
            uint256 oldCollateral = pool.totalCollateral;
            // Exact drain (decrease == oldCollateral) and underwater (decrease >
            // oldCollateral) both leave the pool at zero and must report the
            // positive->zero transition. The previous strict `>` missed the exact-drain
            // case, suppressing PoolCollateralZeroed when a decrease landed collateral
            // on exactly zero.
            if (decrease >= oldCollateral) {
                pool.totalCollateral = 0;
                collateralZeroed = oldCollateral > 0;
            } else {
                pool.totalCollateral = oldCollateral - decrease;
                collateralZeroed = false;
            }
        } else {
            collateralZeroed = false;
        }

        // Handle pool collateral increases
        if (increase > 0) {
            pool.totalCollateral += increase;
        }
    }

    /**
     * @notice Apply locked collateral reduction with underflow protection
     * @param pool The pool storage reference
     * @param reduction Amount to reduce locked collateral by
     */
    function _applyLockedCollateralReduction(Types.Pool storage pool, uint256 reduction) internal {
        if (reduction > pool.lockedCollateral) {
            pool.lockedCollateral = 0;
        } else {
            pool.lockedCollateral -= reduction;
        }
    }

    // ============ Early-Exit Vesting Reserve ============
    // The vesting cluster lives in PoolInternalsLib (leaf) and VirtualShareLib for EIP-170 headroom.
    // settleSwap and liquidateSwap call PoolInternalsLib.vestSettlementJump, passing the sub-bucket id
    // and the isLiquidation flag (which picks the event) in so PoolInternalsLib needs nothing back
    // from Utils (no linking cycle).

    // ============ Utilization-Fee Seasoning ============

    /**
     * @notice Accrues a market's totalCollateral EMA to the current block and returns the
     *         seasoned figure (min of EMA and spot) to price utilization against.
     * @dev MUST be called with the PRE-mutation totalCollateral, BEFORE the caller changes it,
     *      so freshly-deposited liquidity earns only ~elapsed/window residence weight (≈0 within
     *      a block) and cannot cheapen the fee. Returning min(EMA, spot) also defends the mirror
     *      case: after a withdrawal the EMA lags high, so spot (the real, lower backing) wins.
     *      Storage lives in SwapCore; this runs under DELEGATECALL on the slot it is handed.
     *      The blend itself lives in SwapFormulas.projectUtilAvg, shared read-only by the Views
     *      preview so the charged and quoted fees cannot drift.
     * @param acc The market's accumulator slot
     * @param spotTotal Current pool.totalCollateral (pre-mutation)
     * @param window EMA horizon in seconds
     * @return seasonedTotal min(EMA, spotTotal)
     */
    function accrueUtilAvg(
        Types.UtilAccumulator storage acc,
        uint256 spotTotal,
        uint256 window
    ) public returns (uint256 seasonedTotal) {
        uint256 avg = SwapFormulas.projectUtilAvg(
            acc.avgTotalCollateral,
            acc.lastUpdate,
            spotTotal,
            window,
            block.timestamp
        );
        acc.avgTotalCollateral = avg;
        acc.lastUpdate = uint64(block.timestamp);
        return avg < spotTotal ? avg : spotTotal;
    }

    /**
     * @notice Prices the integral utilization fee against seasoned (EMA) liquidity instead of
     *         spot, neutralizing JIT-deposit fee suppression.
     * @dev buySwap does not mutate totalCollateral, so this is accrue-and-read: it persists the
     *      seasoned EMA via accrueUtilAvg, then defers the pricing to SwapFormulas.seasonedUtilizationFee
     *      (the same pure core the Views preview runs read-only). Spot liquidity still governs capacity
     *      upstream (validateSwapParams / E508) — fresh deposits enable volume immediately, they just
     *      don't lower the fee until seasoned.
     * @param acc The market's accumulator slot
     * @param market The market (pool + fee-curve params + term + leverage)
     * @param notionalAmount Trade notional in token decimals
     * @param baseRate Base rate in WAD (signed)
     * @param window EMA horizon in seconds
     * @return utilizationFee Fee rate in WAD
     */
    function seasonedUtilizationFee(
        Types.UtilAccumulator storage acc,
        Types.Market storage market,
        uint256 notionalAmount,
        int256 baseRate,
        uint256 window
    ) public returns (uint256 utilizationFee) {
        Types.Pool storage pool = market.pool;
        uint256 seasonedTotalColl = accrueUtilAvg(acc, pool.totalCollateral, window);
        return SwapFormulas.seasonedUtilizationFee(
            seasonedTotalColl,
            pool.lockedCollateral,
            notionalAmount,
            baseRate,
            market.swapTerm,
            market.leverageMultiplier,
            market.utilFeeSlopeWad,
            market.kinkUtilization,
            market.maxKinkFeeWad
        );
    }

    /// @dev Emitted when a buyer transfer fails and collateral is escrowed for later claim
    event BuyerTransferFailed(bytes32 indexed swapId, address indexed recipient, uint256 amount);

    /// @dev Mirrors SwapEvents declarations so the library can emit them under SwapCore's address
    event ProtocolFeeCollected(bytes32 indexed marketId, address indexed buyer, uint256 feeAmount);
    event CreatorFeeCollected(bytes32 indexed marketId, address indexed creator, uint256 feeAmount);
    event ProtocolFeeForegone(bytes32 indexed marketId, address indexed payer, uint256 amount);
    event ExpiryIndexExtrapolated(
        bytes32 indexed swapId,
        address indexed oracle,
        uint256 expiryTime,
        uint256 lastUpdate,
        uint256 expiryIndex
    );
    event MarketAdminChange(bytes32 indexed marketId, string controlType, bool isPaused);
    event EarlyExitGainCapped(bytes32 indexed marketId);
    // EarlyExitValueVested / LiquidationValueVested are declared and emitted in PoolInternalsLib now.

    /**
     * @notice Attempts to transfer tokens to a buyer, escrowing for later claim if the transfer
     *         fails for any reason (e.g. recipient blacklisted, token paused).
     * @dev Precondition: `token.transfer` does not hand control to the recipient. Gas is forwarded
     *      uncapped and the full returndata is materialized before the escrow write, so a recipient
     *      that runs code inside `transfer()` can revert with a payload too large for this frame to
     *      copy — reverting settlement instead of escrowing. Callback-capable (ERC777-class) swap
     *      tokens are unsupported for that reason; see SCOPE_ASSUMPTIONS.md §ERC20 Swap Tokens.
     * @param token The ERC20 token to transfer
     * @param recipient The intended recipient (swap.userAddress)
     * @param amount The amount to transfer
     * @param swapId The swap ID to key the escrow entry
     * @param escrowedCollateral The escrow mapping to write to if transfer fails
     * @return transferred True if the buyer received the tokens, false if escrowed
     */
    function _transferOrEscrow(
        IERC20 token,
        address recipient,
        uint256 amount,
        bytes32 swapId,
        mapping(bytes32 => uint256) storage escrowedCollateral
    ) internal returns (bool transferred) {
        // Low-level call to handle non-standard ERC20s (e.g. USDT returns no data).
        // Solidity try/catch with typed returns reverts on ABI decode when return data
        // is empty — that decode failure is NOT caught by catch, bypassing escrow.
        // Raw call + manual check mirrors OpenZeppelin SafeERC20._callOptionalReturn.
        (bool success, bytes memory returndata) = address(token).call(
            abi.encodeWithSelector(IERC20.transfer.selector, recipient, amount)
        );

        if (success && (returndata.length == 0 || (returndata.length >= 32 && abi.decode(returndata, (bool))))) {
            return true;
        }

        // Transfer failed — escrow for buyer to claim later.
        escrowedCollateral[swapId] = amount;
        emit BuyerTransferFailed(swapId, recipient, amount);
        return false;
    }

    // ============ Oracle Helpers ============

    /**
     * @notice Gets the reference rate from the oracle (supports negative rates)
     * @param oracleAddress The oracle address for the ref rate
     * @return The reference rate in WAD (18 decimals), can be negative
     */
    function getOracleRate(address oracleAddress) public view returns (int256) {
        if (oracleAddress == address(0)) revert Errors.E609();
        (int256 rate, bool isValid) = IRateOracle(oracleAddress).getRate();
        if (!isValid) revert Errors.E610();

        uint8 decimals = IRateOracle(oracleAddress).decimals();
        return normalizeToWadSigned(rate, decimals);
    }

    /**
     * @notice Gets the tenor-specific base rate from a base rate oracle, normalized to WAD
     * @param oracleAddress The base rate oracle address
     * @param tenorSeconds The remaining tenor in seconds
     * @return The base rate in WAD (18 decimals), can be negative
     */
    function getBaseRateOracle(address oracleAddress, uint256 tenorSeconds) public view returns (int256) {
        (int256 rate, bool isValid) = ITenorRateOracle(oracleAddress).getRateByTenor(tenorSeconds);
        if (!isValid) revert Errors.E611();

        uint8 decimals = ITenorRateOracle(oracleAddress).decimals();
        return normalizeToWadSigned(rate, decimals);
    }

    /// @notice Best-effort current base-rate quote, used only to mark the fair leg of the liquidation
    ///         vesting jump. Returns `(fallbackRate, false)` on a stale (isValid == false) or reverting
    ///         base oracle — or a negative quote on a Cumulative market, the regime every other consumer
    ///         rejects with E512 — so a permissionless liquidation can never be bricked by it. When the
    ///         oracle is healthy (`isLive == true`) the quote matches getPoolSharePrice's projected leg,
    ///         keeping the withheld amount aligned with the share-price discontinuity even after the base
    ///         rate moved.
    /// @dev The `isLive` flag exists because the entry-rate fallback is NOT a conservative bound on the
    ///      current marginal mark: after rates move it can over-mark the fair leg, understate the jump,
    ///      and skip the reserve. Callers must fail closed on gain recognition when `isLive` is
    ///      false rather than valuing the jump off `fallbackRate`; see PoolInternalsLib.vestSettlementJump.
    ///      getRateByTenor and decimals() are SEPARATE external calls, and a try's success block is NOT
    ///      itself protected (a revert there propagates) — so decimals() gets its own guard rather than
    ///      riding the getRateByTenor success path. Normalization self-guards: market creation never probes
    ///      the base slot's decimals, so tryNormalizeRateInBounds' own cap is the only one on this path —
    ///      unlike getBaseRateOracle and getBaseRateOracleBatch, which normalize unbounded. Callers pass
    ///      `swap.baseRate` as `fallbackRate`, which E512 guarantees non-negative on Cumulative markets.
    /// @return rate The live WAD quote when `isLive`, else `fallbackRate` (an untrusted placeholder).
    /// @return isLive True only when a fresh, in-bounds, convention-valid base quote was read.
    function tryBaseRateOracle(
        address oracleAddress,
        uint256 tenorSeconds,
        int256 fallbackRate,
        Types.RateConvention convention
    ) internal view returns (int256 rate, bool isLive) {
        try ITenorRateOracle(oracleAddress).getRateByTenor(tenorSeconds) returns (int256 quoted, bool isValid) {
            if (!isValid) return (fallbackRate, false);
            try ITenorRateOracle(oracleAddress).decimals() returns (uint8 dec) {
                // Fail-soft normalize: a revert in this success block escapes both catches, so an
                // out-of-range quote must return the fallback rather than brick the liquidation.
                (int256 wadRate, bool ok) = tryNormalizeRateInBounds(quoted, dec);
                if (!ok) return (fallbackRate, false);
                if (wadRate < 0 && convention == Types.RateConvention.Cumulative) return (fallbackRate, false);
                return (wadRate, true);
            } catch {
                return (fallbackRate, false);
            }
        } catch {
            return (fallbackRate, false);
        }
    }

    /**
     * @notice Batch variant — fetches interpolated rates for multiple tenors in a single external call.
     * @dev Saves gas by amortising the CALL opcode, staleness check, storage reads, and decimals() call.
     * @param oracleAddress The base rate oracle address
     * @param tenors Array of tenor durations in seconds
     * @return rates Array of normalized rates in WAD (18 decimals)
     */
    function getBaseRateOracleBatch(
        address oracleAddress,
        uint256[] memory tenors
    ) public view returns (int256[] memory rates) {
        bool isValid;
        (rates, isValid) = ITenorRateOracle(oracleAddress).getRates(tenors);
        if (!isValid) revert Errors.E611();
        // Defends downstream indexed access against an oracle that returns a short array.
        if (rates.length != tenors.length) revert Errors.E611();

        uint8 dec = ITenorRateOracle(oracleAddress).decimals();
        if (dec != 18) {
            for (uint256 i = 0; i < rates.length; i++) {
                rates[i] = normalizeToWadSigned(rates[i], dec);
            }
        }
    }

    /**
     * @notice Rejects a negative projected floating rate on a Cumulative market.
     * @dev A Cumulative reference index is monotone, so the projected floating leg can never be
     *      negative; a negative remaining-tenor base quote is a mispriced or compromised oracle,
     *      not a valid state. buySwap gates the full-term quote at entry with E512 — this is the
     *      same invariant enforced on every remaining-tenor consumer (MtM share price, virtual
     *      share price, early-exit settlement, adapter NAV). Convention-keyed, not rate-type-keyed:
     *      the projected leg is the floating leg for both BUY_FIXED and BUY_FLOATING. Spot and
     *      SpotCompound references can legitimately go negative and are not gated.
     */
    function requireNonNegativeCumulativeRate(int256 rate, Types.RateConvention convention) internal pure {
        if (rate < 0 && convention == Types.RateConvention.Cumulative) revert Errors.E512();
    }

    /**
     * @notice Gets the risk premium rate from an optional oracle, returning 0 if oracle is not set
     * @param oracleAddress The risk premium oracle address (can be address(0))
     * @return The risk premium rate in WAD (18 decimals), or 0 if oracle is not set
     */
    function getRiskPremiumOracleRate(address oracleAddress) public view returns (uint256) {
        if (oracleAddress == address(0)) {
            return 0;
        }

        (int256 rate, bool isValid) = IRateOracle(oracleAddress).getRate();
        if (rate < 0) revert Errors.E612();
        // E605 (risk-premium-specific), matching the market-creation probe's selector for the
        // same riskPremiumOracle.getRate() invalid flag — not the generic stale-oracle E610.
        if (!isValid) revert Errors.E605();

        uint8 decimals = IRateOracle(oracleAddress).decimals();
        return toWad(uint256(rate), decimals);
    }

    // ============ Liquidation ============

    /**
     * @notice Calculates the net obligation for liquidation check based on accrued payments only
     * @param market The market storage reference
     * @param swap The swap position storage reference
     * @param oracleIndex The current reference rate index
     * @return netObligation The net settlement amount
     * @return buyerOwes Whether the buyer owes the net amount
     */
    function calculateLiquidationObligation(
        Types.Market storage market,
        Types.SwapPosition storage swap,
        uint256 oracleIndex,
        Types.RateConvention convention
    ) internal view returns (uint256 netObligation, bool buyerOwes, int256 floatingRate) {
        // Calculate time elapsed since swap opened
        uint256 swapDuration = block.timestamp - swap.entryTimestamp;

        // Zero duration (same-block query) — no rate movement, not liquidatable
        if (swapDuration == 0) return (0, false, 0);

        // Derive current floating rate from index (can be negative)
        floatingRate = SwapFormulas.deriveRateFromIndex(
            swap.entryFloatingIndex,
            oracleIndex,
            swapDuration,
            convention
        );

        // Calculate accrued payments to date (no projected remaining payments). On the Cumulative
        // BUY_FIXED side the fixed leg accrues on the compounded curve, matching the convex floating
        // leg, so a fairly priced swap is not flagged liquidatable before maturity (see
        // _calculateAccruedPayments).
        (int256 accruedFixedPayment, int256 accruedFloatingPayment) = _calculateAccruedPayments(
            market,
            swap,
            swapDuration,
            floatingRate,
            convention
        );

        // calculateNetObligation now returns (netObligation, buyerOwes) directly
        (netObligation, buyerOwes) = SwapFormulas.calculateNetObligation(accruedFixedPayment, accruedFloatingPayment);

        // Adjust buyerOwes based on market type
        // For BUY_FIXED: buyer pays fixed, receives floating -> buyerOwes if fixed > floating
        // For BUY_FLOATING: buyer pays floating, receives fixed -> buyerOwes if floating > fixed
        if (market.rateType == Types.RateType.BUY_FLOATING) {
            buyerOwes = !buyerOwes;
        }
    }

    /**
     * @notice Checks if a swap position is liquidatable and which party is liquidatable
     * @dev Liquidation is based on accrued payments only, not projected future payments
     * @param swapId The swap identifier
     * @param market The market storage reference
     * @param swapPositions Mapping of swap positions
     * @param oracleIndex The current reference rate index
     * @return isBuyerLiquidatable True if buyer is the liquidatable party
     * @return isPoolLiquidatable True if pool is the liquidatable party
     * @return liquidatorReward The amount the liquidator will receive as incentive
     */
    function isSwapLiquidatable(
        bytes32 swapId,
        Types.Market storage market,
        mapping(bytes32 => Types.SwapPosition) storage swapPositions,
        uint256 oracleIndex,
        Types.RateConvention convention
    ) internal view returns (bool isBuyerLiquidatable, bool isPoolLiquidatable, uint256 liquidatorReward, int256 floatingRate) {
        Types.SwapPosition storage swap = swapPositions[swapId];

        // Cannot liquidate settled swaps
        if (swap.settled) return (false, false, 0, 0);

        // Cannot liquidate expired swaps (they should be settled normally)
        uint256 swapExpiry = swap.entryTimestamp + market.swapTerm;
        if (block.timestamp >= swapExpiry) return (false, false, 0, 0);

        // Calculate net obligation based on accrued payments only
        uint256 netObligation;
        bool buyerOwes;
        (netObligation, buyerOwes, floatingRate) = calculateLiquidationObligation(market, swap, oracleIndex, convention);

        // Check if obligation exceeds available collateral
        // All values are in swap token decimals

        if (buyerOwes) {
            uint256 swapCollateral = swap.collateralBalance;
            // Liquidation bounty is prefunded by buyer (separate from collateralBalance),
            // so trigger threshold is full collateral — no carve-out needed.
            liquidatorReward = swap.liquidationBounty;
            isBuyerLiquidatable = netObligation >= swapCollateral;
            isPoolLiquidatable = false;

            // Clear reward if not liquidatable
            if (!isBuyerLiquidatable) {
                liquidatorReward = 0;
            }
        } else {
            // Pool owes - trigger liquidation early (same logic as buyer side)
            uint256 swapPoolCollateralBacking = swap.poolCollateralBacking;
            // Calculate liquidator reward first, then derive threshold to align gate with payout.
            liquidatorReward = (swapPoolCollateralBacking * market.liquidationIncentive) / WAD;
            uint256 triggerThreshold = swapPoolCollateralBacking - liquidatorReward;
            isBuyerLiquidatable = false;
            isPoolLiquidatable = netObligation >= triggerThreshold;

            // Clear reward if not liquidatable
            if (!isPoolLiquidatable) {
                liquidatorReward = 0;
            }
        }
    }

    /**
     * @notice Liquidates a swap position, paying the liquidator an incentive from the
     *         liquidated party's collateral and transferring the remainder to the counterparty
     * @dev Liquidation is based on accrued payments only, not projected future payments
     * @param swapId The swap identifier
     * @param market The market storage reference
     * @param swapPositions Mapping of swap positions
     * @param buckets Mapping of market buckets (swap is removed from its bucket)
     * @param liquidator The address of the liquidator who will receive the incentive
     * @param oracleIndex The current reference rate index
     * @param escrowedCollateral Mapping to store escrowed collateral if buyer transfer fails
     * @return isBuyerLiquidatable True if the buyer was the liquidated party
     * @return isPoolLiquidatable True if the pool was the liquidated party
     * @return buyerCollateralReleased Amount of buyer collateral released (0 if buyer was liquidated)
     * @return lpCollateralReleased Gross locked LP backing cleared (equals the pool.lockedCollateral reduction)
     * @return amountSettled Net amount transferred from liquidated party to counterparty
     * @return floatingRate The floating rate that drove the liquidation decision
     * @return collateralZeroed True if a pool-side liquidation drained pool collateral to zero
     * @return liquidatorReward Amount transferred to the liquidator (prefunded bounty on a
     *         buyer-side liquidation; incentive carved from the gross LP backing on pool-side)
     */
    function liquidateSwap(
        bytes32 swapId,
        Types.Market storage market,
        mapping(bytes32 => Types.SwapPosition) storage swapPositions,
        mapping(uint256 => Types.Bucket) storage buckets,
        address liquidator,
        uint256 oracleIndex,
        mapping(bytes32 => uint256) storage escrowedCollateral,
        Types.RateConvention convention,
        Types.VestingReserve storage vesting,
        bool marketHasExpiredUnsettled
    )
        public
        returns (
            bool isBuyerLiquidatable,
            bool isPoolLiquidatable,
            uint256 buyerCollateralReleased,
            uint256 lpCollateralReleased,
            uint256 amountSettled,
            int256 floatingRate,
            bool collateralZeroed,
            uint256 liquidatorReward
        )
    {
        Types.SwapPosition storage swap = swapPositions[swapId];

        // Check if liquidatable and get liquidator reward
        (isBuyerLiquidatable, isPoolLiquidatable, liquidatorReward, floatingRate) = isSwapLiquidatable(
            swapId,
            market,
            swapPositions,
            oracleIndex,
            convention
        );
        if (!isBuyerLiquidatable && !isPoolLiquidatable) revert Errors.E507();

        Types.Pool storage pool = market.pool;
        address swapToken = market.swapToken;

        // EFFECTS: Update all state before external calls (CEI pattern)
        // Save original collateral values before liquidation modifies them (for bucket collateral tracking)
        uint256 originalBuyerCollateral = swap.collateralBalance;
        uint256 originalPoolBacking = swap.poolCollateralBacking;

        // Prepare transfer amounts
        uint256 liquidatorTransfer = liquidatorReward;
        uint256 buyerTransfer = 0;

        // Realized change to pool NAV (totalCollateral), signed. Feeds the gain-side vesting hook
        // below: buyer-side is a pure increase, pool-side a decrease.
        int256 realizedNavChange = 0;

        // Update state based on who is being liquidated
        if (isBuyerLiquidatable) {
            // Buyer is liquidated: liquidator gets prefunded bounty, pool gets ALL buyer collateral
            uint256 collateralToPool = swap.collateralBalance;

            // Zero buyer state (collateral goes to pool, bounty goes to liquidator)
            swap.collateralBalance = 0;
            swap.liquidationBounty = 0;

            // Apply buyer collateral to pool state (inline _transferBuyerCollateralToPool
            // logic). Pure increase, so it never zeroes the pool - collateralZeroed stays
            // false on the buyer-liquidation path.
            _applyPoolValueChanges(pool, collateralToPool, 0);
            realizedNavChange = SwapFormulas.safeCast(collateralToPool);

            // Release pool backing back to pool
            uint256 poolBacking = swap.poolCollateralBacking;
            if (poolBacking > 0) {
                _applyLockedCollateralReduction(pool, poolBacking);
                swap.poolCollateralBacking = 0;
            }

            // Settlement data: buyer collateral went to pool, bounty to liquidator, pool backing released
            buyerCollateralReleased = 0; // buyer gets nothing
            lpCollateralReleased = poolBacking;
            amountSettled = collateralToPool; // amount that went to pool
        } else {
            // Pool is liquidated: liquidator gets incentive, buyer gets the rest of pool's backing
            uint256 poolBacking = swap.poolCollateralBacking;
            uint256 collateralToBuyer = poolBacking - liquidatorReward;

            // Apply pool collateral transfer to buyer (inline _transferPoolCollateralToBuyer
            // logic). Capture the zeroed flag: a pool-side liquidation can drain the pool's
            // totalCollateral to zero, which must surface PoolCollateralZeroed just like a
            // pool-underwater settlement does.
            collateralZeroed = _applyPoolValueChanges(pool, 0, poolBacking);
            _applyLockedCollateralReduction(pool, poolBacking);
            realizedNavChange = -SwapFormulas.safeCast(poolBacking);

            // Update swap state
            swap.poolCollateralBacking = 0;
            buyerTransfer = collateralToBuyer;

            // Return buyer's original collateral + prefunded bounty (buyer wasn't liquidated)
            buyerTransfer += swap.collateralBalance + swap.liquidationBounty;
            swap.collateralBalance = 0;
            swap.liquidationBounty = 0;

            // Settlement data: buyer gets their collateral + bounty + pool's backing minus liquidator reward
            buyerCollateralReleased = buyerTransfer;
            lpCollateralReleased = poolBacking; // gross unlock; the buyer payout + liquidator reward consumed all of it
            amountSettled = collateralToBuyer; // net amount from pool to buyer
        }

        // Finalize the settlement
        swap.settled = true;

        // Remove swap from bucket aggregation
        removeSwapFromBucket(buckets, swap, market, originalBuyerCollateral, originalPoolBacking, convention);

        // Gain-side NAV-crystallization guard (mirrors settleSwap's early-exit vesting). A buyer-side
        // liquidation realizes the full buyer collateral into the pool. The trigger is accrued-only
        // (isSwapLiquidatable), so by the time it fires BOTH marginal marks are typically pinned at
        // the swap's collateral cap and the jump is ~0; the vest binds only when a marginal mark
        // sits below the realized collateral (a recently-reversed projected leg pulling fair under
        // the cap, or bucket netting placing the marginal mark below the per-swap trigger). Crediting
        // that excess straight to totalCollateral would let a share minted an instant earlier skim it
        // after the profit-vest window — divert it into the vesting reserve (held out of NAV) and
        // stream it back over the canceled remaining term, keeping the transactable (mint/burn-basis)
        // share prices continuous across the liquidation. A pool-side liquidation is a NAV decrease,
        // so jump <= 0 and this no-ops. Note this reserve is orthogonal to utilization-fee seasoning:
        // the diverted value stays inside pool.totalCollateral (it is only withheld from NAV reads),
        // so the utilization accumulator still sees the full jump — which is why
        // SwapCore.liquidateSwap accrues it on the pre-mutation total before calling in.
        //
        // projectedRate is the live base-rate quote for the remaining tenor — the same leg
        // getPoolSharePrice projects — so the withheld amount tracks the share-price discontinuity even
        // when the base rate has moved since entry (the exact case that reverses the remaining leg and
        // opens the gap). The read is best-effort: a stale/broken base oracle can never brick a
        // permissionless liquidation. The entry-rate fallback is NOT a conservative mark, so when the
        // quote is not live (`baseQuoteLive == false`) the vesting hook ignores `projectedRate` and marks
        // the swap at the lowest fair mark its side can reach (see PoolInternalsLib.vestSettlementJump).
        // effectiveIndex is the just-refreshed reference index (liquidation only fires on an active swap,
        // so remaining > 0).
        (int256 projectedBaseRate, bool baseQuoteLive) = tryBaseRateOracle(
            market.baseSwapRateOracle,
            (swap.entryTimestamp + market.swapTerm) - block.timestamp,
            swap.baseRate,
            convention
        );
        PoolInternalsLib.vestSettlementJump(
            vesting, market, swap, pool, buckets, convention, swapId,
            PoolInternalsLib.EarlyExitVestCtx({
                projectedRate: projectedBaseRate,
                effectiveIndex: oracleIndex,
                realizedNavChange: realizedNavChange,
                originalBuyerCollateral: originalBuyerCollateral,
                originalPoolBacking: originalPoolBacking,
                bucketId: storedSwapBucketId(swap, market, convention),
                compoundAccrued: compoundedAccrualBasis(convention, market.rateType),
                baseQuoteLive: baseQuoteLive,
                marketHasExpiredUnsettled: marketHasExpiredUnsettled
            }),
            true
        );

        // INTERACTIONS: All external calls last (CEI pattern)
        // Transfer liquidator incentive
        if (liquidatorTransfer > 0) {
            IERC20(swapToken).safeTransfer(liquidator, liquidatorTransfer);
        }

        // Transfer to buyer if pool was liquidated, or escrow for later claim if recipient can't receive
        if (buyerTransfer > 0) {
            bool transferred = _transferOrEscrow(IERC20(swapToken), swap.userAddress, buyerTransfer, swapId, escrowedCollateral);
            if (!transferred) {
                buyerCollateralReleased = 0;
            }
        }
    }

    // ============ Bucket Operations ============

    /**
     * @notice Calculates the bucket ID for a given timestamp
     * @dev Bucket assignment is INTENTIONALLY deterministic and time-based, not randomized.
     * Buckets group swaps by entry time for efficient P&L aggregation using weighted averages.
     *
     * Security note: While users can technically choose when to enter a swap (and thus which
     * bucket they land in), this does not create a meaningful attack vector because:
     * 1. If rates are stable (predictable swap params), all buckets have similar weighted
     *    averages, so bucket choice has minimal impact on P&L calculations.
     * 2. If rates are volatile (buckets have different averages), the attacker cannot
     *    predict their own swap parameters, making manipulation unreliable.
     * This creates a self-mitigating property where conditions enabling prediction
     * are the same conditions that minimize manipulation impact.
     *
     * Sub-bucketing by entry-rate band: within one time window, the LP-leg entry rate is what
     * determines whether positions win or lose together — and the per-bucket collateral clamp
     * (see NUM_RATE_BANDS) is only exact for cohorts that do. The id is therefore
     * (timeIdx × NUM_RATE_BANDS + rateBand), so opposite-rate positions never share a clamp.
     *
     * @param entryTimestamp The swap's entry timestamp
     * @param lpRate The swap's LP-leg rate (baseRate for both sides — see lpRateOf)
     * @param bucketInterval The time interval for each bucket (in seconds)
     * @param numBuckets The total number of time buckets (time indices cycle via modulo)
     * @return The sub-bucket ID (0 to numBuckets × NUM_RATE_BANDS - 1)
     */
    function getBucketId(
        uint256 entryTimestamp,
        int256 lpRate,
        uint256 bucketInterval,
        uint256 numBuckets,
        Types.RateConvention convention
    ) public pure returns (uint256) {
        if (bucketInterval == 0) revert Errors.E722();
        if (numBuckets == 0) revert Errors.E723();
        return ((entryTimestamp / bucketInterval) % numBuckets) * NUM_RATE_BANDS + rateBandIndex(lpRate, convention);
    }

    /// @notice Entry-rate band for sub-bucket cohorting. Interior bands have geometrically-scaled
    ///         rate width (width ∝ rate, ρ≈1.52), so the within-band clamp residual — and the
    ///         cap-binding fraction of life f = rLo/(leverage·width) — is uniform across bands. The
    ///         two open end caps (≤ 1.5%, and the high cap) are unbounded: opposite-sign same-cap
    ///         swaps can still net past a single clamp — pinned by the BucketRateBands open-cap
    ///         regression, and beyond the rate range a real market reaches. The low cap (band 0)
    ///         holds negatives + (0, 1.5%]: a negative fixed leg is rare (E512 bars it on Cumulative),
    ///         and sub-1.5% base rates are bracketed rather than netted (the ladder floor).
    /// @dev    The ladder is UNIFORM across conventions (market creation is permissionless, so any
    ///         convention can face any oracle's rate regime — a high-rate Cumulative cohort nets in
    ///         (18.5,28] instead of paying the open-cap bracket). The convention parameter is retained
    ///         for caller/ABI stability only; it does not affect the mapping. Which bands a book
    ///         OCCUPIES still differs in practice (E512 bars negative Cumulative fixed legs, so
    ///         Cumulative reaches band 0 only via (0, 1.5%]), but every convention shares the same
    ///         63-sub-bucket occupancy ceiling (see MAX_ACTIVE_WINDOWS).
    /// Sub-band scheme (geometric interior, ρ≈1.52). Fine interior bands priced by NETTING ONLY
    /// (isNarrowBand); the two open caps keep the conservative composition bracket.
    ///   band 0       : lpRate <= 1.5%     (open low cap + negatives)  — BRACKET
    ///   bands 1..6   : (1.5,2.28] (2.28,3.46] (3.46,5.26] (5.26,8] (8,12.15] (12.15,18.5]  — NETTING
    ///   band 7       : (18.5, 28] narrow                              — NETTING
    ///   band 8       : > 28%              (open high cap)             — BRACKET
    /// Widths sized by the cap-binding threshold (spread* = rate/leverage) — see isNarrowBand.
    function rateBandIndex(int256 lpRate, Types.RateConvention) internal pure returns (uint256) {
        if (lpRate <= int256(0.015e18)) return 0; // open low cap: negatives + (0, 1.5%] (sub-floor is bracketed)
        uint256 r = uint256(lpRate);
        if (r <= 0.0228e18) return 1; // (1.5, 2.28]
        if (r <= 0.0346e18) return 2; // (2.28, 3.46]
        if (r <= 0.0526e18) return 3; // (3.46, 5.26]
        if (r <= 0.08e18) return 4; // (5.26, 8]
        if (r <= 0.1215e18) return 5; // (8, 12.15]
        if (r <= 0.185e18) return 6; // (12.15, 18.5]
        if (r <= 0.28e18) return 7; // (18.5, 28] narrow
        return 8; // open high cap
    }

    /// @notice Narrow interior bands price via netting only — the aggregate-clamped netted mark, no
    ///         per-swap-composition bracket. The two open caps (bands 0 and 8) keep the bracket, where
    ///         within-band width is unbounded and the composition envelope is real protection. The
    ///         interior is 1..7, uniform across conventions (see rateBandIndex).
    ///         Geometric widths (∝ rate) hold the cap-binding fraction of life f = rLo/(leverage·width)
    ///         constant across bands: binding needs spread >= rate/leverage, so f = 1/(leverage·(ρ-1))
    ///         ≈ 1/(0.52·leverage) — never binds in-life below ~1.9x and stays in the back half of
    ///         life through ~3.5x; the danger gate re-checks per pricing (and per MARK — a mark whose
    ///         clauses fail brackets alone) regardless. Open-cap pricing
    ///         is EXPENSIVE for a live cohort (an unconditional bracket: a calm 15% book measured
    ///         ~1700bp mint-burn back when 14-18% still open-capped — DbgHighRateOpenCapTax on the
    ///         pre-9-band layout; that cohort now nets in band 6, but the cost shape is what any
    ///         cohort left outside the ladder pays), so the ladder must cover every
    ///         organically reachable rate.
    function isNarrowBand(uint256 bandIndex, Types.RateConvention) internal pure returns (bool) {
        return bandIndex >= 1 && bandIndex <= 7; // bands 0 and 8 are the open caps
    }

    /// @notice The rate the LP leg of a swap is marked at — baseRate for both sides. The same rate
    ///         addSwapToBucket folds into weightedLpRate and the banding key uses, so add/remove/
    ///         valuation all cohort identically. Fees (utilFee/riskPremium) are carried as separate
    ///         weighted moments and re-applied at valuation, so they never widen the directional box.
    function lpRateOf(Types.RateType, Types.SwapPosition memory swap) internal pure returns (int256) {
        return swap.baseRate;
    }

    /// @notice getBucketId for a position still held in storage. Shared by the settlement and
    ///         liquidation vestSettlementJump ctx builds: lpRateOf takes the position by memory, so
    ///         each inlined copy of this expression emits its own SwapPosition storage-to-memory copy.
    function storedSwapBucketId(
        Types.SwapPosition storage swap,
        Types.Market storage market,
        Types.RateConvention convention
    ) internal view returns (uint256) {
        return
            getBucketId(swap.entryTimestamp, lpRateOf(market.rateType, swap), market.bucketInterval, market.numBuckets, convention);
    }

    /// @notice Sets or clears a sub-bucket's bit in the occupancy bitmap (see OCCUPANCY_KEY_BASE).
    function markBucketOccupancy(
        mapping(uint256 => Types.Bucket) storage buckets,
        uint256 bucketId,
        bool occupied
    ) internal {
        Types.Bucket storage word = buckets[OCCUPANCY_KEY_BASE + (bucketId >> 8)];
        uint256 bit = 1 << (bucketId & 0xff);
        uint256 w = word.lpNotional;
        if (occupied) {
            if (w & bit == 0) word.lpNotional = w | bit;
        } else if (w & bit != 0) {
            word.lpNotional = w & ~bit;
        }
    }

    /// @notice Collects the ids of all non-empty sub-buckets from the occupancy words.
    /// @dev `ids` is sized to actual occupancy (a popcount pass over the bitmap), so
    ///      ids.length == count. This avoids allocating the full sub-bucket space
    ///      (numBuckets · NUM_RATE_BANDS, up to 181 · 9 = 1629 sub-buckets) for a market
    ///      that only holds a handful of swaps — a sparse spam campaign pays for what it fills,
    ///      not the address space it could reach.
    function occupiedBucketIds(
        mapping(uint256 => Types.Bucket) storage buckets,
        uint256 numBuckets
    ) internal view returns (uint256[] memory ids, uint256 count) {
        uint256 words = (numBuckets * NUM_RATE_BANDS + 255) >> 8;
        // Pass 1: popcount the occupancy bitmap to size `ids` exactly. Kernighan clear-lowest-set
        // runs in O(set bits) — the same order as the fill pass below, so this adds no asymptotic cost.
        uint256 occupied;
        for (uint256 w = 0; w < words; w++) {
            uint256 word = buckets[OCCUPANCY_KEY_BASE + w].lpNotional;
            while (word != 0) {
                word &= word - 1;
                occupied++;
            }
        }
        ids = new uint256[](occupied);
        // Pass 2: emit ids in ascending order (words ascending, LSB-first within each word).
        for (uint256 w = 0; w < words; w++) {
            uint256 word = buckets[OCCUPANCY_KEY_BASE + w].lpNotional;
            while (word != 0) {
                uint256 lsb = word & (~word + 1);
                ids[count++] = (w << 8) | Math.log2(lsb);
                word ^= lsb;
            }
        }
    }

    /// @notice Maximum number of entries to scan when advancing the expiry queue pointer.
    uint256 public constant MAX_POINTER_ADVANCE = 50;
    /// @notice Advances the expiry queue pointer past consecutive settled/deleted entries.
    /// @dev Bounded to MAX_POINTER_ADVANCE iterations. Deletes passed entries for gas refund.
    function tryAdvanceExpiryPointer(
        bytes32[] storage queue,
        mapping(bytes32 => uint256) storage queuePointer,
        mapping(bytes32 => Types.SwapPosition) storage swapPositions,
        bytes32 marketId
    ) public {
        uint256 ptr = queuePointer[marketId];
        uint256 len = queue.length;
        uint256 advanced = 0;
        while (ptr < len && advanced < MAX_POINTER_ADVANCE) {
            bytes32 sid = queue[ptr];
            if (sid != bytes32(0) && !swapPositions[sid].settled) break;
            delete queue[ptr];
            ptr++;
            advanced++;
        }
        if (advanced > 0) {
            queuePointer[marketId] = ptr;
        }
    }

    /// @notice Attempts an ERC20 transfer without reverting on failure.
    /// @dev Mirrors SafeERC20's return-value handling (accepts non-standard tokens that return no
    ///      data) but catches reverts instead of propagating them, so callers can fall back to a
    ///      refund. Returns false if the token reverts or explicitly returns false.
    function tryTransferToken(address token, address to, uint256 amount) internal returns (bool) {
        (bool success, bytes memory data) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        return success && (data.length == 0 || (data.length >= 32 && abi.decode(data, (bool))));
    }

    /// @notice Splits the upfront protocol fee between the market creator and the protocol multisig.
    /// @dev Single-caller helper kept out of SwapCore for EIP-170 headroom. Both transfers are
    ///      graceful (low-level call): the creator share so a
    ///      reverting/blocked marketOwner can't brick swaps (on failure its share stays with the
    ///      protocol amount), and the protocol share so a multisig that can't receive the token
    ///      (e.g. blacklist) can't brick swaps either. When the protocol share can't be delivered
    ///      it is foregone — refunded to the payer (msg.sender, who just funded it) rather than
    ///      reverting. Runs in SwapCore's context via DELEGATECALL, so transfers move funds held by
    ///      SwapCore, msg.sender is the original buyer, and events log under SwapCore's address.
    /// @param swapToken The market's settlement token
    /// @param marketId The market the swap belongs to (event tagging)
    /// @param buyer The swap owner (onBehalfOf) recorded on ProtocolFeeCollected
    /// @param marketOwner The creator-fee recipient (skipped if zero)
    /// @param protocolMultisig The protocol-fee recipient (happy-path target)
    /// @param protocolFee Total upfront protocol fee already pulled from the buyer
    /// @param creatorFeeShare Creator's share of the protocol fee in WAD (0 = none)
    function distributeProtocolFee(
        address swapToken,
        bytes32 marketId,
        address buyer,
        address marketOwner,
        address protocolMultisig,
        uint256 protocolFee,
        uint256 creatorFeeShare
    ) public {
        if (protocolFee == 0) return;
        uint256 protocolAmount = protocolFee;

        if (creatorFeeShare > 0 && marketOwner != address(0)) {
            uint256 creatorAmount = (protocolFee * creatorFeeShare) / SwapFormulas.WAD;
            // Graceful: a blocked/reverting marketOwner doesn't brick swaps; on failure the
            // share stays with the protocol amount below.
            if (creatorAmount > 0 && tryTransferToken(swapToken, marketOwner, creatorAmount)) {
                protocolAmount -= creatorAmount;
                emit CreatorFeeCollected(marketId, marketOwner, creatorAmount);
            }
        }

        if (protocolAmount > 0 && !tryTransferToken(swapToken, protocolMultisig, protocolAmount)) {
            // Multisig can't receive (e.g. blacklisted) — forego the protocol share by refunding
            // it to the payer rather than reverting the swap. The payer just funded the pull, so
            // for a standard blacklisting token they can receive the refund.
            IERC20(swapToken).safeTransfer(msg.sender, protocolAmount);
            emit ProtocolFeeForegone(marketId, msg.sender, protocolAmount);
            return;
        }
        // Net of any creator share delivered above — summing ProtocolFeeCollected +
        // CreatorFeeCollected reconstructs the gross fee without double-counting.
        emit ProtocolFeeCollected(marketId, buyer, protocolAmount);
    }

    /// @notice Pulls a market-creation ERC20 fee from the payer and delivers it to the multisig,
    ///         foregoing (refunding the payer) if the multisig can't receive it.
    /// @dev The fee is pulled into SwapCore first — a reverting pull (insufficient funds/allowance)
    ///      still blocks creation, so the fee can't be dodged. Because the fee is then forwarded or
    ///      refunded at its nominal amount, a non-standard (fee-on-transfer / down-rebasing) token
    ///      that delivers less than `feeAmount` would make up the difference from SwapCore's other
    ///      holdings of that token — so we measure the actual receipt and revert (E152) if it isn't
    ///      exactly `feeAmount`. This never fires for a standard ERC20 (the fee token is admin-set);
    ///      it fails closed on a misconfigured non-standard token instead of leaking funds.
    ///      Delivery to the multisig is graceful; on failure (e.g. blacklist) the fee is refunded to
    ///      the payer rather than reverting. Runs via DELEGATECALL, so funds move through SwapCore.
    ///      Returns whether the multisig received the fee (caller emits the appropriate event).
    ///      Fee-token assumptions: `feeToken` is governance-configured (Admin.queueMarketCreationFee,
    ///      behind FEE_RATE_TIMELOCK) and is therefore trusted to be a standard ERC20 with predictable,
    ///      bounded-gas `transfer()`. Two consequences follow from the graceful delivery. First, a token
    ///      with unusually expensive transfer logic lets a creator exploit the 63/64 gas-forwarding rule:
    ///      they can supply just enough gas for `tryTransferToken` to run out of it while the refund path
    ///      still completes, so the fee is foregone. Second, a token-level pause, or a blacklist authority
    ///      over `protocolMultisig`, blocks delivery the same way. In both cases market creation succeeds
    ///      with the fee refunded rather than collected. That fail-open is deliberate — creation must not
    ///      be brickable by a fee token the multisig cannot receive — and every occurrence is signalled
    ///      on-chain by the caller's `MarketCreationFeeForegone` event, so foregone fees stay auditable.
    /// @param feeToken The ERC20 creation-fee token
    /// @param payer The market creator paying the fee
    /// @param protocolMultisig The fee recipient
    /// @param feeAmount The fee amount
    /// @return delivered True if the multisig received the fee; false if it was refunded
    function deliverCreationFeeOrRefund(
        address feeToken,
        address payer,
        address protocolMultisig,
        uint256 feeAmount
    ) public returns (bool delivered) {
        uint256 balBefore = IERC20(feeToken).balanceOf(address(this));
        IERC20(feeToken).safeTransferFrom(payer, address(this), feeAmount);
        if (IERC20(feeToken).balanceOf(address(this)) - balBefore != feeAmount) revert Errors.E152();
        if (tryTransferToken(feeToken, protocolMultisig, feeAmount)) return true;
        IERC20(feeToken).safeTransfer(payer, feeAmount);
        return false;
    }

    /// @notice Loads a bucket's HOT fields (everything the mint/burn valuation reads) from storage
    ///         into memory, deliberately SKIPPING the removal-only certified-tightening moments
    ///         (weightedLpRateSq / weightedIndexSq / minMemberNotional / sumNotionalSq /
    ///         weightedFeeSq / weightedCapSurplus / weightedCapSurplusSq). Those are consumed ONLY
    ///         by PoolInternalsLib.certifiedBoxTighten on the remove path — never by the
    ///         O(occupied) valuation scan — so a full-struct copy cold-loads those slots per
    ///         bucket for nothing (× the E729 occupancy ceiling). The returned struct carries 0
    ///         for them.
    /// @dev    INVARIANT: no scan-side valuation may read those fields off a bucket loaded here.
    ///         Locked by BucketHotCopyDifferential.t.sol, which fuzzes every field and asserts the
    ///         mint/anchor/burn marks are identical whether valued from a full copy or this hot copy —
    ///         so a hot field later added to Types.Bucket but forgotten below fails CI, not settlement.
    function copyBucketHot(Types.Bucket storage b, Types.RateConvention convention, bool compound, bool valuationOnly)
        internal
        view
        returns (Types.Bucket memory m)
    {
        m.lpNotional = b.lpNotional;
        m.weightedLpRate = b.weightedLpRate;
        m.weightedEntryTime = b.weightedEntryTime;
        m.weightedUtilFee = b.weightedUtilFee;
        m.weightedRiskPremium = b.weightedRiskPremium;
        m.totalBuyerCollateral = b.totalBuyerCollateral;
        m.totalPoolBacking = b.totalPoolBacking;
        m.weightedFeeTime = b.weightedFeeTime;
        // weightedRateTime feeds BOTH covariance corrections (compound via _fixedLegConvexityCorrection,
        // straight-line via the !compound branch), so it is read for every convention — always copied.
        m.weightedRateTime = b.weightedRateTime;
        // weightedTimeSq feeds nettingMargin's Var(t) on EVERY netted multi-member bucket (all
        // conventions), not just the compound convexity correction — always copied.
        m.weightedTimeSq = b.weightedTimeSq;
        m.minLpRate = b.minLpRate;
        m.maxLpRate = b.maxLpRate;
        m.minEntryIndex = b.minEntryIndex;
        m.maxEntryIndex = b.maxEntryIndex;
        m.memberCount = b.memberCount;
        m.minFeeSum = b.minFeeSum;
        m.maxFeeSum = b.maxFeeSum;
        m.minEntryTime = b.minEntryTime;
        m.maxEntryTime = b.maxEntryTime;
        // One packed slot: minCapSurplus feeds the buyer-cap reconstruction (decodeBoxes → the
        // box-min caps and the coupled overshoot fold), so the pair is hot.
        m.minCapSurplus = b.minCapSurplus;
        m.maxCapSurplus = b.maxCapSurplus;
        // Convention-scoped cold-SLOAD trim on the pure-READ valuation path (valuationOnly=true): the
        // valuation reads each index moment on exactly one convention (calculateBucketNettedDual's
        // avgEntryIndex switch + the netting-eligibility gate) and weightedRateSq only when the base leg
        // compounds. Leaving an unread slot at its memory-zero default is bit-identical because the
        // consuming branch is never taken for that convention. The mutate-then-value path (virtual
        // settlement) passes valuationOnly=false: _virtuallyRemoveSwap decrements every moment, so all
        // are copied there. SKIPPED for both in addition to the removal-only moments the @notice
        // lists.
        if (!valuationOnly || convention != Types.RateConvention.SpotRate) {
            // Harmonic moment: Cumulative mean + SpotCompound presence guard. SpotRate values off the
            // arithmetic moment (weightedEntryIndex) and never reads this on the valuation path.
            m.weightedInverseIndex = b.weightedInverseIndex;
        }
        if (!valuationOnly || convention == Types.RateConvention.SpotRate) {
            m.weightedEntryIndex = b.weightedEntryIndex; // arithmetic moment: SpotRate netting only
        }
        if (!valuationOnly || convention == Types.RateConvention.SpotCompoundRate) {
            m.weightedLnIndex = b.weightedLnIndex; // log moment: SpotCompound geometric netting only
        }
        if (!valuationOnly || compound) {
            // _fixedLegConvexityCorrection (Cumulative BUY_FIXED) is the sole reader of weightedRateSq.
            m.weightedRateSq = b.weightedRateSq;
        }
    }

    /**
     * @notice Adds a swap to the appropriate bucket based on entry timestamp
     * @param buckets The mapping of bucket ID to Bucket
     * @param swap The swap position to add
     * @param market The market containing bucket parameters
     * @param convention The reference oracle's rate convention (immutable per oracle, E607 — so
     *        add/remove always agree on the conditional weightedLnIndex maintenance)
     */
    function addSwapToBucket(
        mapping(uint256 => Types.Bucket) storage buckets,
        Types.SwapPosition memory swap,
        Types.Market storage market,
        Types.RateConvention convention
    ) public {
        int256 lpRate = lpRateOf(market.rateType, swap);
        uint256 bucketId = getBucketId(swap.entryTimestamp, lpRate, market.bucketInterval, market.numBuckets, convention);
        Types.Bucket storage bucket = buckets[bucketId];
        bool opening = bucket.lpNotional == 0;
        if (opening) markBucketOccupancy(buckets, bucketId, true);

        // Value boxes: reset to point values on (re)open, widen otherwise. Checked casts — see the
        // INVARIANT note on Types.Bucket; a value outside these enormous ranges reverts the buy.
        {
            int128 rate128 = SafeCast.toInt128(lpRate);
            uint112 idx112 = SafeCast.toUint112(swap.entryFloatingIndex);
            // ONE merged fee axis: the member's (utilFee + riskPremium) SUM — see Types.Bucket.
            uint128 feeSum128 = SafeCast.toUint128(swap.utilFee + swap.riskPremium);
            uint40 time40 = SafeCast.toUint40(swap.entryTimestamp);
            if (opening) {
                bucket.minLpRate = rate128;
                bucket.maxLpRate = rate128;
                bucket.minEntryIndex = idx112;
                bucket.maxEntryIndex = idx112;
                bucket.minFeeSum = feeSum128;
                bucket.maxFeeSum = feeSum128;
                bucket.minEntryTime = time40;
                bucket.maxEntryTime = time40;
                bucket.memberCount = 1;
            } else {
                if (rate128 < bucket.minLpRate) bucket.minLpRate = rate128;
                if (rate128 > bucket.maxLpRate) bucket.maxLpRate = rate128;
                if (idx112 < bucket.minEntryIndex) bucket.minEntryIndex = idx112;
                if (idx112 > bucket.maxEntryIndex) bucket.maxEntryIndex = idx112;
                if (feeSum128 < bucket.minFeeSum) bucket.minFeeSum = feeSum128;
                if (feeSum128 > bucket.maxFeeSum) bucket.maxFeeSum = feeSum128;
                if (time40 < bucket.minEntryTime) bucket.minEntryTime = time40;
                if (time40 > bucket.maxEntryTime) bucket.maxEntryTime = time40;
                bucket.memberCount += 1;
            }
        }

        // Add to LP aggregates (LP is counterparty to buyer)
        // BUY_FLOATING settlement uses baseRate for the fixed leg, so MtM must match
        bucket.lpNotional += swap.notionalAmount;
        bucket.weightedLpRate += lpRate * SwapFormulas.safeCast(swap.notionalAmount);

        // Track weighted entry time and inverse index for P&L calculations
        bucket.weightedEntryTime += swap.entryTimestamp * swap.notionalAmount;
        uint256 inverseContribution = Math.mulDiv(swap.notionalAmount, SwapFormulas.INITIAL_INDEX, swap.entryFloatingIndex);
        if (inverseContribution == 0) revert Errors.E728();
        bucket.weightedInverseIndex += inverseContribution;
        // Arithmetic index moment — every convention (anchors certifiedBoxTighten); nets the
        // SpotRate float leg exactly (see Types.Bucket doc). Checked add; entry index fits
        // uint112, so the sum stays far inside uint256.
        bucket.weightedEntryIndex += swap.notionalAmount * swap.entryFloatingIndex;
        if (convention == Types.RateConvention.SpotCompoundRate) {
            // Log index moment — nets the SpotCompound float leg exactly via the geometric mean
            // (see Types.Bucket doc). The shared helper is the ONE definition all maintenance
            // sites use, so removal subtracts exactly what addition added.
            bucket.weightedLnIndex += SwapFormulas.lnIndexMoment(swap.notionalAmount, swap.entryFloatingIndex);
        }

        // Tracked for both market types; consumed by the MTM fee-accrual term.
        bucket.weightedUtilFee += swap.utilFee * swap.notionalAmount;
        bucket.weightedRiskPremium += swap.riskPremium * swap.notionalAmount;
        // Second-moment cross term: exact per-swap fee accrual (no covariance bias).
        bucket.weightedFeeTime +=
            (swap.utilFee + swap.riskPremium) * swap.notionalAmount * swap.entryTimestamp;

        // Second moments of (baseRate, entryTime) for the compounded fixed-leg convexity correction
        // (calculateBucketUnrealizedPnL). Compounded twin of weightedFeeTime. baseRate excludes fees.
        uint256 absRate = SwapFormulas.abs(swap.baseRate);
        bucket.weightedRateSq += Math.mulDiv(swap.notionalAmount, absRate * absRate, WAD);
        bucket.weightedRateTime +=
            swap.baseRate * SwapFormulas.safeCast(swap.notionalAmount * swap.entryTimestamp);
        bucket.weightedTimeSq += swap.notionalAmount * (swap.entryTimestamp * swap.entryTimestamp);

        // Certified-tightening moments (second moments of lpRate/entryIndex/feeSum + min member
        // notional, consumed by certifiedBoxTighten on removal) and the cap-surplus axis (box +
        // moments — derived in the certifier from collateralBalance, which carries the pair-level
        // sizing basis buySwap used). Housed in PoolInternalsLib — the leaf library Utils already
        // links — to keep Utils under the EIP-170 limit without a Utils <-> BucketBoundsLib link
        // cycle; off the hot valuation path (one add per buy).
        PoolInternalsLib.certifiedMomentsOnAdd(
            bucket,
            lpRate,
            swap.notionalAmount,
            swap.entryFloatingIndex,
            swap.utilFee + swap.riskPremium,
            opening,
            swap.collateralBalance,
            market.swapTerm,
            market.leverageMultiplier
        );

        // Track collateral for bucket-level PnL capping
        bucket.totalBuyerCollateral += swap.collateralBalance;
        bucket.totalPoolBacking += swap.poolCollateralBacking;
    }

    /**
     * @notice Removes a swap from its bucket when it settles or is liquidated
     * @param buckets The mapping of bucket ID to Bucket
     * @param swap The swap position to remove
     * @param market The market containing bucket parameters
     * @param originalBuyerCollateral The buyer's collateral at swap entry (before settlement modifies it)
     * @param originalPoolBacking The pool's collateral backing at swap entry (before settlement modifies it)
     */
    function removeSwapFromBucket(
        mapping(uint256 => Types.Bucket) storage buckets,
        Types.SwapPosition memory swap,
        Types.Market storage market,
        uint256 originalBuyerCollateral,
        uint256 originalPoolBacking,
        Types.RateConvention convention
    ) internal {
        int256 lpRate = lpRateOf(market.rateType, swap);
        uint256 bucketId = getBucketId(swap.entryTimestamp, lpRate, market.bucketInterval, market.numBuckets, convention);
        Types.Bucket storage bucket = buckets[bucketId];

        int256 weightedLpRate = lpRate * SwapFormulas.safeCast(swap.notionalAmount);

        // Remove from LP aggregates (with underflow protection for notional)
        if (swap.notionalAmount <= bucket.lpNotional) {
            bucket.lpNotional -= swap.notionalAmount;
        } else {
            bucket.lpNotional = 0;
        }

        // Subtract weighted rate (int256 arithmetic handles negative rates correctly)
        bucket.weightedLpRate -= weightedLpRate;

        // Remove weighted entry time and inverse index (with underflow protection)
        uint256 weightedTime = swap.entryTimestamp * swap.notionalAmount;
        uint256 inverseIndex = Math.mulDiv(swap.notionalAmount, SwapFormulas.INITIAL_INDEX, swap.entryFloatingIndex);

        if (weightedTime <= bucket.weightedEntryTime) {
            bucket.weightedEntryTime -= weightedTime;
        } else {
            bucket.weightedEntryTime = 0;
        }

        if (inverseIndex <= bucket.weightedInverseIndex) {
            bucket.weightedInverseIndex -= inverseIndex;
        } else {
            bucket.weightedInverseIndex = 0;
        }

        // Arithmetic index moment — every convention now (anchors certifiedBoxTighten); mirror of
        // the unconditional add. Clamped subtract for underflow safety.
        uint256 entryIndexMoment = swap.notionalAmount * swap.entryFloatingIndex;
        if (entryIndexMoment <= bucket.weightedEntryIndex) {
            bucket.weightedEntryIndex -= entryIndexMoment;
        } else {
            bucket.weightedEntryIndex = 0;
        }
        if (convention == Types.RateConvention.SpotCompoundRate) {
            // Signed moment: plain checked subtract, no zero-clamp — the contribution is a pure
            // function of immutable swap fields through the shared helper, so removal subtracts
            // exactly what addition added (and a clamp is inexpressible for a legitimately-zero
            // signed value).
            bucket.weightedLnIndex -= SwapFormulas.lnIndexMoment(swap.notionalAmount, swap.entryFloatingIndex);
        }

        // Mirror of addSwapToBucket.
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

            // Mirror the (baseRate, entryTime) second moments (added in addSwapToBucket).
            uint256 absRate = SwapFormulas.abs(swap.baseRate);
            uint256 weightedRateSq = Math.mulDiv(swap.notionalAmount, absRate * absRate, WAD);
            if (weightedRateSq <= bucket.weightedRateSq) {
                bucket.weightedRateSq -= weightedRateSq;
            } else {
                bucket.weightedRateSq = 0;
            }

            // Signed: baseRate may be negative off the compound path (int256 handles the sign).
            bucket.weightedRateTime -=
                swap.baseRate * SwapFormulas.safeCast(swap.notionalAmount * swap.entryTimestamp);

            uint256 weightedTimeSq = swap.notionalAmount * (swap.entryTimestamp * swap.entryTimestamp);
            if (weightedTimeSq <= bucket.weightedTimeSq) {
                bucket.weightedTimeSq -= weightedTimeSq;
            } else {
                bucket.weightedTimeSq = 0;
            }
        }

        // Remove collateral tracking for bucket-level PnL capping
        if (originalBuyerCollateral <= bucket.totalBuyerCollateral) {
            bucket.totalBuyerCollateral -= originalBuyerCollateral;
        } else {
            bucket.totalBuyerCollateral = 0;
        }
        if (originalPoolBacking <= bucket.totalPoolBacking) {
            bucket.totalPoolBacking -= originalPoolBacking;
        } else {
            bucket.totalPoolBacking = 0;
        }

        if (bucket.memberCount > 0) bucket.memberCount -= 1;

        // Last swap out clears the occupancy bit, so valuation loops stay proportional to
        // genuinely occupied sub-buckets. Boxes are zeroed with it — the next add re-opens the
        // bucket and resets them to point values (see addSwapToBucket).
        if (bucket.lpNotional == 0) {
            markBucketOccupancy(buckets, bucketId, false);
            bucket.minLpRate = 0;
            bucket.maxLpRate = 0;
            bucket.minEntryIndex = 0;
            bucket.maxEntryIndex = 0;
            bucket.minFeeSum = 0;
            bucket.maxFeeSum = 0;
            bucket.minEntryTime = 0;
            bucket.maxEntryTime = 0;
            bucket.minCapSurplus = 0;
            bucket.maxCapSurplus = 0;
            bucket.memberCount = 0;
            bucket.minMemberNotional = 0; // reset with the box; next open re-seeds it
            // The Sq subtraction lives in certifiedBoxTighten (survivor branch only), so the
            // emptying removal must flush the last member's squares here — otherwise they leak
            // into the next occupancy cycle and inflate the certified variance forever.
            bucket.weightedLpRateSq = 0;
            bucket.weightedIndexSq = 0;
            bucket.sumNotionalSq = 0;
            bucket.weightedFeeSq = 0;
            bucket.weightedCapSurplus = 0;
            bucket.weightedCapSurplusSq = 0;
            // Signed log moment: exact cancellation should already leave 0 here (lockstep with the
            // harmonic moment), but it has no absent-sentinel and no bracket fallback — a residual
            // would poison the NEXT occupancy cycle's geometric mean silently (netting eligibility
            // keys presence on weightedInverseIndex). Hard-reset so any within-cycle desync cannot
            // outlive the cycle. Unconditional: the slot is already 0 off SpotCompound.
            bucket.weightedLnIndex = 0;
        } else {
            // Subtract the removed swap's certified-tightening second moments, then re-certify the
            // value boxes from the survivors' moments: a departed extreme (settled, early-exited,
            // or LIQUIDATED — the cap-binding corner) no longer taxes the surviving cohort with its
            // ghost corner. Containment-preserving (intersects the stale box) and revert-free — see
            // PoolInternalsLib.certifiedBoxTighten. Runs AFTER the linear-moment subtractions above,
            // which the fee-axis certification relies on (survivor-only μ).
            PoolInternalsLib.certifiedBoxTighten(
                bucket,
                lpRate,
                swap.notionalAmount,
                swap.entryFloatingIndex,
                swap.utilFee + swap.riskPremium,
                originalBuyerCollateral,
                market.swapTerm,
                market.leverageMultiplier
            );
        }
    }

    // ============ Mark-to-Market ============
    //
    // The netted valuation stack (calculateTotalUnrealizedPnL / calculateLpSharePrice /
    // _computeSharePrice / computePoolSharePrice) now lives in BucketBoundsLib alongside the
    // conservative bounds it is the exact-netted counterpart of — one valuation library, and
    // reclaimed Utils EIP-170 headroom. Utils retains only the leaf oracle/bucket helpers those
    // functions call (getFreshIndex, resolveBucketExpiryIndices, getBaseRateOracleBatch,
    // occupiedBucketIds, requireNonNegativeCumulativeRate, compoundedAccrualBasis).

    // ============ View Helpers ============

    /// @notice Net payment obligation for an open swap and which party owes it
    /// @dev Read-only, but not pure: reads storage, calls the reference oracle, and re-enters
    ///      SwapCore via a try/catch self-call. SwapCore wraps this via DELEGATECALL to keep its
    ///      bytecode under the EIP-170 limit. For expired swaps, resolves the historical
    ///      oracle index at expiry; for active swaps, projects forward via getFreshIndex().
    /// @return netAmount The absolute net amount owed (capped by collateral on each side). A settled
    ///         swap returns (0, 1) — but only if it gets that far: the index-resolution prelude runs
    ///         ahead of the settled check and can still revert E450, or propagate getFreshIndex's
    ///         failures (E606/E725 and raw oracle reverts)
    /// @return netRecipient Who would receive the net amount (0 = LP receives, 1 = buyer receives)
    function getSwapNetAmount(
        bytes32 swapId,
        mapping(bytes32 => Types.SwapPosition) storage swapPositions,
        mapping(bytes32 => Types.Market) storage markets,
        RateIndexLib.RateIndex storage rateIndex
    ) public view returns (uint256 netAmount, uint8 netRecipient) {
        Types.SwapPosition storage swap = swapPositions[swapId];
        if (swap.entryTimestamp == 0) revert Errors.E500();
        Types.Market storage market = markets[swap.marketId];
        if (!market.exists) revert Errors.E300();

        uint256 timeElapsedSinceSwapOpened = block.timestamp - swap.entryTimestamp;
        if (timeElapsedSinceSwapOpened == 0) {
            return (0, 1);
        }

        uint256 timeElapsed;
        uint256 swapExpiry = swap.entryTimestamp + market.swapTerm;
        if (block.timestamp >= swapExpiry) {
            timeElapsed = market.swapTerm;
        } else {
            timeElapsed = block.timestamp - swap.entryTimestamp;
        }

        // For expired swaps, resolve the oracle index at expiry time to avoid post-expiry drift.
        // For active swaps, use the fresh (projected-forward) current index.
        uint256 effectiveIndex;
        uint256 rateDuration;
        if (block.timestamp >= swapExpiry) {
            rateDuration = market.swapTerm;
            address oracle = market.referenceRateOracle;

            if (RateIndexLib.hasSnapshotAtOrAfter(rateIndex, oracle, swapExpiry)) {
                // A stable post-expiry snapshot exists — the stored interpolation
                // bracket is the same one settlement would use after its own update().
                effectiveIndex = RateIndexLib.getIndexAt(rateIndex, oracle, swapExpiry);
            } else {
                // No dedup-stable post-expiry snapshot. The consistent value is whatever
                // a same-tx settle would realize, which depends on the oracle's liveness:
                //   - Oracle live: settle's `update()` appends/overwrites (now, fresh) and
                //     resolves `getIndexAt(swapExpiry)` against it. Reproduced bit-for-bit
                //     here via `getIndexAtVirtual`, so a permissionless `makePayment`
                //     cannot move a value a snapshotting consumer cached this tx.
                //   - Oracle unavailable: settle's best-effort `update()` reverts and is
                //     caught, then it settles from the stored post-expiry snapshot via
                //     `getIndexAt` — provided `getLastUpdate >= swapExpiry` clears its E450
                //     gate. We mirror that fallback so expired-swap views stay usable, and
                //     identically valued to settle, through a transient reference-oracle
                //     outage inside the dedup-overwrite window. With no bracketing
                //     snapshot the view reverts E450. Settle matches within the
                //     settlement grace period; past it, `resolveExpiryIndex`
                //     fallback-settles instead (and terminates the market). The view
                //     deliberately stays fail-closed there: a permissionless
                //     `makePayment` realizes the value for real.
                //
                // The self-call is the only way to `try/catch` `getFreshIndex` and all its
                // revert modes (E606/E725 and raw oracle reverts) uniformly; `address(this)`
                // is SwapCore, since `getSwapNetAmount` runs under its DELEGATECALL.
                try IFreshIndexProvider(address(this)).getFreshIndex(swap.marketId) returns (uint256 fresh) {
                    effectiveIndex = RateIndexLib.getIndexAtVirtual(
                        rateIndex,
                        oracle,
                        swapExpiry,
                        block.timestamp,
                        fresh
                    );
                } catch {
                    if (RateIndexLib.getLastUpdate(rateIndex, oracle) < swapExpiry) revert Errors.E450();
                    effectiveIndex = RateIndexLib.getIndexAt(rateIndex, oracle, swapExpiry);
                }
            }
        } else {
            effectiveIndex = getFreshIndex(market.referenceRateOracle, rateIndex);
            rateDuration = timeElapsedSinceSwapOpened;
        }

        Types.RateConvention convention = RateIndexLib.getConvention(rateIndex, market.referenceRateOracle);
        int256 floatingPaymentRate = SwapFormulas.deriveRateFromIndex(
            swap.entryFloatingIndex,
            effectiveIndex,
            rateDuration,
            convention
        );

        // Accrued-only valuation, shared with the liquidation gate so this view agrees with it: the
        // fixed leg accrues on the compounded curve on the Cumulative BUY_FIXED side (matching the
        // convex floating leg), straight-line otherwise. For expired swaps timeElapsed == swapTerm,
        // where they coincide.
        (int256 fixedPayment, int256 floatingPayment) = _calculateAccruedPayments(
            market,
            swap,
            timeElapsed,
            floatingPaymentRate,
            convention
        );

        bool buyerOwes;
        if (!swap.settled) {
            (netAmount, buyerOwes) = SwapFormulas.calculateNetObligation(fixedPayment, floatingPayment);
            if (market.rateType == Types.RateType.BUY_FLOATING) {
                buyerOwes = !buyerOwes;
            }

            // Cap by the margin posted for the swap, matching settlement behavior
            if (!buyerOwes) {
                netAmount = netAmount > swap.poolCollateralBacking ? swap.poolCollateralBacking : netAmount;
            } else {
                netAmount = netAmount > swap.collateralBalance ? swap.collateralBalance : netAmount;
            }
        }

        netRecipient = buyerOwes ? 0 : 1; // 0 = LP receives, 1 = buyer receives
    }

    /// @notice Returns a fresh oracle index for view-only paths (no state mutation).
    /// @dev Branches on convention: Cumulative reads index directly from oracle adapter,
    ///      SpotRate/SpotCompoundRate projects from stored CRT plus current spot rate.
    ///      Public so SwapCore can DELEGATECALL into it instead of duplicating the logic.
    ///      Reverts (E606) on oracle failure — view consumers (vault.totalAssets,
    ///      getSwapNetAmount, getPoolSharePrice) inherit this behavior consistently
    ///      across active-swap and expired-swap branches.
    function getFreshIndex(
        address oracle,
        RateIndexLib.RateIndex storage rateIndex
    ) public view returns (uint256) {
        Types.RateConvention convention = RateIndexLib.getConvention(rateIndex, oracle);
        if (convention == Types.RateConvention.Cumulative) {
            // Shared read: validates AND bounds, so this view cannot return an index the
            // state-changing path would refuse — which would let getSwapNetAmount's live-swap
            // branch (and the adapter NAV it feeds) value a position off an out-of-range index.
            uint256 ci = RateIndexLib.readCumulativeIndex(oracle);
            // Mirror the monotonic-non-decreasing clamp that RateIndexLib.update
            // applies on the settlement path. Without this, a Cumulative oracle
            // reporting below the last recorded index would let view consumers
            // (getPoolSharePrice, vault.totalAssets) and the getIndexAtVirtual
            // bracket price a decrease that a state-changing update() clamps away
            // — breaking that helper's "bit-equivalent to update() + getIndexAt"
            // contract. See the RateConvention.Cumulative note in Types.sol.
            uint256 floor = RateIndexLib.getIndex(rateIndex, oracle);
            return ci < floor ? floor : ci;
        }
        // Order matters: the elapsed == 0 short-circuit must precede the oracle read so a
        // same-block transient getRate()/decimals() failure can't revert a quote whose
        // stored index is already current. Mirrors update()'s spot path.
        uint256 elapsed = block.timestamp - RateIndexLib.getLastUpdate(rateIndex, oracle);
        if (elapsed == 0) return RateIndexLib.getIndex(rateIndex, oracle);
        (int256 rate, bool rateValid) = IRateOracle(oracle).getRate();
        if (!rateValid) revert Errors.E606();
        // Normalize and bound the reading before the checked rate*time multiply, so a broken or
        // misconfigured oracle reverts with a named error (E725) instead of overflowing — covering
        // the sub-18-decimal scale-up as well.
        int256 rateWad = normalizeRateInBounds(rate, IRateOracle(oracle).decimals());
        int256 projectedCRT = RateIndexLib.getCumulativeRateTime(rateIndex, oracle) + rateWad * int256(elapsed);
        return convention == Types.RateConvention.SpotCompoundRate
            ? SwapFormulas.indexFromCumulativeRateTimeCompound(projectedCRT)
            : SwapFormulas.indexFromCumulativeRateTime(projectedCRT);
    }

    /// @notice The ONE per-bucket expiry-index resolution policy — shared by the array-building
    ///         view path (resolveBucketExpiryIndices) and BucketBoundsLib.poolBounds' fused inline
    ///         loop, so the snapshot-vs-virtual choice that decides which historical index settles
    ///         an expired bucket cannot drift between the transactable mint/burn prices and
    ///         getPoolSharePrice.
    /// @dev Returns the index at expiryTime: a stored snapshot when a stable post-expiry one
    ///      exists, else virtually appends (now, freshIndex) and interpolates — mirroring what a
    ///      state-changing update() + getIndexAt would resolve. Callers guard
    ///      block.timestamp > expiryTime and treat 0 as "unresolvable — fall back to the live index".
    function resolveBucketExpiryIndex(
        RateIndexLib.RateIndex storage rateIndex,
        address oracle,
        uint256 expiryTime,
        uint256 freshIndex
    ) internal view returns (uint256) {
        return RateIndexLib.hasSnapshotAtOrAfter(rateIndex, oracle, expiryTime)
            ? RateIndexLib.getIndexAt(rateIndex, oracle, expiryTime)
            : RateIndexLib.getIndexAtVirtual(rateIndex, oracle, expiryTime, block.timestamp, freshIndex);
    }

    /// @notice Resolves the historical oracle index at each bucket's average expiry time.
    /// @dev For each non-empty expired bucket, returns the index at (avgEntryTime +
    ///      swapTerm); 0 for active or empty buckets, signalling the caller to fall back
    ///      to the live index. Per-bucket policy: resolveBucketExpiryIndex.
    function resolveBucketExpiryIndices(
        Types.Market storage market,
        mapping(uint256 => Types.Bucket) storage buckets,
        RateIndexLib.RateIndex storage rateIndex,
        address oracle,
        uint256 freshIndex
    ) internal view returns (uint256[] memory indices) {
        indices = new uint256[](uint256(market.numBuckets) * NUM_RATE_BANDS);
        (uint256[] memory occupiedIds, uint256 occupiedCount) = occupiedBucketIds(buckets, market.numBuckets);

        for (uint256 k = 0; k < occupiedCount; k++) {
            uint256 i = occupiedIds[k];
            Types.Bucket storage bucket = buckets[i];
            if (bucket.lpNotional == 0) continue;

            uint256 avgEntryTime = bucket.weightedEntryTime / bucket.lpNotional;
            uint256 expiryTime = avgEntryTime + market.swapTerm;

            if (block.timestamp > expiryTime) {
                indices[i] = resolveBucketExpiryIndex(rateIndex, oracle, expiryTime, freshIndex);
            }
        }
    }

    /// @notice DELEGATECALL entry point for the OraclePokeLib best-effort poke logic.
    /// @dev Thin shim so SwapCore reaches the (internal) `OraclePokeLib` via the
    ///      already-deployed `Utils` library without introducing a new linked
    ///      library. All real logic lives in `OraclePokeLib`. `minSpacingSec` is
    ///      the protocol-level per-oracle rate limit (read live from Admin); on top of
    ///      it, `OraclePokeLib.ringDue` skips any oracle whose shared base-rate ring is
    ///      not yet due, so no `TooEarly` revert is ever paid for.
    function pokeMarketOracles(
        RateIndexLib.RateIndex storage rateIndex,
        address ref,
        address base,
        address risk,
        uint32 minSpacingSec
    ) public {
        OraclePokeLib.pokeMarketOracles(rateIndex, ref, base, risk, minSpacingSec);
    }
}
