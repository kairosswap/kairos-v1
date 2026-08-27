// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Test } from "forge-std/Test.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { Utils } from "../contracts/lib/Utils.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title VestConservativeFloorCapPinned
/// @notice Measures the scope of the forced-exit conservative vest floor
///         (jump = realizedNavChange + originalPoolBacking, PoolInternalsLib.vestSettlementJump's
///         fallback branch) on a cap-pinned book. The floor bounds what TRANSACTABLE prices release
///         when the swap departs; it is NOT an upper bound on the raw netted marginal the exact
///         branch measures. Fixture: a whale whose accrued loss is pinned at the bucket-level loss
///         clamp beside a net-positive survivor — the state where the with/without marks sit on
///         opposite sides of the clamp, so the clamp no longer telescopes to the departing member's
///         own backing. Pins both directions:
///           (1) the min-basis netted marginal sits below -originalPoolBacking by at least the
///               survivor's backing — the floor understates the NETTED-basis jump there; and
///           (2) the whale's own loss cap binds (the per-mark netting gate therefore keeps this
///               mark out of transactable netting) and its per-member-capped release telescopes to
///               exactly originalPoolBacking — the floor covers the TRANSACTABLE step.
contract VestConservativeFloorCapPinned is Test {
    uint256 internal constant RAY = 1e27;
    uint32 internal constant TERM = 180 days;
    uint256 internal constant T0 = 1_800_036_000;
    // A one-window float spike then calm: the whale (window open, entry index 1.00) has accrued
    // ~30% float against ~2% compounded fixed; the survivor (window close, entry index 1.28,
    // post-spike) has accrued ~1.6% float against ~1.8% fixed — net positive.
    uint256 internal constant NOW_T = T0 + 150 days;
    uint256 internal constant ORACLE_IDX = 1.30e27;
    uint256 internal constant LEV = 3e18;
    int256 internal constant PROJ = 0.05e18;

    struct Member {
        uint256 n;
        int256 rate;
        uint256 idx;
        uint256 t;
    }

    function _whale() internal pure returns (Member memory) {
        return Member({ n: 1e12, rate: 0.05e18, idx: RAY, t: T0 });
    }

    function _survivor() internal pure returns (Member memory) {
        return Member({ n: 1e12, rate: 0.055e18, idx: 1.28e27, t: T0 + 29 days });
    }

    /// Mirrors _swapMarginalMtmPnL's with_-reconstruction (every moment the netted marks read;
    /// fees zero throughout so the fee legs drop out) plus the real per-member collateral caps.
    function _add(Types.Bucket memory b, Member memory m) internal pure {
        b.lpNotional += m.n;
        b.weightedLpRate += m.rate * SwapFormulas.safeCast(m.n);
        b.weightedEntryTime += m.t * m.n;
        b.weightedInverseIndex += Math.mulDiv(m.n, RAY, m.idx);
        b.weightedEntryIndex += m.n * m.idx;
        uint256 absR = SwapFormulas.abs(m.rate);
        b.weightedRateSq += Math.mulDiv(m.n, absR * absR, 1e18);
        b.weightedRateTime += m.rate * SwapFormulas.safeCast(m.n * m.t);
        b.weightedTimeSq += m.n * (m.t * m.t);
        b.memberCount += 1;
        b.totalBuyerCollateral += SwapFormulas.calculateBuyerCollateral(m.n, m.rate, 0, 0, TERM, LEV);
        b.totalPoolBacking += SwapFormulas.calculateLPCollateral(m.n, m.rate, TERM, LEV);
    }

    /// Both netted marks, exactly as _markActiveBucket prices an active bucket at forced exit.
    function _marks(Types.Bucket memory b) internal pure returns (int256 accrued, int256 fair) {
        return SwapFormulas.calculateBucketNettedDual(
            b,
            TERM,
            Types.RateType.BUY_FIXED,
            PROJ,
            ORACLE_IDX,
            0,
            Types.RateConvention.Cumulative,
            Utils.compoundedAccrualBasis(Types.RateConvention.Cumulative, Types.RateType.BUY_FIXED),
            NOW_T
        );
    }

    /// Uncapped single-member accrued value (the bracket's per-member ground truth).
    function _raw(Member memory m) internal pure returns (int256) {
        Types.Bucket memory b;
        b.lpNotional = m.n;
        b.weightedLpRate = m.rate * SwapFormulas.safeCast(m.n);
        b.weightedEntryTime = m.t * m.n;
        b.weightedInverseIndex = Math.mulDiv(m.n, RAY, m.idx);
        b.weightedEntryIndex = m.n * m.idx;
        b.totalBuyerCollateral = uint256(type(int256).max);
        b.totalPoolBacking = uint256(type(int256).max);
        return SwapFormulas.calculateBucketUnrealizedPnL(
            b,
            TERM,
            Types.RateType.BUY_FIXED,
            0,
            ORACLE_IDX,
            0,
            Types.RateConvention.Cumulative,
            true,
            Utils.compoundedAccrualBasis(Types.RateConvention.Cumulative, Types.RateType.BUY_FIXED),
            NOW_T
        );
    }

    function _backing(Member memory m) internal pure returns (uint256) {
        return SwapFormulas.calculateLPCollateral(m.n, m.rate, TERM, LEV);
    }

    /// (1) The fallback floor is not an upper bound on the netted-basis jump: with the with-mark
    ///     pinned at the bucket-level loss clamp and the survivor mark positive, the min-basis
    ///     marginal is below -originalPoolBacking by at least the survivor's backing.
    function test_floorUnderstatesNettedMarginal_capPinned() public pure {
        Types.Bucket memory withB;
        _add(withB, _whale());
        _add(withB, _survivor());
        Types.Bucket memory withoutB;
        _add(withoutB, _survivor());

        (int256 accW, int256 fairW) = _marks(withB);
        (int256 accWo, int256 fairWo) = _marks(withoutB);

        // Staging is real: the with-mark sits exactly on the bucket-level loss clamp, the
        // survivor-only mark is positive and inside its own caps.
        assertEq(accW, -SwapFormulas.safeCast(withB.totalPoolBacking), "with-mark not clamp-pinned");
        assertGt(accWo, 0, "survivor mark not positive");
        assertLt(accWo, SwapFormulas.safeCast(withoutB.totalBuyerCollateral), "survivor mark clamped");

        int256 mAcc = accW - accWo;
        int256 mFair = fairW - fairWo;
        int256 marginal = mAcc < mFair ? mAcc : mFair;

        // The exact branch's jump exceeds the floor's by (-marginal) - originalPoolBacking...
        uint256 whaleBacking = _backing(_whale());
        assertLt(marginal, -SwapFormulas.safeCast(whaleBacking), "floor bound held; comment claim would be provable");
        // ...and that gap is at least the survivor's entire backing (the clamp-crossing term).
        uint256 gap = uint256(-marginal) - whaleBacking;
        assertGe(gap, withoutB.totalPoolBacking, "gap smaller than survivor backing");
    }

    /// (2) The same state is barred from transactable netting — the whale's own loss cap binds —
    ///     and on the per-member-capped basis the bracket route transacts on, the whale's release
    ///     telescopes to exactly originalPoolBacking: the floor covers the transactable step.
    function test_floorCoversTransactableRelease_capPinned() public pure {
        Member memory whale = _whale();
        Member memory surv = _survivor();
        int256 whaleRaw = _raw(whale);
        int256 survRaw = _raw(surv);
        int256 whaleBacking = SwapFormulas.safeCast(_backing(whale));

        // Whale's per-swap loss cap binds => the per-mark netting danger gate ("no per-swap cap can
        // bind") fails, routing every transactable price through the per-member-capped bracket.
        assertLt(whaleRaw, -whaleBacking, "whale cap does not bind; pin needs re-staging");

        // Survivor is cap-slack on both sides, so its capped value is identical with and without
        // the whale and cancels in the release.
        assertGt(survRaw, -SwapFormulas.safeCast(_backing(surv)), "survivor loss cap binds");
        assertLt(
            survRaw,
            SwapFormulas.safeCast(SwapFormulas.calculateBuyerCollateral(surv.n, surv.rate, 0, 0, TERM, LEV)),
            "survivor gain cap binds"
        );

        // Per-member-capped release across the whale's departure == its own backing == the floor's
        // originalPoolBacking term (executable form of the telescoping argument).
        int256 whaleCapped = whaleRaw < -whaleBacking ? -whaleBacking : whaleRaw;
        int256 release = (survRaw) - (whaleCapped + survRaw);
        assertEq(release, whaleBacking, "transactable release differs from originalPoolBacking");
    }
}
