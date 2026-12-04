// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { BucketBoundsLib } from "../../contracts/lib/BucketBoundsLib.sol";

/// @notice Halmos symbolic PROOF of the cap-after-netting algebra at the heart of the conservative
///         NAV-bounds fix. The differential fuzz (BucketBounds.t.sol / BucketBoundsAdversarial.t.sol)
///         verifies containment against exact per-swap-clamp ground truth on SAMPLED inputs — and a
///         plausible soundness argument was nonetheless wrong twice there (the Grüss envelope; the
///         maturity straddle). This proves the algebra itself for EVERY input in scope.
///
///         Target: `BucketBoundsLib.composeBounds` — the clamp-composition extracted as a pure,
///         divisor-free function precisely so it is decidable under symbolic execution (the mulDiv
///         cap VALUATIONS, whose symbolic divisors halmos cannot reason about, stay in `_boxMinCaps`
///         / `_dualPnlRanges`' coupled overshoot and are fed in as symbolic inputs here).
///         `composeBounds` is `internal`, so it INLINES into
///         this harness — no public-library delegatecall, no link graph to resolve (which is exactly
///         why a public `bucketPnLBounds` harness reverted on unlinked `Utils`/`SwapFormulas`).
///
///         THEOREM (per bucket): Σ clamp(vᵢ, −backingᵢ, colᵢ) ∈ [lower, upper].
///
///         The proof is only as honest as its premises. Two are ASSUMED here and carried by the fuzz
///         + monotonicity/coupling premise carriers (they are properties of `memberPnlRange` /
///         `_boxMinCaps` / the coupled overshoot, not of the algebra under test):
///           P1 (corner soundness): the box corners bound each member INDIVIDUALLY — with common
///              per-unit corner bounds [uLo, uHi] and notionals Nᵢ, every member's uncapped value
///              vᵢ ∈ [Nᵢ·uLo, Nᵢ·uHi], and pnlLo = n·uLo, pnlHi = n·uHi (n = ΣNᵢ). Encoding this
///              per-member (not just pnlLo ≤ Σvᵢ ≤ pnlHi) is essential: the weaker sum-only bracket
///              admits degenerate brackets production never emits and yields spurious breaches.
///              Carried by BucketCornerPremise.
///           P2′ (overshoot soundness): the rate/fee-coupled gain overshoot bounds the summed
///              per-member cap escapes — gainOvershoot ≥ Σ (vᵢ − colᵢ)⁺ — and the pool-side
///              box-minimum caps under-approximate every member's backing (capPoolMin ≤ backingᵢ,
///              capPoolMax ≥ capPoolMin). The buyer half is a property of the coupled enumeration
///              (SwapFormulas._foldOvershoot: per-member PnL and cap are linear in the fee/premium
///              box at fixed other corners and piecewise-linear across the rate axis with the
///              cap's ±MIN_RATE kinks injected as evaluation points, so the per-point max plus the
///              fold's integer/concavity pads over-approximates every interior member) — carried
///              by BucketCapCouplingPremise.
///         Everything else — the overshoot arithmetic, the liquidation slice, the dust margin, the
///         collateral intersection, and the interval-invert guard — is under proof, not assumed.
///
///         Containment is proven at the FAIR mark (liquidationIncentive irrelevant), and that single
///         proof DOMINATES the whole incentive axis: the liquidation slice `liqExt` is subtracted from
///         `lower` only (it never touches `upper`) and grows monotonically with the incentive, so the
///         accrued lower bound is always ≤ the fair lower bound and the accrued upper equals the fair
///         upper. Hence fair containment (the incentive=0, largest-`lower` worst case) implies accrued
///         containment for EVERY incentive. `check_composeBounds_liqExtOnlyLowersLower` confirms those
///         two structural facts symbolically at the MAX incentive (liqInc = WAD) — where the reward
///         `mulDiv(cap, WAD, WAD)` collapses to `cap`, sidestepping the 512-bit symbolic×symbolic
///         product that made a fully-symbolic-incentive proof intractable (280s solver, timeout). The
///         differential fuzz exercises the intermediate incentives directly.
///
///         Symbolic inputs are packed into `Inp` (a memory struct) rather than passed as ~13 loose
///         args: even under via_ir the flat form is 1 slot too deep for the stack scheduler.
///
///         Passing also proves composeBounds does not revert on any in-scope input (a reverting path
///         would fail the assertion) — i.e. adversarial box/collateral values cannot DoS the hot
///         getPoolBurnPrice / getLpValue path.
///
///         Run with: `pnpm halmos` (from packages/hardhat/). NOTE the suite is TWO contracts split
///         by SMT backend: the containment theorem lives in BucketBoundsBitwuzlaHalmos (run with
///         `--solver-command bitwuzla`) because its wide-but-linear queries are undecidable-in-
///         practice for halmos's built-in z3 (600s+ on goals bitwuzla closes in seconds), while the
///         mulDiv-carrying liqExt lemma is the exact converse (z3 8.6s, bitwuzla unknown) and stays
///         here on z3 with the other structural checks. Shared premises/model live in the abstract
///         base so the two legs cannot drift.
abstract contract BucketBoundsProofBase is Test {
    uint256 internal constant WAD = 1e18;

    // Bounds well inside int256 so intermediate sums/products cannot overflow (these are token
    // atoms and WAD-scaled per-unit PnLs in practice — the caps below dwarf any real position).
    int256 internal constant U_MAG = 1e18; // |per-unit PnL| ceiling
    uint256 internal constant CAP_MAX = 1e24; // collateral / cap ceiling

    // Two DISTINCT, TINY concrete notionals. The theorem is notional-linear (member i contributes
    // Nᵢ·uᵢ), so any heterogeneous split is representative. Small values matter under halmos's 256-bit
    // bitvector encoding: a multiply by a LARGE constant bit-blasts to a heavy circuit, and 400k/600k
    // empirically pushed the fair containment proof from ~36s to a 13-minute stall. 2 and 3 shrink the
    // corner products Nᵢ·u to near-nothing with no loss of generality — value/cap heterogeneity, which
    // is what the cap-after-netting divergence actually rides on, stays fully symbolic.
    uint256 internal constant N0 = 2;
    uint256 internal constant N1 = 3;

    // Two genuinely heterogeneous members (symbolic values within their per-notional corner ranges)
    // + the coupled gain overshoot and box-min pool caps.
    struct Inp {
        int256 uLo;
        int256 uHi;
        int256 v0;
        int256 v1;
        uint256 col0;
        uint256 col1;
        uint256 back0;
        uint256 back1;
        uint256 capPoolMin;
        uint256 capPoolMax;
    }

    // Mass-cap variant of Inp: the same two members under P1 (full-box per-unit range) plus the
    // Chebyshev-tightened range [loT, hiT] as FREE symbols constrained by premise P1″ (carried by
    // BucketMassCapPremise): the tightened range still contains the uncapped member sum, and
    // tightening is one-directional (full ⊆-ordering). The tightened overshoot is handled like the
    // production overshoot — proven at the premise-minimal ogMin on BOTH slots, bridged by the
    // overshoot-monotonicity lemma below.
    struct MassInp {
        int256 uLo;
        int256 uHi;
        int256 v0;
        int256 v1;
        uint256 col0;
        uint256 col1;
        uint256 back0;
        uint256 back1;
        uint256 capPoolMin;
        uint256 capPoolMax;
        int256 loT;
        int256 hiT;
    }

    function _clamp(int256 v, uint256 backing, uint256 col) internal pure returns (int256) {
        int256 lo = -int256(backing);
        int256 hi = int256(col);
        if (v < lo) return lo;
        if (v > hi) return hi;
        return v;
    }

    /// Applies premises P1/P2-pool to a symbolic two-member bucket and returns the production inputs
    /// to composeBounds plus the exact clamped-sum ground truth AND the premise-minimal coupled
    /// overshoot ogMin = Σ(vᵢ−colᵢ)⁺ — the WORST admissible overshoot for the lower bound (see the
    /// og-monotonicity lemma): production's coupled overshoot is ≥ ogMin (premise P2′, carried by
    /// BucketCapCouplingPremise), and a larger overshoot only lowers `lower`, so containment at
    /// ogMin dominates every admissible overshoot. Deriving ogMin from (vᵢ, colᵢ) — instead of
    /// leaving the overshoot a free symbol constrained by assumes — is what keeps the containment
    /// query solvable (the free-symbol form timed out at 600s across three encodings).
    function _setup2(Inp memory p)
        internal
        pure
        returns (int256 pnlLo, int256 pnlHi, int256 trueSum, uint256 totalCol, uint256 totalBacking, uint256 ogMin)
    {
        // magnitude scoping
        vm.assume(p.uLo >= -U_MAG && p.uLo <= U_MAG);
        vm.assume(p.uHi >= -U_MAG && p.uHi <= U_MAG);
        vm.assume(p.uLo <= p.uHi);
        vm.assume(p.col0 <= CAP_MAX && p.col1 <= CAP_MAX);
        vm.assume(p.back0 <= CAP_MAX && p.back1 <= CAP_MAX);
        vm.assume(p.capPoolMin <= CAP_MAX && p.capPoolMax <= CAP_MAX);

        // P1 — corners bound each member individually (common per-unit range, own notional:
        // N0 = 2, N1 = 3). The Nᵢ products are built ADDITIVELY in an unchecked block (|u| ≤ U_MAG
        // makes overflow impossible): checked int mul would inject its `(a*b)/a == b` guard as an
        // uninterpreted division into every SMT query, and even unchecked bvmul-by-constant left
        // z3 unable to close the 5·u = 2·u + 3·u decomposition the containment chain needs — built
        // as sums, pnlLo/pnlHi ARE syntactically Σ of the member bounds and no such identity is
        // ever required.
        int256 v0Lo;
        int256 v0Hi;
        int256 v1Lo;
        int256 v1Hi;
        unchecked {
            v0Lo = p.uLo + p.uLo; // N0·uLo
            v0Hi = p.uHi + p.uHi;
            v1Lo = p.uLo + p.uLo + p.uLo; // N1·uLo
            v1Hi = p.uHi + p.uHi + p.uHi;
            pnlLo = v0Lo + v1Lo; // (N0+N1)·uLo, definitionally the member-bound sum
            pnlHi = v0Hi + v1Hi;
        }
        vm.assume(p.v0 >= v0Lo && p.v0 <= v0Hi);
        vm.assume(p.v1 >= v1Lo && p.v1 <= v1Hi);

        // P2-pool — the box-minimum pool caps under-approximate each member's own backing.
        vm.assume(p.capPoolMin <= p.back0 && p.capPoolMin <= p.back1);
        vm.assume(p.capPoolMax >= p.capPoolMin);

        // The premise-minimal buyer overshoot, DERIVED (not symbolic): ogMin = Σ(vᵢ−colᵢ)⁺.
        int256 a = p.v0 - int256(p.col0);
        int256 b = p.v1 - int256(p.col1);
        ogMin = (a > 0 ? uint256(a) : 0) + (b > 0 ? uint256(b) : 0);

        // Production feeds the aggregate posted collateral (= the member totals) to the final clamp.
        totalCol = p.col0 + p.col1;
        totalBacking = p.back0 + p.back1;

        trueSum = _clamp(p.v0, p.back0, p.col0) + _clamp(p.v1, p.back1, p.col1);
    }
}

