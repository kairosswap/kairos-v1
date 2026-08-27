// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Test } from "forge-std/Test.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title BucketCornerPremise
/// @notice Guards premise P1 — the assumption BucketBoundsHalmos does NOT prove and the whole
///         memberPnlRange bound rests on: a single-profile (uncapped) bucket valuation is
///         corner-extremal in the CONTINUOUS box variables (entryIndex, entryTime), so a real member
///         at an interior point can never value outside the bracket the box CORNERS produce.
///         memberPnlRange evaluates {tLo,tHi}×{iLo,iHi} plus the maturity-kink entry-time point
///         tK = now − term when the box straddles it (v is monotone in t only per SIDE of the
///         kink — SwapFormulas._entryTimeCorners); if the valuation had any OTHER interior extreme
///         in t or i, corner evaluation would miss it and the bound would silently break (exactly
///         the failure the earlier _covarianceEnvelope hit). This asserts every interior (t,i) —
///         including boxes straddling maturity and the kink neighborhood itself — stays within the
///         corner bracket up to per-member rounding dust.
contract BucketCornerPremise is Test {
    uint256 internal constant RAY = 1e27;
    uint32 internal constant TERM = 30 days;
    uint256 internal constant T0 = 1_800_036_000;
    int256 internal constant DUST = 256; // covers integer-division rounding at interior samples

    // Fee moments carried by every fuzz evaluation: exercises the accrued fee slice, the folded
    // fee casts, and the fair-mark fee exclusion alongside the base legs. The Cumulative rate
    // floor below keeps the folded rate >= UTIL_FEE + RISK_PREM so the compound base rate stays
    // non-negative — the lemma's precondition (see the negative-base pin at the end of this file).
    uint256 internal constant UTIL_FEE = 0.004e18;
    uint256 internal constant RISK_PREM = 0.002e18;

    function _val(
        uint256 n,
        int256 rate,
        uint256 index,
        uint256 entryTime,
        Types.RateType rt,
        Types.RateConvention cv,
        bool accrued,
        int256 proj,
        uint256 oracle,
        uint256 nowTs
    ) internal pure returns (int256) {
        bool compound = accrued && cv == Types.RateConvention.Cumulative && rt == Types.RateType.BUY_FIXED;
        Types.Bucket memory b;
        b.lpNotional = n;
        b.weightedLpRate = rate * SwapFormulas.safeCast(n);
        b.weightedEntryTime = entryTime * n;
        b.weightedInverseIndex = index == 0 ? 0 : Math.mulDiv(n, RAY, index);
        b.weightedEntryIndex = n * index; // arithmetic moment (read by the monolith for SpotRate only)
        // log moment (read for SpotCompound only) — same shared helper production maintenance uses
        b.weightedLnIndex = index == 0 ? int256(0) : SwapFormulas.lnIndexMoment(n, index);
        b.weightedUtilFee = n * UTIL_FEE;
        b.weightedRiskPremium = n * RISK_PREM;
        b.weightedFeeTime = n * (UTIL_FEE + RISK_PREM) * entryTime;
        b.totalBuyerCollateral = uint256(type(int256).max);
        b.totalPoolBacking = uint256(type(int256).max);
        return SwapFormulas.calculateBucketUnrealizedPnL(
            b, TERM, rt, accrued ? int256(0) : proj, oracle, 0, cv, accrued, compound, nowTs
        );
    }

    /// forge-config: default.fuzz.runs = 40000
    function testFuzz_interiorWithinCorners(uint256 seed) public pure {
        uint256 h = uint256(keccak256(abi.encode(seed)));
        Types.RateType rt = (h & 1) == 0 ? Types.RateType.BUY_FIXED : Types.RateType.BUY_FLOATING;
        uint256 c = (h >> 1) % 3;
        Types.RateConvention cv = c == 0
            ? Types.RateConvention.Cumulative
            : (c == 1 ? Types.RateConvention.SpotRate : Types.RateConvention.SpotCompoundRate);
        bool accrued = (h >> 3) & 1 == 0;
        uint256 n = 1e6 + (h % 1e13);
        // Cumulative floor: folded rate >= fees + 0.1% keeps the compound base rate non-negative —
        // the monotonicity lemma's precondition (a negative base + fee slice has an interior dip;
        // see test_compoundNegativeBase_interiorDip_outsidePremise).
        int256 rate = (
            cv == Types.RateConvention.Cumulative
                ? int256(0.001e18 + UTIL_FEE + RISK_PREM)
                : int256(-0.2e18)
        ) + int256((h >> 64) % uint256(0.6e18));

        // valuation near maturity (the regime the corner assumption is stressed in); half the
        // domain pushes nowTs PAST tLo's maturity so the box can straddle the kink now − TERM.
        uint256 nowTs = ((h >> 4) & 1) == 0
            ? T0 + TERM - (uint256(keccak256(abi.encode(seed, "now"))) % (uint256(TERM) / 12))
            : T0 + TERM + (uint256(keccak256(abi.encode(seed, "now"))) % (uint256(TERM) / 3));

        // entryTime box [tLo, tHi], both strictly before nowTs
        uint256 tLo = T0 + (uint256(keccak256(abi.encode(seed, "tlo"))) % (uint256(TERM) / 2));
        uint256 tHi = tLo + (uint256(keccak256(abi.encode(seed, "thi"))) % (uint256(TERM) / 2));
        if (tHi >= nowTs) tHi = nowTs - 1;
        if (tLo > tHi) tLo = tHi;

        uint256 iLo = RAY + (uint256(keccak256(abi.encode(seed, "ilo"))) % (RAY / 5));
        uint256 iHi = iLo + (uint256(keccak256(abi.encode(seed, "ihi"))) % (RAY / 5));

        uint256 oracle = cv == Types.RateConvention.Cumulative
            ? iHi + (uint256(keccak256(abi.encode(seed, "o"))) % RAY)
            : (RAY * 8 / 10 + (h >> 120) % (RAY * 8 / 10));
        // Fair-mark projected rate is nonzero (inlined `(h >> 96) % 0.3e18` at the _val call sites
        // — a named local overflows the stack here): the projected remaining leg is scaled by
        // timeRemaining = term − clamp(elapsed), exactly the kink-clamped factor the premise leans on.

        // Corner set mirrors SwapFormulas._entryTimeCorners: {tLo, tHi} plus the maturity-kink
        // point when the box straddles it (v is monotone in entryTime only per SIDE of the kink).
        uint256[3] memory tc = [tLo, tHi, 0];
        uint256 ntc = 2;
        if (nowTs > TERM) {
            uint256 tK = nowTs - TERM;
            if (tLo < tK && tK < tHi) {
                tc[2] = tK;
                ntc = 3;
            }
        }
        int256 lo = type(int256).max;
        int256 hi = type(int256).min;
        uint256[2] memory ic = [iLo, iHi];
        for (uint256 a = 0; a < ntc; a++) {
            for (uint256 b = 0; b < 2; b++) {
                int256 v = _val(n, rate, ic[b], tc[a], rt, cv, accrued, int256((h >> 96) % uint256(0.3e18)), oracle, nowTs);
                if (v < lo) lo = v;
                if (v > hi) hi = v;
            }
        }

        // sample an interior grid — no point may escape the corner bracket beyond rounding dust
        for (uint256 gi = 0; gi <= 4; gi++) {
            for (uint256 gj = 0; gj <= 4; gj++) {
                uint256 t = tLo + (tHi - tLo) * gi / 4;
                uint256 idx = iLo + (iHi - iLo) * gj / 4;
                int256 v = _val(n, rate, idx, t, rt, cv, accrued, int256((h >> 96) % uint256(0.3e18)), oracle, nowTs);
                assertLe(v, hi + DUST, "interior above corner-max: memberPnlRange premise unsound");
                assertGe(v, lo - DUST, "interior below corner-min: memberPnlRange premise unsound");
            }
        }
        // stress the kink neighborhood explicitly when straddling
        if (ntc == 3) {
            uint256[2] memory nearK = [tc[2] - 1, tc[2] + 1];
            for (uint256 a = 0; a < 2; a++) {
                if (nearK[a] <= tLo || nearK[a] >= tHi) continue;
                for (uint256 b = 0; b < 2; b++) {
                    int256 v = _val(n, rate, ic[b], nearK[a], rt, cv, accrued, int256((h >> 96) % uint256(0.3e18)), oracle, nowTs);
                    assertLe(v, hi + DUST, "kink neighborhood above corner-max");
                    assertGe(v, lo - DUST, "kink neighborhood below corner-min");
                }
            }
        }
    }

    /// @notice The regime the premise EXCLUDES — and why the fuzz's Cumulative rate floor is
    ///         load-bearing, not arbitrary. A compound accrued base (Cumulative, BUY_FIXED,
    ///         accrued mark) with a NEGATIVE base rate and a positive fee slice is
    ///         convex-plus-linear in entry time: its interior MINIMUM (centered where the folded
    ///         rate ~ 0, i.e. base ~ -(utilFee+riskPremium)) dips below the entry-time corner
    ///         bracket by up to notional*ln(1+y)^2/8, y = baseRate*term/YEAR. Member-level this
    ///         is blocked at entry: E512 reverts baseRate < 0 at buySwap on Cumulative BUY_FIXED
    ///         (the only combination that compounds), so only synthetic box corners (min member
    ///         rate x max member fees) can reconstruct a negative base, and only when within-bucket
    ///         fee dispersion exceeds the smallest member base rate. Production covers the
    ///         excursion explicitly — SwapFormulas._negFoldEscapeCover widens the accrued ranges —
    ///         so this witness pins the RAW dip against per-corner values, which stay uncovered.
    ///         Mechanized derivation of the full monotonicity lemma:
    ///         scripts/verify_entry_time_monotonicity.py.
    function test_compoundNegativeBase_interiorDip_outsidePremise() public pure {
        uint256 n = 1e13; // $10M at 6 decimals
        uint256 nowTs = T0 + TERM + 1 days;
        uint256 tLo = nowTs - TERM; // elapsed == TERM: the compound seam (straight-line value 0)
        uint256 tHi = nowTs - 1;

        // base rate -0.6% fed directly (the box now stores base, not the fee-inclusive swapRate). This
        // regime is unreachable in production after base-banding — E512 bars a negative member base on
        // Cumulative and fee dispersion no longer synthesizes one — but the compound dip math the escape
        // cover defends against is unchanged, so this pins that defensive bound.
        int256 negBase = -int256(UTIL_FEE + RISK_PREM);
        int256 vLo = _val(n, negBase, RAY, tLo, Types.RateType.BUY_FIXED, Types.RateConvention.Cumulative, true, 0, RAY, nowTs);
        int256 vHi = _val(n, negBase, RAY, tHi, Types.RateType.BUY_FIXED, Types.RateConvention.Cumulative, true, 0, RAY, nowTs);
        int256 vMid =
            _val(n, negBase, RAY, nowTs - TERM / 2, Types.RateType.BUY_FIXED, Types.RateConvention.Cumulative, true, 0, RAY, nowTs);
        int256 cornerMin = vLo < vHi ? vLo : vHi;
        assertLt(vMid, cornerMin - 10 * DUST, "negative base: interior must dip below the corner bracket");
        // depth honors the ln(1+y)^2/8 bound: y = -0.6%*30d/YEAR ~ -4.93e-4 => bound ~ 3.04e-8*n
        assertLt(cornerMin - vMid, int256(n / 30_000_000), "dip exceeds the ln(1+y)^2/8 bound");

        // Base rate >= 0 (base 2%, fed directly) restores interior containment.
        int256 r = 0.02e18;
        int256 pLo = _val(n, r, RAY, tLo, Types.RateType.BUY_FIXED, Types.RateConvention.Cumulative, true, 0, RAY, nowTs);
        int256 pHi = _val(n, r, RAY, tHi, Types.RateType.BUY_FIXED, Types.RateConvention.Cumulative, true, 0, RAY, nowTs);
        (int256 cLo, int256 cHi) = pLo < pHi ? (pLo, pHi) : (pHi, pLo);
        for (uint256 k = 1; k < 8; k++) {
            int256 v = _val(
                n, r, RAY, tLo + (uint256(TERM) - 1) * k / 8, Types.RateType.BUY_FIXED,
                Types.RateConvention.Cumulative, true, 0, RAY, nowTs
            );
            assertLe(v, cHi + DUST, "nonnegative base: interior above corners");
            assertGe(v, cLo - DUST, "nonnegative base: interior below corners");
        }
    }
}
