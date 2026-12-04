// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Test } from "forge-std/Test.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { Utils } from "../contracts/lib/Utils.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { BucketBoundsLib } from "../contracts/lib/BucketBoundsLib.sol";
import { RateIndexLib } from "../contracts/lib/RateIndexLib.sol";
import { MockOracle } from "./mocks/MockOracle.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { BucketBoundsRef } from "./base/BucketBoundsRef.sol";

/// @notice Harness over the REAL box maintenance (Utils.addSwapToBucket / removeSwapFromBucket) with
///         its own bucket storage + a minimal market. Lets tests drive the actual value-box logic
///         rather than a hand-built mirror.
contract BucketOps {
    mapping(uint256 => Types.Bucket) internal buckets;
    Types.Market internal market;
    // Empty on purpose: poolBounds' inline expiry resolution on an empty RateIndex deterministically
    // resolves to (oracleIndex, duration = swapTerm) via getIndexAtVirtual's len==0 path — no
    // snapshot plumbing needed to pin the routing.
    RateIndexLib.RateIndex internal rateIndex;
    Types.RateConvention internal convention; // defaults to Cumulative (enum 0); Spot tests opt in

    function config(Types.RateType rt, uint32 interval, uint32 num, uint32 term, uint64 lev) external {
        market.rateType = rt;
        market.bucketInterval = interval;
        market.numBuckets = num;
        market.swapTerm = term;
        market.leverageMultiplier = lev;
    }

    function setConvention(Types.RateConvention c) external {
        convention = c;
    }

    function setBaseOracle(address oracle) external {
        market.baseSwapRateOracle = oracle;
    }

    function add(Types.SwapPosition memory s) external {
        Utils.addSwapToBucket(buckets, s, market, convention);
    }

    function remove(Types.SwapPosition memory s, uint256 origBuyerCol, uint256 origPoolBack) external {
        Utils.removeSwapFromBucket(buckets, s, market, origBuyerCol, origPoolBack, convention);
    }

    function bucketOf(Types.SwapPosition memory s) external view returns (uint256) {
        int256 r = Utils.lpRateOf(market.rateType, s);
        // Thread the harness's configured convention (matches add/remove above) so bucketOf stays
        // correct for Spot/SpotCompound co-location checks at bands where banding diverges (>18.5%).
        return Utils.getBucketId(s.entryTimestamp, r, market.bucketInterval, market.numBuckets, convention);
    }

    function get(uint256 id) external view returns (Types.Bucket memory) {
        return buckets[id];
    }

    function setLiquidationIncentive(uint256 liq) external {
        market.liquidationIncentive = liq;
    }

    /// Drives the REAL routed valuation the mint/burn paths use (active → dual-range bounds/netting,
    /// expired → exact fallback), via the production poolBounds entry point.
    /// `poolTotalCollateral` sets the dust-bucket threshold (pass 0 to disable the short-circuit).
    function poolTotal(uint256 oracleIndex, Types.RateConvention cv, uint256 poolTotalCollateral)
        external
        view
        returns (int256 mintUpper, int256 accruedLower, int256 fairLower)
    {
        (mintUpper, accruedLower, fairLower, , , , ) =
            BucketBoundsLib.poolBounds(buckets, market, rateIndex, oracleIndex, cv, poolTotalCollateral);
    }
}