/// @notice The BITWUZLA leg — exactly the checks whose queries z3 cannot decide (see the base doc).
///         Run via `halmos --match-contract BitwuzlaHalmos --solver-command bitwuzla` with a raised
///         per-assertion ceiling (the hardest queries are ~50s standalone and halmos runs solver
///         processes in parallel, so CPU contention needs headroom over the 120s default).
contract BucketBoundsBitwuzlaHalmos is BucketBoundsProofBase {
    // NOTE: the two production regimes NOT proven with their own symbolic check are each a COROLLARY
    // of a monotonicity lemma below — the same dominance pattern on two axes:
    //   (1) ACCRUED MARK (accruedOnly = true; a direct proof carries the reward mulDiv across ~7.8k
    //       paths and times out):
    //         fair:  lower_fair ≤ trueSum ≤ upper_fair                       (containsClampedSum_fair)
    //         lemma: upper_acc == upper_fair AND lower_acc ≤ lower_fair      (liqExtOnlyLowersLower)
    //   (2) THE PRODUCTION OVERSHOOT (any og ≥ ogMin; a free-symbol og makes the containment query
    //       solver-intractable):
    //         at ogMin: lower(ogMin) ≤ trueSum ≤ upper                       (containsClampedSum_fair)
    //         lemma:    og↑ ⇒ upper unchanged AND lower only ↓               (gainOvershootOnlyLowersLower)
    //       Production's coupled overshoot satisfies og ≥ ogMin = Σ(vᵢ−colᵢ)⁺ — premise P2′, carried
    //       by BucketCapCouplingPremise — so lower(og) ≤ lower(ogMin) ≤ trueSum ≤ upper.
    // Both lemmas hold pointwise at a fixed input vector; production's accrued and fair marks are
    // each such a vector (each mark's ranges paired with its OWN coupled overshoot), so composing
    // (1) and (2): lower_acc(og) ≤ lower_fair(og) ≤ lower_fair(ogMin) ≤ trueSum ≤ upper.   ∎

    /// @notice THE cap-after-netting theorem at the FAIR mark (accruedOnly = false), at the
    ///         premise-minimal coupled overshoot ogMin = Σ(vᵢ−colᵢ)⁺: the exact per-member-clamped
    ///         sum is contained in composeBounds' [lower, upper]. This is the worst case on BOTH
    ///         dominated axes — no liquidation slice ⇒ largest `lower`, and the smallest admissible
    ///         overshoot ⇒ largest `lower` — so via the two lemmas it dominates the accrued mark for
    ///         every incentive AND every production overshoot (see NOTE above).
    function check_composeBounds_containsClampedSum_fair(Inp memory p) external pure {
        (int256 pnlLo, int256 pnlHi, int256 trueSum, uint256 totalCol, uint256 totalBacking, uint256 ogMin) =
            _setup2(p);

        (int256 lower, int256 upper) = BucketBoundsLib.composeBounds(
            pnlLo, pnlHi, ogMin, p.capPoolMin, p.capPoolMax, 2, 0, false, totalCol, totalBacking
        );

        assert(lower <= trueSum);
        assert(trueSum <= upper);
    }

    // ── MASS-CAP COMBINE: the corollary chain ──────────────────────────────────────────────────
    // composeMassCapBounds is max-of-lowers / min-of-uppers over three composeBounds calls with
    // mixed full/tightened inputs (pinned DEFINITIONALLY by check_composeMassCapBounds_isArmMaxMin
    // in the z3 leg). A monolithic containment proof over the whole combine multiplies the three
    // calls' path sets and stalls both backends, so the theorem is decomposed per ARM — a max of
    // sound lower bounds is a sound lower bound, and a min of sound uppers is a sound upper:
    //   l1/u1 arm (full inputs)   — the base theorem check_composeBounds_containsClampedSum_fair;
    //   l2 arm (tightened inputs) — check_massCapLowerArm below (premise P1″: loT ≤ Σvᵢ; the
    //       nearLiqExt subtraction and its floor only lower l2 further — sound unconditionally);
    //   u3 arm (pnlLoFull, hiT)   — check_massCapUpperArm below: the mint-side lossOvershoot must
    //       come from the FULL loss floor (a near member's per-notional loss can sit at the
    //       full-box extreme) while hiT bounds the uncapped sum (P1″). This is the arm a naive
    //       combine gets wrong, and it would produce a counterexample here if the combine fed the
    //       tightened lower to the loss floor.
    // Production's overshoots bridge exactly as in the base proof: each arm is a composeBounds
    // call, so gainOvershootOnlyLowersLower / liqExtOnlyLowersLower apply per arm (og ≥ ogMin by
    // P2′ for the full fold and P2′-composite for the tightened one; accruedOnly adds liqExt /
    // nearLiqExt, both lower-only), and max/min composition preserves per-arm dominance
    // directions.   ∎

    /// @notice Mass-cap LOWER arm: composeBounds on the Chebyshev-tightened range still
    ///         under-bounds the clamped sum, with [loT, hiT] a FREE symbol under premise P1″
    ///         (loT ≤ Σvᵢ ≤ hiT — carried by BucketMassCapPremise) and the overshoot at the
    ///         premise-minimal ogMin. Sum-only premises suffice for the lower chain
    ///         (lower ≤ Σvᵢ − Σ(vᵢ−colᵢ)⁺ ≤ Σclamp); the per-member structure is only needed on
    ///         the upper arm.
    function check_massCapLowerArm_containsClampedSum_fair(MassInp memory q) external pure {
        Inp memory p = _toInp(q);
        (int256 pnlLo, int256 pnlHi, int256 trueSum, uint256 totalCol, uint256 totalBacking, uint256 ogMin) =
            _setup2(p);
        int256 vSum;
        unchecked {
            vSum = p.v0 + p.v1; // |vᵢ| ≤ 3·U_MAG — no overflow
        }
        vm.assume(q.loT >= pnlLo && q.hiT <= pnlHi);
        vm.assume(q.loT <= vSum && vSum <= q.hiT);

        (int256 lower,) = BucketBoundsLib.composeBounds(
            q.loT, q.hiT, ogMin, p.capPoolMin, p.capPoolMax, 2, 0, false, totalCol, totalBacking
        );

        assert(lower <= trueSum);
    }

    /// @notice Mass-cap UPPER arm: composeBounds at (pnlLoFull, hiT) still upper-bounds the
    ///         clamped sum — the loss overshoot from the FULL-box floor covers every member's
    ///         clamp inflation (per-member P1), while hiT bounds the uncapped sum (P1″).
    function check_massCapUpperArm_containsClampedSum_fair(MassInp memory q) external pure {
        Inp memory p = _toInp(q);
        (int256 pnlLo, int256 pnlHi, int256 trueSum, uint256 totalCol, uint256 totalBacking,) = _setup2(p);
        int256 vSum;
        unchecked {
            vSum = p.v0 + p.v1;
        }
        vm.assume(q.loT >= pnlLo && q.hiT <= pnlHi);
        vm.assume(q.loT <= vSum && vSum <= q.hiT);

        (, int256 upper) = BucketBoundsLib.composeBounds(
            pnlLo, q.hiT, 0, p.capPoolMin, p.capPoolMax, 2, 0, false, totalCol, totalBacking
        );

        assert(trueSum <= upper);
    }

    function _toInp(MassInp memory q) internal pure returns (Inp memory p) {
        p.uLo = q.uLo;
        p.uHi = q.uHi;
        p.v0 = q.v0;
        p.v1 = q.v1;
        p.col0 = q.col0;
        p.col1 = q.col1;
        p.back0 = q.back0;
        p.back1 = q.back1;
        p.capPoolMin = q.capPoolMin;
        p.capPoolMax = q.capPoolMax;
    }

    // ── CLAMP ENVELOPE ─────────────────────────────────────────────────────────────────────────
    // clampEnvelope bounds Σ clamp(vᵢ, −backingᵢ, colᵢ) by [min(pnlLo, capBuyerMin),
    // max(pnlHi, −capPoolMin)]. Its premise is PER UNIT: the box-min caps are notional × the smallest
    // per-unit cap, so capBuyerMin = n·cbu with colᵢ ≥ Nᵢ·cbu, and capPoolMin = n·bpu with
    // backingᵢ ≥ Nᵢ·bpu (BucketBoundsLib._boxMinCaps: "every real member's own cap is ≥ these").
    // Proven at the fair mark; the accrued mark's reward slice only lowers `lower`
    // (check_clampEnvelope_liqExtOnlyLowersLower in the z3 leg).

    struct EnvInp {
        int256 uLo;
        int256 uHi;
        int256 v0;
        int256 v1;
        uint256 col0;
        uint256 col1;
        uint256 back0;
        uint256 back1;
        int256 cbu; // per-unit box-min buyer cap
        int256 bpu; // per-unit box-min pool backing
    }

    function check_clampEnvelope_containsClampedSum_fair(EnvInp memory p) external pure {
        vm.assume(p.uLo >= -U_MAG && p.uLo <= U_MAG);
        vm.assume(p.uHi >= -U_MAG && p.uHi <= U_MAG);
        vm.assume(p.uLo <= p.uHi);
        vm.assume(p.cbu >= 0 && p.cbu <= U_MAG);
        vm.assume(p.bpu >= 0 && p.bpu <= U_MAG);
        vm.assume(p.col0 <= CAP_MAX && p.col1 <= CAP_MAX);
        vm.assume(p.back0 <= CAP_MAX && p.back1 <= CAP_MAX);

        int256 pnlLo;
        int256 pnlHi;
        int256 capB;
        int256 capP;
        unchecked {
            // Built additively (N0 = 2, N1 = 3), as in _setup2.
            vm.assume(p.v0 >= p.uLo + p.uLo && p.v0 <= p.uHi + p.uHi);
            vm.assume(p.v1 >= p.uLo + p.uLo + p.uLo && p.v1 <= p.uHi + p.uHi + p.uHi);
            vm.assume(int256(p.col0) >= p.cbu + p.cbu && int256(p.col1) >= p.cbu + p.cbu + p.cbu);
            vm.assume(int256(p.back0) >= p.bpu + p.bpu && int256(p.back1) >= p.bpu + p.bpu + p.bpu);
            pnlLo = (p.uLo + p.uLo) + (p.uLo + p.uLo + p.uLo);
            pnlHi = (p.uHi + p.uHi) + (p.uHi + p.uHi + p.uHi);
            capB = (p.cbu + p.cbu) + (p.cbu + p.cbu + p.cbu);
            capP = (p.bpu + p.bpu) + (p.bpu + p.bpu + p.bpu);
        }
        int256 trueSum = _clamp(p.v0, p.back0, p.col0) + _clamp(p.v1, p.back1, p.col1);

        (int256 lower, int256 upper) = BucketBoundsLib.clampEnvelope(
            pnlLo, pnlHi, uint256(capB), uint256(capP), uint256(capP), 2, 0, false, p.col0 + p.col1,
            p.back0 + p.back1
        );

        assert(lower <= trueSum);
        assert(trueSum <= upper);
    }
}

