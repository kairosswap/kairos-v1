// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Test } from "forge-std/Test.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { Utils } from "../contracts/lib/Utils.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { PoolInternalsLib } from "../contracts/lib/PoolInternalsLib.sol";

/// @title BucketBoxMaintenanceTest
/// @notice Direct coverage of the REAL value-box maintenance in Utils.addSwapToBucket /
///         removeSwapFromBucket. BucketBounds.t.sol proves containment against a hand-copied MIRROR
///         of the add path (its `_build`), so it cannot catch drift between that mirror and
///         production, and it never exercises removal at all. This suite drives the on-chain code
///         through real storage and pins the box lifecycle the conservative bound depends on:
///
///           • open   — first member into an empty bucket resets every box to its point values
///           • widen  — later members only ever widen [min,max]; never narrow
///           • remove — boxes stay STALE-WIDE (no member enumeration), memberCount decrements
///           • empty  — last member out zeroes every box + memberCount and clears occupancy
///           • reopen — a re-add after empty resets to point values (no stale inheritance)
///           • floor  — memberCount never underflows
///
///         The soundness precondition BucketBoundsLib relies on is that EVERY live member's
///         (lpRate, entryIndex, utilFee+riskPremium, entryTime) sits inside the bucket's boxes.
///         testFuzz_boxesContainLiveMembers drives arbitrary add/remove sequences and asserts
///         exactly that — the property a box-maintenance bug would break while the mirror-based
///         containment fuzz stayed green.
contract BucketBoxMaintenanceTest is Test {
    // Real code under test writes through these storage refs (add is a linked public lib call;
    // remove is internal and inlines — both mutate this contract's storage via delegatecall/inline).
    mapping(uint256 => Types.Bucket) internal buckets;
    Types.Market internal market;

    bytes32 internal constant MID = bytes32(uint256(1));
    uint256 internal constant RAY = 1e27;
    uint256 internal constant INTERVAL = 108_000; // 30 days / 24
    uint32 internal constant NUM_BUCKETS = 24;
    // Aligned window start (T0 % INTERVAL == 0), so every member below shares one time-bucket.
    uint256 internal constant T0 = 1_800_036_000;

    function setUp() public {
        market.rateType = Types.RateType.BUY_FLOATING; // lpRate == swap.baseRate
        market.bucketInterval = uint32(INTERVAL);
        market.numBuckets = NUM_BUCKETS;
        // Nonzero so the cap-surplus axis (derived from collateralBalance via capSurplusOf) is
        // live: _mk's notional/10 collateral implies a large rate/fee-dependent surplus.
        market.swapTerm = 90 days;
        market.leverageMultiplier = 2e18;
    }

    /// The member's derived cap-surplus coordinate — the same derivation both maintenance paths use.
    function _surOf(Types.SwapPosition memory s) internal view returns (uint256) {
        return PoolInternalsLib.capSurplusOf(
            s.collateralBalance,
            s.notionalAmount,
            s.baseRate,
            s.utilFee + s.riskPremium,
            market.swapTerm,
            market.leverageMultiplier
        );
    }

    // ── helpers ──────────────────────────────────────────────────────────────

    /// Build a BUY_FLOATING swap. baseRate is kept inside band 5 ((8%, 12.15%], see Utils.rateBandIndex),
    /// using a ~9-10% range, and entryTime inside
    /// [T0, T0+INTERVAL) so every swap this suite builds lands in ONE bucketId — the box lifecycle is
    /// what's under test, not the sub-bucket routing (BucketBounds covers cross-band behavior).
    function _mk(
        int256 baseRate,
        uint256 entryTime,
        uint256 entryIndex,
        uint256 utilFee,
        uint256 riskPremium,
        uint256 notional
    ) internal pure returns (Types.SwapPosition memory s) {
        s.marketId = MID;
        s.baseRate = baseRate;
        s.swapRate = 0; // BUY_FLOATING sentinel
        s.entryTimestamp = entryTime;
        s.entryFloatingIndex = entryIndex;
        s.utilFee = utilFee;
        s.riskPremium = riskPremium;
        s.notionalAmount = notional;
        s.collateralBalance = notional / 10;
        s.poolCollateralBacking = notional / 5;
    }

    function _bucketOf(Types.SwapPosition memory s) internal view returns (Types.Bucket storage) {
        return _bucketOf(s, Types.RateConvention.Cumulative);
    }

    // Convention-keyed lookup: id must be computed with the same convention the swap was added
    // under (the ladders diverge above 18.5%), even where today's fixture rates happen to agree.
    function _bucketOf(Types.SwapPosition memory s, Types.RateConvention convention)
        internal
        view
        returns (Types.Bucket storage)
    {
        uint256 id = Utils.getBucketId(s.entryTimestamp, s.baseRate, INTERVAL, NUM_BUCKETS, convention);
        return buckets[id];
    }

    function _add(Types.SwapPosition memory s) internal {
        Utils.addSwapToBucket(buckets, s, market, Types.RateConvention.Cumulative);
    }

    function _remove(Types.SwapPosition memory s) internal {
        Utils.removeSwapFromBucket(
            buckets, s, market, s.collateralBalance, s.poolCollateralBacking, Types.RateConvention.Cumulative
        );
    }

    /// Assert a swap's parameters equal the bucket's boxes exactly (the point-value state).
    function _assertBoxesArePoint(Types.Bucket storage b, Types.SwapPosition memory s) internal {
        assertEq(int256(b.minLpRate), s.baseRate, "minLpRate");
        assertEq(int256(b.maxLpRate), s.baseRate, "maxLpRate");
        assertEq(uint256(b.minEntryIndex), s.entryFloatingIndex, "minEntryIndex");
        assertEq(uint256(b.maxEntryIndex), s.entryFloatingIndex, "maxEntryIndex");
        assertEq(uint256(b.minFeeSum), s.utilFee + s.riskPremium, "minFeeSum");
        assertEq(uint256(b.maxFeeSum), s.utilFee + s.riskPremium, "maxFeeSum");
        assertEq(uint256(b.minEntryTime), s.entryTimestamp, "minEntryTime");
        assertEq(uint256(b.maxEntryTime), s.entryTimestamp, "maxEntryTime");
        assertEq(uint256(b.minCapSurplus), _surOf(s), "minCapSurplus");
        assertEq(uint256(b.maxCapSurplus), _surOf(s), "maxCapSurplus");
    }

    function _assertBoxesZero(Types.Bucket storage b) internal {
        assertEq(int256(b.minLpRate), int256(0), "minLpRate!=0");
        assertEq(int256(b.maxLpRate), int256(0), "maxLpRate!=0");
        assertEq(uint256(b.minEntryIndex), 0, "minEntryIndex!=0");
        assertEq(uint256(b.maxEntryIndex), 0, "maxEntryIndex!=0");
        assertEq(uint256(b.minFeeSum), 0, "minFeeSum!=0");
        assertEq(uint256(b.maxFeeSum), 0, "maxFeeSum!=0");
        assertEq(uint256(b.minEntryTime), 0, "minEntryTime!=0");
        assertEq(uint256(b.maxEntryTime), 0, "maxEntryTime!=0");
        assertEq(uint256(b.minCapSurplus), 0, "minCapSurplus!=0");
        assertEq(uint256(b.maxCapSurplus), 0, "maxCapSurplus!=0");
        assertEq(uint256(b.memberCount), 0, "memberCount!=0");
    }

    // A "low" and a strictly-dominating "high" swap in the same bucket, for widen/stale tests.
    function _low() internal pure returns (Types.SwapPosition memory) {
        return _mk(0.092e18, T0 + 1_000, RAY, 0.01e18, 0.005e18, 1e9);
    }

    function _high() internal pure returns (Types.SwapPosition memory) {
        return _mk(0.098e18, T0 + 50_000, RAY * 2, 0.02e18, 0.01e18, 2e9);
    }

    // ── open ─────────────────────────────────────────────────────────────────

    function test_openResetsBoxesToPointValues() public {
        Types.SwapPosition memory a = _low();
        _add(a);
        Types.Bucket storage b = _bucketOf(a);
        _assertBoxesArePoint(b, a);
        assertEq(uint256(b.memberCount), 1, "memberCount");
        assertEq(b.lpNotional, a.notionalAmount, "lpNotional");
    }

    // ── widen ──────────────────────────────────────────────────────────────────

    function test_addWidensBoxesBothSides() public {
        Types.SwapPosition memory a = _low();
        Types.SwapPosition memory c = _high();
        _add(a);
        _add(c);
        Types.Bucket storage b = _bucketOf(a);
        assertEq(int256(b.minLpRate), a.baseRate, "minLpRate");
        assertEq(int256(b.maxLpRate), c.baseRate, "maxLpRate");
        assertEq(uint256(b.minEntryIndex), a.entryFloatingIndex, "minEntryIndex");
        assertEq(uint256(b.maxEntryIndex), c.entryFloatingIndex, "maxEntryIndex");
        assertEq(uint256(b.minFeeSum), a.utilFee + a.riskPremium, "minFeeSum");
        assertEq(uint256(b.maxFeeSum), c.utilFee + c.riskPremium, "maxFeeSum");
        assertEq(uint256(b.minEntryTime), a.entryTimestamp, "minEntryTime");
        assertEq(uint256(b.maxEntryTime), c.entryTimestamp, "maxEntryTime");
        // Surplus orders OPPOSITE to rate+fee (same collateral ratio): the high swap has the min.
        assertEq(uint256(b.minCapSurplus), _surOf(c), "minCapSurplus");
        assertEq(uint256(b.maxCapSurplus), _surOf(a), "maxCapSurplus");
        assertEq(uint256(b.memberCount), 2, "memberCount");
    }

    /// THE SUM-TRACKING TIGHTNESS PIN (Types.Bucket.minFeeSum): members anticorrelated in
    /// (utilFee, riskPremium) with EQUAL sums collapse the fee axis to a point — a per-axis
    /// tracker would have carried a phantom [0.02, 0.06] box (min(f)+min(p) .. max(f)+max(p))
    /// and a spurious corner doubling for a cohort that is homogeneous in everything the
    /// valuation consumes. Same rate/index/time so the fee axis is the ONLY candidate dimension:
    /// the degenerate box is what routes this bucket to the zero-tax self-collapsing bracket.
    function test_antiCorrelatedFeesCollapseTheSumAxis() public {
        Types.SwapPosition memory a = _mk(0.095e18, T0 + 1_000, RAY, 0.01e18, 0.03e18, 1e9);
        Types.SwapPosition memory c = _mk(0.095e18, T0 + 1_000, RAY, 0.03e18, 0.01e18, 1e9);
        _add(a);
        _add(c);
        Types.Bucket storage b = _bucketOf(a);
        assertEq(uint256(b.minFeeSum), 0.04e18, "minFeeSum");
        assertEq(uint256(b.maxFeeSum), 0.04e18, "maxFeeSum: equal sums must collapse the axis");
        assertEq(uint256(b.memberCount), 2, "memberCount");
    }

    // ── remove (stale-wide) ────────────────────────────────────────────────────

    /// Removal re-certifies the value boxes from the survivors' moments (PoolInternalsLib.
    /// certifiedBoxTighten). With a SINGLE survivor the variance is exactly zero, so every
    /// certified dimension (lpRate, entryIndex, feeSum, entryTime) collapses to that survivor's
    /// exact point — the departed member's ghost corner is gone on all four axes.
    function test_removeCertifiesBoxesToSurvivor() public {
        Types.SwapPosition memory a = _low();
        Types.SwapPosition memory c = _high();
        _add(a);
        _add(c);
        _remove(c); // drop the member that set every max — certified box snaps back to the survivor

        Types.Bucket storage b = _bucketOf(a);
        // Certified dimensions collapse to the survivor (var == 0 for one member).
        assertEq(int256(b.minLpRate), a.baseRate, "minLpRate -> survivor");
        assertEq(int256(b.maxLpRate), a.baseRate, "maxLpRate -> survivor (ghost corner gone)");
        assertEq(uint256(b.minEntryIndex), a.entryFloatingIndex, "minEntryIndex -> survivor");
        assertEq(uint256(b.maxEntryIndex), a.entryFloatingIndex, "maxEntryIndex -> survivor");
        assertEq(uint256(b.minEntryTime), a.entryTimestamp, "minEntryTime -> survivor");
        assertEq(uint256(b.maxEntryTime), a.entryTimestamp, "maxEntryTime -> survivor");
        // Fee-sum box certifies like the rest: the departed member's fee corner is gone.
        assertEq(uint256(b.minFeeSum), a.utilFee + a.riskPremium, "minFeeSum -> survivor");
        assertEq(uint256(b.maxFeeSum), a.utilFee + a.riskPremium, "maxFeeSum -> survivor (fee ghost corner gone)");
        // Cap-surplus box too: the departed member carried the SMALLER surplus (higher rate+fee at
        // the same collateral ratio), so its low corner was understating the reconstructed buyer
        // caps — certification snaps the min back up to the survivor.
        assertEq(uint256(b.minCapSurplus), _surOf(a), "minCapSurplus -> survivor");
        assertEq(uint256(b.maxCapSurplus), _surOf(a), "maxCapSurplus -> survivor");
        // count and notional track the survivor
        assertEq(uint256(b.memberCount), 1, "memberCount");
        assertEq(b.lpNotional, a.notionalAmount, "lpNotional");
        // the surviving member is still inside every box — the soundness precondition
        assertLe(int256(b.minLpRate), a.baseRate);
        assertGe(int256(b.maxLpRate), a.baseRate);
    }

    // ── empty ──────────────────────────────────────────────────────────────────

    function test_lastRemoveZeroesBoxesAndCount() public {
        Types.SwapPosition memory a = _low();
        _add(a);
        _remove(a);
        Types.Bucket storage b = _bucketOf(a);
        assertEq(b.lpNotional, 0, "lpNotional");
        _assertBoxesZero(b);
    }

    // ── empty: SIGNED log moment hard reset ────────────────────────────────────

    function _addSC(Types.SwapPosition memory s) internal {
        Utils.addSwapToBucket(buckets, s, market, Types.RateConvention.SpotCompoundRate);
    }

    function _removeSC(Types.SwapPosition memory s) internal {
        Utils.removeSwapFromBucket(
            buckets, s, market, s.collateralBalance, s.poolCollateralBacking, Types.RateConvention.SpotCompoundRate
        );
    }

    /// The empty-branch hard reset for the SIGNED log moment (SpotCompound netting): within an
    /// occupancy cycle a desynced weightedLnIndex persists — netting presence keys on the harmonic
    /// moment, so there is no bracket fallback (the documented exposure) — but the last member out
    /// must flush it with the boxes, so poison can never cross into the next occupancy cycle.
    function test_empty_resetsSignedLnMoment_desyncCannotOutliveCycle() public {
        Types.SwapPosition memory a = _mk(0.095e18, T0 + 100, 12e26, 0.001e18, 0, 1_000e6);
        Types.SwapPosition memory b = _mk(0.093e18, T0 + 200, 8e26, 0.001e18, 0, 500e6);
        _addSC(a);
        _addSC(b);
        Types.Bucket storage bkt = _bucketOf(a, Types.RateConvention.SpotCompoundRate);

        int256 cA = SwapFormulas.lnIndexMoment(a.notionalAmount, a.entryFloatingIndex);
        int256 cB = SwapFormulas.lnIndexMoment(b.notionalAmount, b.entryFloatingIndex);
        assertLt(cB, 0, "below-INITIAL entry contributes a negative log");
        assertEq(bkt.weightedLnIndex, cA + cB, "lockstep after adds");

        // Simulate a desync no production path should produce.
        bkt.weightedLnIndex = cA + cB + 777_777;

        _removeSC(a);
        assertEq(bkt.weightedLnIndex, cB + 777_777, "within-cycle: poison persists (no fallback)");

        _removeSC(b); // empties the bucket — the hard reset must flush the poison with the boxes
        assertEq(bkt.lpNotional, 0, "emptied");
        assertEq(bkt.weightedLnIndex, 0, "empty branch flushes the signed moment");

        // Reopen starts from the exact fresh point value — no cross-cycle inheritance.
        _addSC(a);
        assertEq(bkt.weightedLnIndex, cA, "clean reopen");
    }

    /// The empty-branch hard reset for the cap-surplus moments: the survivor branch subtracts
    /// them bit-exactly (certifiedBoxTighten), but the LAST member out never reaches it — the
    /// emptying branch's zeroing is that member's only subtraction. A residue crossing into the
    /// next occupancy cycle is this axis's one anti-conservative shape (inherited moments can
    /// certify minCapSurplus above a live member, overstating reconstructed buyer caps), so the
    /// flush must land with the boxes and a reopen must start from the exact fresh point values.
    function test_empty_resetsSurplusMoments_residueCannotOutliveCycle() public {
        Types.SwapPosition memory a = _low();
        Types.SwapPosition memory c = _high();
        _add(a);
        _add(c);
        Types.Bucket storage b = _bucketOf(a);

        uint256 sA = _surOf(a);
        uint256 sC = _surOf(c);
        assertEq(b.weightedCapSurplus, sA * a.notionalAmount + sC * c.notionalAmount, "linear lockstep after adds");
        assertEq(
            b.weightedCapSurplusSq,
            (a.notionalAmount * (sA * sA)) / 1e18 + (c.notionalAmount * (sC * sC)) / 1e18,
            "square lockstep after adds"
        );

        // Simulate a desync no production path should produce.
        b.weightedCapSurplus += 777;
        b.weightedCapSurplusSq += 777;

        _remove(a); // survivor branch: exact subtraction — the poison persists within the cycle
        assertEq(b.weightedCapSurplus, sC * c.notionalAmount + 777, "within-cycle: poison persists");

        _remove(c); // empties the bucket — the hard reset must flush the poison with the boxes
        assertEq(b.lpNotional, 0, "emptied");
        assertEq(b.weightedCapSurplus, 0, "empty branch flushes the linear surplus moment");
        assertEq(b.weightedCapSurplusSq, 0, "empty branch flushes the square surplus moment");

        // Reopen starts from the exact fresh point values — no cross-cycle inheritance.
        _add(a);
        assertEq(b.weightedCapSurplus, sA * a.notionalAmount, "clean reopen: linear");
        assertEq(b.weightedCapSurplusSq, (a.notionalAmount * (sA * sA)) / 1e18, "clean reopen: square");
    }

    // ── reopen (no stale inheritance) ──────────────────────────────────────────

    function test_reopenAfterEmptyDoesNotInheritStaleBoxes() public {
        Types.SwapPosition memory a = _low();
        Types.SwapPosition memory c = _high();
        _add(a);
        _add(c);
        _remove(a);
        _remove(c); // bucket now empty, boxes zeroed

        // A fresh member with parameters unrelated to a/c must define the boxes alone.
        Types.SwapPosition memory d = _mk(0.095e18, T0 + 30_000, RAY + RAY / 3, 0.015e18, 0.006e18, 5e8);
        _add(d);
        Types.Bucket storage b = _bucketOf(d);
        _assertBoxesArePoint(b, d);
        assertEq(uint256(b.memberCount), 1, "memberCount");
    }

    // ── count floor ────────────────────────────────────────────────────────────

    function test_removeOnEmptyDoesNotUnderflowCount() public {
        Types.SwapPosition memory a = _low();
        _add(a);
        _remove(a); // empty
        _remove(a); // remove again from an empty bucket — must be a no-op, no underflow/revert
        Types.Bucket storage b = _bucketOf(a);
        assertEq(uint256(b.memberCount), 0, "memberCount stays 0");
        assertEq(b.lpNotional, 0, "lpNotional stays 0");
    }

    // ── soundness invariant: boxes contain every live member ───────────────────

    /// Drive an arbitrary add/remove sequence over a fixed candidate set (all in one bucket) and
    /// assert the box-containment precondition holds afterward: memberCount equals the live count and
    /// every live member's parameters sit inside [min,max]. This is exactly what a maintenance bug
    /// would violate — and what the mirror-based containment fuzz (BucketBounds) cannot see.
    /// forge-config: default.fuzz.runs = 5000
    function testFuzz_boxesContainLiveMembers(uint256 seed) public {
        uint256 n = 3 + (seed % 6); // 3..8 candidates
        Types.SwapPosition[] memory cand = new Types.SwapPosition[](n);
        bool[] memory live = new bool[](n);
        for (uint256 i = 0; i < n; i++) {
            uint256 h = uint256(keccak256(abi.encode(seed, i, "cand")));
            int256 baseRate = int256(0.09e18 + 1 + (h % uint256(0.01e18))); // (9%, 10%] → band 5
            uint256 entryTime = T0 + (h % INTERVAL);
            uint256 entryIndex = RAY + (h % RAY); // [1e27, 2e27) — fits uint112, ≥ MIN_INDEX
            uint256 utilFee = (h >> 32) % 0.05e18;
            uint256 riskPremium = (h >> 64) % 0.03e18;
            uint256 notional = 1e6 + ((h >> 96) % 1e12);
            cand[i] = _mk(baseRate, entryTime, entryIndex, utilFee, riskPremium, notional);
        }

        uint256 steps = 4 * n;
        for (uint256 k = 0; k < steps; k++) {
            uint256 h = uint256(keccak256(abi.encode(seed, k, "op")));
            uint256 idx = h % n;
            bool wantAdd = ((h >> 8) & 1) == 0;
            if (wantAdd && !live[idx]) {
                _add(cand[idx]);
                live[idx] = true;
            } else if (!wantAdd && live[idx]) {
                _remove(cand[idx]);
                live[idx] = false;
            }
        }

        uint256 id = Utils.getBucketId(cand[0].entryTimestamp, cand[0].baseRate, INTERVAL, NUM_BUCKETS, Types.RateConvention.Cumulative);
        Types.Bucket storage b = buckets[id];

        uint256 liveCount;
        for (uint256 i = 0; i < n; i++) {
            if (live[i]) liveCount++;
        }
        assertEq(uint256(b.memberCount), liveCount, "memberCount != live count");

        if (liveCount == 0) {
            assertEq(b.lpNotional, 0, "empty bucket must have zero notional");
            _assertBoxesZero(b);
            return;
        }

        assertGt(b.lpNotional, 0, "occupied bucket must have notional");
        // Loop-invariant box edges read once into memory: via-IR's stack allocator is at its
        // limit in this body, and per-iteration storage-read temps push it over (test-only).
        int256[2] memory rB = [int256(b.minLpRate), int256(b.maxLpRate)];
        uint256[6] memory uB = [
            uint256(b.minEntryIndex),
            uint256(b.maxEntryIndex),
            uint256(b.minFeeSum),
            uint256(b.maxFeeSum),
            uint256(b.minEntryTime),
            uint256(b.maxEntryTime)
        ];
        for (uint256 i = 0; i < n; i++) {
            if (!live[i]) continue;
            Types.SwapPosition memory s = cand[i];
            uint256 feeSum = s.utilFee + s.riskPremium;
            assertLe(rB[0], s.baseRate, "member below minLpRate");
            assertGe(rB[1], s.baseRate, "member above maxLpRate");
            assertLe(uB[0], s.entryFloatingIndex, "member below minEntryIndex");
            assertGe(uB[1], s.entryFloatingIndex, "member above maxEntryIndex");
            assertLe(uB[2], feeSum, "member below minFeeSum");
            assertGe(uB[3], feeSum, "member above maxFeeSum");
            assertLe(uB[4], s.entryTimestamp, "member below minEntryTime");
            assertGe(uB[5], s.entryTimestamp, "member above maxEntryTime");
        }
    }
}