/// @title BucketBoxLifecycle
/// @notice Covers the P0 gaps the mirror-based BucketBounds.t.sol cannot reach:
///           #2  containment against exact per-swap ground truth using boxes built by the REAL
///               add path (not a re-encoding of it), driven near maturity;
///           #3  box reset-on-empty: draining a bucket and re-adding must OVERWRITE the boxes to the
///               new member's point values, never widen from stale min/max.
contract BucketBoxLifecycle is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 31536000;
    uint32 internal constant TERM = 30 days;
    uint32 internal constant INTERVAL = uint32(TERM / 24);
    uint32 internal constant NUM = 24;
    uint64 internal constant LEV = 10e18;
    uint256 internal constant T0 = 1_800_036_000; // interval-aligned

    BucketOps internal ops;

    function setUp() public {
        ops = new BucketOps();
        // BUY_FLOATING so the banded/stored lpRate IS baseRate — lets us co-locate members in one
        // rate band by construction.
        ops.config(Types.RateType.BUY_FLOATING, INTERVAL, NUM, TERM, LEV);
    }

    // ── #3: box reset-on-empty ─────────────────────────────────────────────────

    function test_boxReset_drainThenReaddOverwrites() public {
        // Two members that co-locate: same 1pp rate band ((0.10,0.11] → band 11) and same interval
        // window. Under the 1pp scheme the two baseRates must sit inside ONE 1pp band, so a is 0.105
        // (not the old 0.19, which now lands in the >16% cap and would split into its own sub-bucket).
        Types.SwapPosition memory a = _swap(1_000e6, 0.105e18, 0.04e18, 0.02e18, T0 + 10, RAY + RAY / 20);
        Types.SwapPosition memory b = _swap(500e6, 0.11e18, 0.01e18, 0, T0 + 20, RAY);
        uint256 id = ops.bucketOf(a);
        assertEq(ops.bucketOf(b), id, "members must co-locate for the test");

        ops.add(a);
        // Drain the bucket.
        ops.remove(a, a.collateralBalance, a.poolCollateralBacking);
        Types.Bucket memory drained = ops.get(id);
        assertEq(drained.lpNotional, 0, "drained notional");
        assertEq(drained.memberCount, 0, "drained count");
        assertEq(drained.minLpRate, int128(0), "boxes zeroed on empty (min)");
        assertEq(drained.maxLpRate, int128(0), "boxes zeroed on empty (max)");
        assertEq(uint256(drained.maxEntryIndex), 0, "index box zeroed");

        // Re-add a DIFFERENT member: the reopened box must be exactly b's point values, NOT widened
        // to include the stale a (0.19 rate, higher fees, later index).
        ops.add(b);
        Types.Bucket memory reopened = ops.get(id);
        assertEq(reopened.memberCount, 1, "reopened count == 1");
        assertEq(reopened.minLpRate, int128(int256(0.11e18)), "min rate == b, not stale a");
        assertEq(reopened.maxLpRate, int128(int256(0.11e18)), "max rate == b, not stale a");
        assertEq(uint256(reopened.minFeeSum), 0.01e18, "min feeSum == b (util 0.01 + prem 0)");
        assertEq(uint256(reopened.maxFeeSum), 0.01e18, "max feeSum == b, not stale a's 0.06");
        assertEq(uint256(reopened.minEntryIndex), RAY, "min index == b");
        assertEq(uint256(reopened.maxEntryIndex), RAY, "max index == b, not stale a");
        assertEq(uint256(reopened.minEntryTime), T0 + 20, "entry time == b");
    }

    // ── #2 (+ #1 near-maturity): containment via REAL boxes ─────────────────────

    /// forge-config: default.fuzz.runs = 20000
    function testFuzz_realBoxContainment_nearMaturity(uint256 seed) public {
        // 1..4 members, all co-located: 1pp rate band (0.10,0.11] → band 11, one interval window.
        // Valuation swept across the whole term incl. the near-maturity tail that broke the old envelope.
        uint256 count = 1 + (seed % 4);
        uint256 anchor = T0; // window start (aligned)
        uint256 age = 1 + (uint256(keccak256(abi.encode(seed, "age"))) % (uint256(TERM) + INTERVAL));
        uint256 currentTime = anchor + INTERVAL + age;

        Types.SwapPosition[] memory ms = new Types.SwapPosition[](count);
        uint256 id;
        for (uint256 i = 0; i < count; i++) {
            uint256 h = uint256(keccak256(abi.encode(seed, i)));
            int256 rate = int256(0.1e18 + 1 + (h % 0.01e18)); // (0.10, 0.11] → band 11
            uint256 util = (h >> 64) % 0.05e18;
            uint256 prem = (h >> 96) % 0.03e18;
            uint256 notional = 1e6 + (h % 1e12);
            uint256 entryTime = anchor + ((h >> 128) % INTERVAL);
            uint256 idx = RAY + ((h >> 160) % (RAY / 5));
            ms[i] = _swap(notional, rate, util, prem, entryTime, idx);
            if (i == 0) id = ops.bucketOf(ms[i]);
            else require(ops.bucketOf(ms[i]) == id, "not co-located");
            ops.add(ms[i]);
        }

        (bool accruedOnly, Types.RateConvention convention, uint256 oracleIndex, int256 projectedRate) =
            _mark(seed, currentTime, anchor);

        BucketBoundsLib.Ctx memory ctx = BucketBoundsLib.Ctx({
            swapTerm: TERM,
            rateType: Types.RateType.BUY_FLOATING,
            projectedRate: accruedOnly ? int256(0) : projectedRate,
            oracleIndex: oracleIndex,
            convention: convention,
            accruedOnly: accruedOnly,
            compoundAccruedBase: false, // BUY_FLOATING never compounds the base
            currentTime: currentTime,
            leverageMultiplier: LEV,
            liquidationIncentive: 0.05e18
        });

        int256 truth = 0;
        for (uint256 i = 0; i < count; i++) truth += _clampedMemberValue(ms[i], ctx);

        (int256 lower, int256 upper) = BucketBoundsRef.bucketPnLBounds(ops.get(id), ctx);
        assertLe(lower, truth, "lower > exact clamped sum (REAL boxes)");
        assertGe(truth, lower, "sanity");
        assertLe(truth, upper, "upper < exact clamped sum (REAL boxes)");
    }

    // ── #4: ring-wrap wide-box containment ─────────────────────────────────────

    /// Two clusters a FULL TERM apart co-locate in one bucket (old unsettled + fresh) via the ring
    /// buffer, giving a maximally-wide entryTime box. Containment must hold on that wide box.
    /// forge-config: default.fuzz.runs = 15000
    function testFuzz_ringWrapContainment(uint256 seed) public {
        uint256 count = 2 + (seed % 3); // 2..4
        uint256 currentTime = T0 + TERM + INTERVAL + (uint256(keccak256(abi.encode(seed, "age"))) % INTERVAL);

        Types.SwapPosition[] memory ms = new Types.SwapPosition[](count);
        uint256 id;
        for (uint256 i = 0; i < count; i++) {
            uint256 h = uint256(keccak256(abi.encode(seed, i)));
            int256 rate = int256(0.1e18 + 1 + (h % 0.01e18)); // (0.10, 0.11] → band 11
            uint256 util = (h >> 64) % 0.05e18;
            uint256 prem = (h >> 96) % 0.03e18;
            uint256 notional = 1e6 + (h % 1e12);
            uint256 anchor = (i % 2 == 0) ? T0 : (T0 + TERM); // split old/new, one term apart
            uint256 entryTime = anchor + ((h >> 128) % INTERVAL);
            uint256 idx = RAY + ((h >> 160) % (RAY / 5));
            ms[i] = _swap(notional, rate, util, prem, entryTime, idx);
            if (i == 0) id = ops.bucketOf(ms[i]);
            else require(ops.bucketOf(ms[i]) == id, "ring-wrap not co-located");
            ops.add(ms[i]);
        }

        Types.Bucket memory bk = ops.get(id);
        assertGe(
            uint256(bk.maxEntryTime) - uint256(bk.minEntryTime),
            uint256(TERM) - INTERVAL,
            "entryTime box should span ~a term"
        );

        (bool accruedOnly, Types.RateConvention cv, uint256 oracleIndex, int256 projectedRate) =
            _mark(seed, currentTime, T0);
        BucketBoundsLib.Ctx memory ctx = _ctx(accruedOnly, cv, oracleIndex, projectedRate, currentTime, 0.05e18);

        int256 truth = 0;
        for (uint256 i = 0; i < count; i++) truth += _clampedMemberValue(ms[i], ctx);
        (int256 lower, int256 upper) = BucketBoundsRef.bucketPnLBounds(bk, ctx);
        assertLe(lower, truth, "ring-wrap lower > clamped sum");
        assertLe(truth, upper, "ring-wrap upper < clamped sum");
    }

    // ── #5: poolBounds active/expired routing (the production mint/burn entry point) ───────────

    /// An ACTIVE bucket (avg elapsed < term) must route to the tight dual-range bounds. The pair is
    /// co-located in the OPEN high-cap band (rates > 18.5%) so the narrow-band netting gate cannot fire and
    /// the routed totals equal bucketPnLBounds' own upper/lower bit-for-bit (the fused dual-range +
    /// composeBounds path is value-identical to bucketPnLBounds).
    function test_routing_activeUsesBounds() public {
        ops.setLiquidationIncentive(0.05e18);
        MockOracle baseO = new MockOracle();
        baseO.setValue(0.05e18);
        ops.setBaseOracle(address(baseO));
        uint256 id = _addPair();
        vm.warp(T0 + INTERVAL + 5 days); // active
        uint256 oracle = RAY + RAY / 5;
        BucketBoundsLib.Ctx memory actx = _ctx(true, Types.RateConvention.Cumulative, oracle, 0, block.timestamp, 0.05e18);
        (int256 lo, int256 hi) = BucketBoundsRef.bucketPnLBounds(ops.get(id), actx);
        BucketBoundsLib.Ctx memory fctx = _ctx(false, Types.RateConvention.Cumulative, oracle, 0.05e18, block.timestamp, 0.05e18);
        (int256 flo,) = BucketBoundsRef.bucketPnLBounds(ops.get(id), fctx);
        (int256 mintUpper, int256 accruedLower, int256 fairLower) =
            ops.poolTotal(oracle, Types.RateConvention.Cumulative, 0);
        assertEq(mintUpper, hi, "active -> accrued bounds.upper");
        assertEq(accruedLower, lo, "active -> accrued bounds.lower");
        assertEq(fairLower, flo, "active -> fair bounds.lower (base oracle rate as projection)");
    }

    /// An EXPIRED bucket (avg elapsed >= term) must route to the EXACT netted-capped valuation on all
    /// three totals: mintUpper == accruedLower (the exact branch ignores the side) and both equal the
    /// accrued point; fairLower equals the fair point. On an EMPTY RateIndex the inline expiry
    /// resolution deterministically yields (oracleIndex, duration = swapTerm) via getIndexAtVirtual's
    /// no-snapshot path — the expected values below mirror exactly that.
    function test_routing_expiredUsesExact() public {
        ops.setLiquidationIncentive(0.05e18);
        uint256 id = _addPair();
        vm.warp(T0 + TERM + INTERVAL + 1); // expired (strictly past every member's expiry)
        uint256 oracle = RAY + RAY / 5;
        bool compound = Utils.compoundedAccrualBasis(Types.RateConvention.Cumulative, Types.RateType.BUY_FLOATING);
        int256 exactAccrued = SwapFormulas.calculateBucketUnrealizedPnL(
            ops.get(id), TERM, Types.RateType.BUY_FLOATING, 0, oracle, TERM,
            Types.RateConvention.Cumulative, true, compound, block.timestamp
        );
        int256 exactFair = SwapFormulas.calculateBucketUnrealizedPnL(
            ops.get(id), TERM, Types.RateType.BUY_FLOATING, 0, oracle, TERM,
            Types.RateConvention.Cumulative, false, false, block.timestamp
        );
        (int256 mintUpper, int256 accruedLower, int256 fairLower) =
            ops.poolTotal(oracle, Types.RateConvention.Cumulative, 0);
        assertEq(mintUpper, exactAccrued, "expired -> exact accrued point");
        assertEq(mintUpper, accruedLower, "expired ignores upper/lower");
        assertEq(fairLower, exactFair, "expired -> exact fair point");
    }

    /// The boundary: elapsed == term exactly ⇒ remainingTenor 0 ⇒ expired branch, but timestamp is
    /// NOT strictly past expiry so no index resolution happens (oracleIndex, duration 0). Must not
    /// revert and must take the exact path (mintUpper == accruedLower == the accrued point).
    function test_routing_boundaryAtMaturity() public {
        Types.SwapPosition memory a = _swap(1_000e6, 0.15e18, 0, 0, T0 + 100, RAY);
        ops.add(a);
        vm.warp((T0 + 100) + TERM); // elapsed exactly TERM
        uint256 oracle = RAY + RAY / 5;
        bool compound = Utils.compoundedAccrualBasis(Types.RateConvention.Cumulative, Types.RateType.BUY_FLOATING);
        int256 exactAccrued = SwapFormulas.calculateBucketUnrealizedPnL(
            ops.get(ops.bucketOf(a)), TERM, Types.RateType.BUY_FLOATING, 0, oracle, 0,
            Types.RateConvention.Cumulative, true, compound, block.timestamp
        );
        (int256 mintUpper, int256 accruedLower,) = ops.poolTotal(oracle, Types.RateConvention.Cumulative, 0);
        assertEq(mintUpper, accruedLower, "maturity boundary -> expired/exact branch");
        assertEq(mintUpper, exactAccrued, "maturity boundary -> unresolved point (oracleIndex, duration 0)");
    }

    /// The mass-cap routing pin: a concentrated whale cohort plus a live dust member at the box
    /// extreme, built through the REAL add path. The Chebyshev thresholds must clamp on this book
    /// (asserted — not assumed — so the fused==ref equality below can never go vacuous), the fold
    /// must strictly tighten at least one routed total versus the plain full-box bracket, and the
    /// production poolBounds totals must equal the reference chain bit-for-bit on all three totals.
    function test_routing_massCapApplied_matchesRefAndTightens() public {
        ops.setLiquidationIncentive(0.05e18);
        MockOracle baseO = new MockOracle();
        baseO.setValue(0.05e18);
        ops.setBaseOracle(address(baseO));
        // Open high band (> 28%) so the netting gate cannot fire; 150,000:1 notional skew puts the
        // dust strictly beyond the Chebyshev threshold on both the rate and fee axes.
        Types.SwapPosition memory w1 = _swap(150_000_000e6, 0.29e18, 0.0002e18, 0, T0 + 10, RAY);
        Types.SwapPosition memory w2 = _swap(150_000_000e6, 0.2902e18, 0.0002e18, 0, T0 + 20, RAY);
        Types.SwapPosition memory d = _swap(1_000e6, 0.31e18, 0.03e18, 0, T0 + 30, RAY);
        uint256 id = ops.bucketOf(w1);
        require(ops.bucketOf(w2) == id && ops.bucketOf(d) == id, "mass-cap book not co-located");
        ops.add(w1);
        ops.add(w2);
        ops.add(d);

        Types.Bucket memory bk = ops.get(id);
        SwapFormulas.MassAxes memory a = SwapFormulas.massCapAxes(
            bk.lpNotional,
            bk.memberCount,
            bk.weightedLpRate,
            bk.weightedRateSq,
            bk.weightedUtilFee + bk.weightedRiskPremium,
            bk.weightedFeeSq,
            int256(bk.minLpRate),
            int256(bk.maxLpRate),
            uint256(bk.minFeeSum),
            uint256(bk.maxFeeSum)
        );
        assertTrue(a.any, "thresholds must clamp on the whale+dust book");
        assertLt(a.m, bk.lpNotional, "near mass must be a strict minority");

        vm.warp(T0 + INTERVAL + 5 days); // active
        // Floating accrual close to the whales' fixed leg, so no member cap binds: the clamp
        // envelope then equals the plain range and only the fold can tighten it.
        uint256 oracle = RAY + RAY * 29 / 100 * (block.timestamp - T0) / 365 days;
        BucketBoundsLib.Ctx memory actx = _ctx(true, Types.RateConvention.Cumulative, oracle, 0, block.timestamp, 0.05e18);
        (int256 lo, int256 hi) = BucketBoundsRef.bucketPnLBounds(bk, actx);
        BucketBoundsLib.Ctx memory fctx = _ctx(false, Types.RateConvention.Cumulative, oracle, 0.05e18, block.timestamp, 0.05e18);
        (int256 flo,) = BucketBoundsRef.bucketPnLBounds(bk, fctx);
        (int256 mintUpper, int256 accruedLower, int256 fairLower) =
            ops.poolTotal(oracle, Types.RateConvention.Cumulative, 0);
        assertEq(mintUpper, hi, "mass-cap route -> accrued upper");
        assertEq(accruedLower, lo, "mass-cap route -> accrued lower");
        assertEq(fairLower, flo, "mass-cap route -> fair lower");

        // Zeroed squares fail the per-axis coverage gates, so the same book prices on the plain
        // full-box bracket — the applied fold must beat it strictly somewhere.
        Types.Bucket memory plain = bk;
        plain.weightedRateSq = 0;
        plain.weightedFeeSq = 0;
        (int256 plo, int256 phi) = BucketBoundsRef.bucketPnLBounds(plain, actx);
        assertLe(plo, lo, "tightened lower must dominate the plain bracket");
        assertGe(phi, hi, "tightened upper must dominate the plain bracket");
        assertTrue(lo > plo || hi < phi, "mass cap must strictly tighten this book");
    }

    /// A bucket that can never tighten must not reach the valve's charge: lone members return
    /// first. One more bracketed one-member bucket than the attempt budget, scanned before the
    /// whale+dust book, leaves its fold intact; a full attempt budget of three-member buckets
    /// (attempts that charge) costs the book its fold — the positive control that the valve is
    /// live on this layout.
    function test_valve_loneMembersDoNotSpendIt() public {
        (uint256 bookId, int256[3] memory book) = _valveBook();
        (int256[3] memory fillers, int256[3] memory both) =
            _fillersThenBook(1, BucketBoundsLib.MASS_CAP_MAX_ATTEMPTS_PER_SCAN + 1, bookId);
        for (uint256 k = 0; k < 3; k++) assertEq(both[k], fillers[k] + book[k], "lone members must not spend the valve");

        (fillers, both) = _fillersThenBook(3, BucketBoundsLib.MASS_CAP_MAX_ATTEMPTS_PER_SCAN, bookId);
        assertTrue(
            both[1] < fillers[1] + book[1] || both[0] > fillers[0] + book[0],
            "control: a full attempt budget ahead of the book must cost it the fold"
        );
    }

    /// Attempts that tighten nothing spend only the attempt budget, never the applied one: as many
    /// three-member buckets as the attempt budget spares over the applied one, scanned before the
    /// whale+dust book, leave its fold intact. (The control above is this layout one budget full.)
    function test_valve_emptyAttemptsDoNotSpendTheAppliedBudget() public {
        (uint256 bookId, int256[3] memory book) = _valveBook();
        uint256 spare = BucketBoundsLib.MASS_CAP_MAX_ATTEMPTS_PER_SCAN - BucketBoundsLib.MASS_CAP_MAX_PER_SCAN;
        assertGt(spare, BucketBoundsLib.MASS_CAP_MAX_PER_SCAN, "more empty attempts than the applied budget");
        (int256[3] memory fillers, int256[3] memory both) = _fillersThenBook(3, spare, bookId);
        for (uint256 k = 0; k < 3; k++) {
            assertEq(both[k], fillers[k] + book[k], "empty attempts must not cost the book its fold");
        }
    }

    // ── helpers ────────────────────────────────────────────────────────────────

    /// The routing pin's whale+dust book (open high band, current window): the fold applies.
    function _massCapBook() internal returns (uint256 id) {
        Types.SwapPosition memory w1 = _swap(150_000_000e6, 0.29e18, 0.0002e18, 0, T0 + 10, RAY);
        Types.SwapPosition memory w2 = _swap(150_000_000e6, 0.2902e18, 0.0002e18, 0, T0 + 20, RAY);
        Types.SwapPosition memory d = _swap(1_000e6, 0.31e18, 0.03e18, 0, T0 + 30, RAY);
        id = ops.bucketOf(w1);
        ops.add(w1);
        ops.add(w2);
        ops.add(d);
    }

    /// The whale+dust book alone (its id and totals), on the valve tests' market.
    function _valveBook() internal returns (uint256 bookId, int256[3] memory book) {
        ops.setLiquidationIncentive(0.05e18);
        MockOracle baseO = new MockOracle();
        baseO.setValue(0.05e18);
        ops.setBaseOracle(address(baseO));
        uint256 snap = vm.snapshotState();
        bookId = _massCapBook();
        book = _valveTotals();
        require(vm.revertToState(snap), "revert");
    }

    /// Totals of `count` fillers alone, then with the book added behind them.
    function _fillersThenBook(uint256 members, uint256 count, uint256 bookId)
        internal
        returns (int256[3] memory fillers, int256[3] memory both)
    {
        uint256 snap = vm.snapshotState();
        _valveFillers(members, count, bookId);
        fillers = _valveTotals();
        _massCapBook();
        both = _valveTotals();
        require(vm.revertToState(snap), "revert");
    }

    /// `count` bracketed buckets, three per window (open bands 0 and 8, and band 1 far below the
    /// floating leg) in the windows before the book's, so the scan reaches them first. `members`
    /// per bucket: 1 cannot tighten and returns before the charge; 3 spread across the band is a
    /// charged attempt.
    function _valveFillers(uint256 members, uint256 count, uint256 bookId) internal {
        for (uint256 j = 0; j < count; j++) {
            uint256 t = T0 - (1 + j / 3) * INTERVAL + 100;
            int256 r = j % 3 == 0 ? int256(0.01e18) : j % 3 == 1 ? int256(0.32e18) : int256(0.019e18);
            for (uint256 m = 0; m < members; m++) {
                int256 rm = members == 1 ? r : r + (int256(m) - 1) * r / 16;
                Types.SwapPosition memory s = _swap(1_000_000e6, rm, 0.002e18 * (m + 1), 0, t + m, RAY);
                assertLt(ops.bucketOf(s), bookId, "fillers are scanned before the book");
                ops.add(s);
            }
        }
    }

    function _valveTotals() internal returns (int256[3] memory t) {
        vm.warp(T0 + INTERVAL + 5 days);
        uint256 oracle = RAY + RAY * 29 / 100 * (block.timestamp - T0) / 365 days;
        (t[0], t[1], t[2]) = ops.poolTotal(oracle, Types.RateConvention.Cumulative, 0);
    }

    function _addPair() internal returns (uint256 id) {
        // Both baseRates in the OPEN high-cap band (> 18.5%) so the pair co-locates AND the narrow-band
        // netting gate cannot fire — the active routing test needs the composition-bracket path,
        // which is bit-identical to bucketPnLBounds.
        Types.SwapPosition memory a = _swap(1_000_000e6, 0.19e18, 0, 0, T0 + 10, RAY);
        Types.SwapPosition memory b = _swap(1_000e6, 0.20e18, 0, 0, T0 + 20, RAY);
        id = ops.bucketOf(a);
        require(ops.bucketOf(b) == id, "pair not co-located");
        ops.add(a);
        ops.add(b);
    }

    function _ctx(
        bool accruedOnly,
        Types.RateConvention cv,
        uint256 oracleIndex,
        int256 projectedRate,
        uint256 currentTime,
        uint256 liq
    ) internal pure returns (BucketBoundsLib.Ctx memory) {
        return BucketBoundsLib.Ctx({
            swapTerm: TERM,
            rateType: Types.RateType.BUY_FLOATING,
            projectedRate: accruedOnly ? int256(0) : projectedRate,
            oracleIndex: oracleIndex,
            convention: cv,
            accruedOnly: accruedOnly,
            compoundAccruedBase: accruedOnly && Utils.compoundedAccrualBasis(cv, Types.RateType.BUY_FLOATING),
            currentTime: currentTime,
            leverageMultiplier: LEV,
            liquidationIncentive: liq
        });
    }

    function _mark(uint256 seed, uint256 currentTime, uint256 anchor)
        internal
        pure
        returns (bool accruedOnly, Types.RateConvention convention, uint256 oracleIndex, int256 projectedRate)
    {
        uint256 h = uint256(keccak256(abi.encode(seed, "mark")));
        accruedOnly = (h & 1) == 0;
        uint256 c = (h >> 1) % 3;
        convention = c == 0
            ? Types.RateConvention.Cumulative
            : (c == 1 ? Types.RateConvention.SpotRate : Types.RateConvention.SpotCompoundRate);
        anchor; // silence
        if (convention == Types.RateConvention.Cumulative) {
            oracleIndex = (RAY * 110) / 100 + ((h >> 8) % (RAY / 2));
            projectedRate = int256((h >> 80) % 0.5e18);
        } else {
            oracleIndex = (RAY * 80) / 100 + ((h >> 8) % ((RAY * 8) / 10));
            projectedRate = int256((h >> 80) % 0.7e18) - 0.2e18;
        }
        currentTime; // valuation time is applied via ctx
    }

    function _swap(uint256 notional, int256 baseRate, uint256 util, uint256 prem, uint256 entryTime, uint256 idx)
        internal
        pure
        returns (Types.SwapPosition memory s)
    {
        s.notionalAmount = notional;
        s.baseRate = baseRate;
        s.swapRate = 0; // BUY_FLOATING sentinel
        s.utilFee = util;
        s.riskPremium = prem;
        s.entryTimestamp = entryTime;
        s.entryFloatingIndex = idx;
        s.collateralBalance = SwapFormulas.calculateBuyerCollateral(notional, baseRate, util, prem, TERM, LEV);
        s.poolCollateralBacking = SwapFormulas.calculateLPCollateral(notional, baseRate, TERM, LEV);
    }

    /// Exact individually-clamped value of one member: single-member bucket through the audited
    /// aggregate body with the member's own caps.
    function _clampedMemberValue(Types.SwapPosition memory m, BucketBoundsLib.Ctx memory ctx)
        internal
        pure
        returns (int256)
    {
        Types.Bucket memory b;
        int256 r = m.baseRate; // BUY_FLOATING lpRate
        b.lpNotional = m.notionalAmount;
        b.weightedLpRate = r * SwapFormulas.safeCast(m.notionalAmount);
        b.weightedEntryTime = m.entryTimestamp * m.notionalAmount;
        b.weightedInverseIndex = Math.mulDiv(m.notionalAmount, RAY, m.entryFloatingIndex);
        if (ctx.convention == Types.RateConvention.SpotRate) {
            b.weightedEntryIndex = m.notionalAmount * m.entryFloatingIndex;
        } else if (ctx.convention == Types.RateConvention.SpotCompoundRate) {
            b.weightedLnIndex = SwapFormulas.lnIndexMoment(m.notionalAmount, m.entryFloatingIndex);
        }
        b.weightedUtilFee = m.utilFee * m.notionalAmount;
        b.weightedRiskPremium = m.riskPremium * m.notionalAmount;
        b.weightedFeeTime = (m.utilFee + m.riskPremium) * m.notionalAmount * m.entryTimestamp;
        b.totalBuyerCollateral = m.collateralBalance;
        b.totalPoolBacking = m.poolCollateralBacking;
        return SwapFormulas.calculateBucketUnrealizedPnL(
            b, TERM, Types.RateType.BUY_FLOATING, ctx.projectedRate, ctx.oracleIndex, 0,
            ctx.convention, ctx.accruedOnly, ctx.compoundAccruedBase, ctx.currentTime
        );
    }
}