/// @notice The z3 (default-backend) leg — the structural lemmas, including the mulDiv-carrying
///         liqExt lemma that is the exact converse of the containment split (z3 8.6s, bitwuzla
///         unknown). Runs in the plain `halmos --match-contract '...Halmos'` invocation.
contract BucketBoundsHalmos is BucketBoundsProofBase {
    /// @notice Overshoot monotonicity lemma — the bridge from the ogMin proof (in the bitwuzla leg) to
    ///         coupled overshoot (og ≥ ogMin by premise P2′). composeBounds SUBTRACTS gainOvershoot
    ///         from `lower` and never touches `upper` with it; the floor/cap/invert clamps preserve
    ///         the direction. Structural (no member premises), so it takes the composeBounds inputs
    ///         directly — the same shape as the liqExt lemma.
    function check_composeBounds_gainOvershootOnlyLowersLower(
        int256 pnlLo,
        int256 pnlHi,
        uint256 og1,
        uint256 og2,
        uint256 capPoolMin,
        uint256 capPoolMax,
        uint256 totalCol,
        uint256 totalBacking
    ) external pure {
        vm.assume(pnlLo <= pnlHi);
        vm.assume(pnlLo >= -2 * int256(CAP_MAX) && pnlHi <= 2 * int256(CAP_MAX));
        vm.assume(og1 <= og2 && og2 <= CAP_MAX);
        vm.assume(capPoolMin <= CAP_MAX);
        vm.assume(capPoolMax >= capPoolMin && capPoolMax <= CAP_MAX);
        vm.assume(totalCol <= 2 * CAP_MAX && totalBacking <= 2 * CAP_MAX);

        // Proven at the FAIR shape (liqInc = 0, accruedOnly = false) — the configuration the
        // corollary chain consumes (the liqExt lemma bridges fair → accrued at a FIXED overshoot),
        // and the shape with no mulDiv at all.
        (int256 lo1, int256 up1) = BucketBoundsLib.composeBounds(
            pnlLo, pnlHi, og1, capPoolMin, capPoolMax, 2, 0, false, totalCol, totalBacking
        );
        (int256 lo2, int256 up2) = BucketBoundsLib.composeBounds(
            pnlLo, pnlHi, og2, capPoolMin, capPoolMax, 2, 0, false, totalCol, totalBacking
        );

        assert(up2 == up1); // the overshoot never moves the mint side
        assert(lo2 <= lo1); // a larger overshoot only lowers the burn side
    }

    /// @notice liqExt safety lemma — the accrued mark's ONLY delta from the fair mark. Turning on
    ///         accruedOnly adds the liquidation slice, which composeBounds SUBTRACTS from `lower` and
    ///         never adds to `upper`. This is what makes fair containment dominate the accrued mark for
    ///         every incentive: `upper` unchanged and `lower` only lower ⇒ fair containment ⇒ accrued
    ///         containment (see the corollary NOTE above the fair check).
    ///         Proven at the MAX incentive (liqInc = WAD): the slice grows monotonically with the
    ///         incentive, so WAD is its largest value — the tightest case for "lower only goes down" —
    ///         and at WAD the reward mulDiv(cap, WAD, WAD) collapses to `cap`, sidestepping the 512-bit
    ///         symbolic×symbolic product that made a fully-symbolic-incentive proof time out (280s).
    /// @dev A STRUCTURAL property of composeBounds (independent of the member premises), so it takes
    ///      the composeBounds inputs directly — fewer symbolic dims, no member derivation.
    function check_composeBounds_liqExtOnlyLowersLower(
        int256 pnlLo,
        int256 pnlHi,
        uint256 gainOvershoot,
        uint256 capPoolMin,
        uint256 capPoolMax,
        uint256 totalCol,
        uint256 totalBacking
    ) external pure {
        vm.assume(pnlLo <= pnlHi);
        vm.assume(pnlLo >= -2 * int256(CAP_MAX) && pnlHi <= 2 * int256(CAP_MAX));
        vm.assume(gainOvershoot <= CAP_MAX && capPoolMin <= CAP_MAX);
        vm.assume(capPoolMax >= capPoolMin && capPoolMax <= CAP_MAX);
        vm.assume(totalCol <= 2 * CAP_MAX && totalBacking <= 2 * CAP_MAX);

        (int256 loFair, int256 upFair) = BucketBoundsLib.composeBounds(
            pnlLo, pnlHi, gainOvershoot, capPoolMin, capPoolMax, 2, 0, false, totalCol, totalBacking
        );
        (int256 loAcc, int256 upAcc) = BucketBoundsLib.composeBounds(
            pnlLo, pnlHi, gainOvershoot, capPoolMin, capPoolMax, 2, WAD, true, totalCol, totalBacking
        );

        assert(upAcc == upFair); // the slice never moves the mint side
        assert(loAcc <= loFair); // the slice only lowers the burn side (largest at liqInc = WAD)
    }

    /// @notice The clamp envelope's accrued mark only lowers `lower` against its fair mark and leaves
    ///         `upper` unchanged, at the maximum incentive, so the fair containment proof
    ///         (check_clampEnvelope_containsClampedSum_fair) covers the accrued mark.
    function check_clampEnvelope_liqExtOnlyLowersLower(
        int256 pnlLo,
        int256 pnlHi,
        uint256 capBuyerMin,
        uint256 capPoolMin,
        uint256 capPoolMax,
        uint256 totalCol,
        uint256 totalBacking
    ) external pure {
        vm.assume(pnlLo <= pnlHi);
        vm.assume(pnlLo >= -2 * int256(CAP_MAX) && pnlHi <= 2 * int256(CAP_MAX));
        vm.assume(capBuyerMin <= CAP_MAX && capPoolMin <= CAP_MAX);
        vm.assume(capPoolMax >= capPoolMin && capPoolMax <= CAP_MAX);
        vm.assume(totalCol <= 2 * CAP_MAX && totalBacking <= 2 * CAP_MAX);

        (int256 loFair, int256 upFair) = BucketBoundsLib.clampEnvelope(
            pnlLo, pnlHi, capBuyerMin, capPoolMin, capPoolMax, 2, 0, false, totalCol, totalBacking
        );
        (int256 loAcc, int256 upAcc) = BucketBoundsLib.clampEnvelope(
            pnlLo, pnlHi, capBuyerMin, capPoolMin, capPoolMax, 2, WAD, true, totalCol, totalBacking
        );

        assert(upAcc == upFair);
        assert(loAcc <= loFair);
    }

    /// @notice Interval well-formedness: lower ≤ upper for EVERY input — the bucket can never price a
    ///         mint (upper) below a burn (lower), which would be a free round-trip. Unconditional:
    ///         composeBounds' final invert guard (lower := upper when lower > upper) forces it whatever
    ///         the box/collateral values are, so it needs NO member premises and takes the
    ///         composeBounds inputs directly — a superset of any coherent bucket (stale-wide boxes
    ///         included), so strictly stronger, and far fewer paths than routing through _setup2.
    function check_composeBounds_wellFormed(
        int256 pnlLo,
        int256 pnlHi,
        uint256 gainOvershoot,
        uint256 capPoolMin,
        uint256 capPoolMax,
        uint256 totalCol,
        uint256 totalBacking
    ) external pure {
        vm.assume(pnlLo <= pnlHi);
        vm.assume(pnlLo >= -2 * int256(CAP_MAX) && pnlHi <= 2 * int256(CAP_MAX));
        vm.assume(gainOvershoot <= CAP_MAX && capPoolMin <= CAP_MAX);
        vm.assume(capPoolMax >= capPoolMin && capPoolMax <= CAP_MAX);
        vm.assume(totalCol <= 2 * CAP_MAX && totalBacking <= 2 * CAP_MAX);

        (int256 lower, int256 upper) = BucketBoundsLib.composeBounds(
            pnlLo, pnlHi, gainOvershoot, capPoolMin, capPoolMax, 2, WAD, true, totalCol, totalBacking
        );

        assert(lower <= upper);
    }

    /// @notice Collateral floor: lower ≥ -totalPoolBacking — the burn side can never claim the pool
    ///         owes more than its posted backing. The intersection clamp floors `lower` to
    ///         -totalBacking; the only thing that could then carry it below is the invert guard
    ///         (lower := upper when lower > upper) firing with upper < -totalBacking. But upper is
    ///         itself ≥ -totalBacking whenever capPoolMin ≤ totalBacking: in the worst case upper
    ///         reduces to -capPoolMin + dust, and capPoolMin ≤ totalBacking gives -capPoolMin ≥
    ///         -totalBacking. So the guard can never breach the floor. That single pool-side premise
    ///         (box-min backing ≤ summed backing — true of every bucket) is all it needs; no
    ///         member-value structure, so it takes the composeBounds inputs directly over a
    ///         wider-than-coherent-bucket domain. Proven at liqInc = WAD, the MAXIMUM slice, which
    ///         drives `lower` furthest down and so is the tightest test of the floor.
    function check_composeBounds_lowerWithinPoolBacking(
        int256 pnlLo,
        int256 pnlHi,
        uint256 gainOvershoot,
        uint256 capPoolMin,
        uint256 capPoolMax,
        uint256 totalCol,
        uint256 totalBacking
    ) external pure {
        vm.assume(pnlLo <= pnlHi);
        vm.assume(pnlLo >= -2 * int256(CAP_MAX) && pnlHi <= 2 * int256(CAP_MAX));
        vm.assume(gainOvershoot <= CAP_MAX && capPoolMin <= CAP_MAX);
        vm.assume(capPoolMax >= capPoolMin && capPoolMax <= CAP_MAX);
        vm.assume(totalCol <= 2 * CAP_MAX && totalBacking <= 2 * CAP_MAX);
        vm.assume(capPoolMin <= totalBacking); // box-min backing ≤ summed backing — holds for any bucket

        (int256 lower,) = BucketBoundsLib.composeBounds(
            pnlLo, pnlHi, gainOvershoot, capPoolMin, capPoolMax, 2, WAD, true, totalCol, totalBacking
        );

        assert(lower >= -int256(totalBacking));
    }

    /// @notice Mass-cap interval well-formedness: lower ≤ upper unconditionally (the combine ends
    ///         with its own invert guard, mirroring composeBounds') — the mass cap can never open a
    ///         free mint/burn round-trip, whatever the tightened inputs claim. The overshoot /
    ///         nearLiqExt monotonicity axes need no combine-level lemma: each arm is a plain
    ///         composeBounds call, so gainOvershootOnlyLowersLower and liqExtOnlyLowersLower apply
    ///         per arm, the nearLiqExt subtraction + floor is lower-only by inspection, and
    ///         max-of-lowers / min-of-uppers preserves the per-arm directions (see the corollary
    ///         NOTE in the bitwuzla leg).
    function check_composeMassCapBounds_wellFormed(
        int256 pnlLo,
        int256 pnlHi,
        int256 loT,
        int256 hiT,
        uint256 overFull,
        uint256 overT,
        uint256 nearLiqExt,
        uint256 capPoolMin,
        uint256 capPoolMax,
        uint256 totalCol,
        uint256 totalBacking
    ) external pure {
        vm.assume(pnlLo <= pnlHi);
        vm.assume(pnlLo >= -2 * int256(CAP_MAX) && pnlHi <= 2 * int256(CAP_MAX));
        vm.assume(loT >= pnlLo && hiT <= pnlHi && loT <= hiT);
        vm.assume(overFull <= CAP_MAX && overT <= CAP_MAX && nearLiqExt <= CAP_MAX);
        vm.assume(capPoolMin <= CAP_MAX);
        vm.assume(capPoolMax >= capPoolMin && capPoolMax <= CAP_MAX);
        vm.assume(totalCol <= 2 * CAP_MAX && totalBacking <= 2 * CAP_MAX);

        (int256 lower, int256 upper) = BucketBoundsLib.composeMassCapBounds(
            pnlLo, pnlHi, overFull, loT, hiT, overT, nearLiqExt, capPoolMin, capPoolMax, 2, WAD, true,
            totalCol, totalBacking
        );

        assert(lower <= upper);
    }
}
