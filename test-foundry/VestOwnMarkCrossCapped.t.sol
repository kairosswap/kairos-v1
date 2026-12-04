// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Test } from "forge-std/Test.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { Utils } from "../contracts/lib/Utils.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title VestOwnMarkCrossCapped
/// @notice Measures where the liquidation vest fallback's own mark (PoolInternalsLib._ownMark) and
///         the exact netted marginal (_swapMarginalMtmPnL) disagree. The vault adapter's
///         Conservative price nets each bucket and clamps only at the bucket level, so a member's
///         loss past its own backing is absorbed by a co-member's gain. When the gaining member
///         leaves, the loser drops back to its own clamp and the netted NAV steps up; the exact
///         path withholds that step, the own mark cannot see it.
///
///         Fixture (BUY_FIXED, Cumulative, no fees): a float spike between two entries in one
///         bucket. The survivor entered before it and owes the pool far less than it is owed
///         (pool-side liquidatable); the whale entered after it and is past its buyer collateral
///         (buyer-side liquidatable). Pins the size of the gap against the old worst-case reserve,
///         and that the same gap already exists, under the old fallback too, on the survivor's own
///         pool-side liquidation.
contract VestOwnMarkCrossCapped is Test {
    uint256 internal constant RAY = 1e27;
    uint32 internal constant TERM = 180 days;
    uint256 internal constant T0 = 1_800_036_000;
    uint256 internal constant NOW_T = T0 + 150 days;
    uint256 internal constant ORACLE_IDX = 1.302e27;
    uint256 internal constant LEV = 3e18;
    int256 internal constant RATE = 0.05e18;
    int256 internal constant PROJ = 0.05e18;

    struct Member {
        uint256 n;
        int256 rate;
        uint256 idx;
        uint256 t;
    }

    function _whale() internal pure returns (Member memory) {
        return Member({ n: 10e12, rate: RATE, idx: 1.30e27, t: T0 + 10 days });
    }

    function _survivor() internal pure returns (Member memory) {
        return Member({ n: 1e12, rate: RATE, idx: RAY, t: T0 });
    }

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
        b.totalBuyerCollateral += _collateral(m);
        b.totalPoolBacking += _backing(m);
    }

    function _collateral(Member memory m) internal pure returns (uint256) {
        return SwapFormulas.calculateBuyerCollateral(m.n, m.rate, 0, 0, TERM, LEV);
    }

    function _backing(Member memory m) internal pure returns (uint256) {
        return SwapFormulas.calculateLPCollateral(m.n, m.rate, TERM, LEV);
    }

    /// min(accrued, fair) of a bucket, exactly as _markActiveBucket prices it.
    function _mark(Types.Bucket memory b) internal pure returns (int256 accrued, int256 fair) {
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

    function _min(int256 a, int256 b) internal pure returns (int256) {
        return a < b ? a : b;
    }

    /// The departing member's exact netted marginal and its own mark, on vestSettlementJump's basis.
    function _exactAndOwn(Member memory leaving, Member memory staying)
        internal
        pure
        returns (int256 exact, int256 own)
    {
        Types.Bucket memory withB;
        _add(withB, leaving);
        _add(withB, staying);
        Types.Bucket memory withoutB;
        _add(withoutB, staying);
        Types.Bucket memory alone;
        _add(alone, leaving);
        (int256 accW, int256 fairW) = _mark(withB);
        (int256 accWo, int256 fairWo) = _mark(withoutB);
        (int256 accO, int256 fairO) = _mark(alone);
        exact = _min(accW - accWo, fairW - fairWo);
        own = _min(accO, fairO);
    }

    function _pos(int256 x) internal pure returns (uint256) {
        return x > 0 ? uint256(x) : 0;
    }

    function test_buyerSideLiquidation_ownMarkMissesCrossCapStep() public {
        Member memory whale = _whale();
        Member memory surv = _survivor();

        // Staging: whale past its buyer collateral, survivor past its own pool backing.
        (int256 whaleAlone, ) = _markSolo(whale);
        (int256 survAlone, ) = _markSolo(surv);
        assertEq(whaleAlone, SwapFormulas.safeCast(_collateral(whale)), "whale not at its collateral cap");
        assertEq(survAlone, -SwapFormulas.safeCast(_backing(surv)), "survivor not at its backing cap");

        (int256 exact, int256 own) = _exactAndOwn(whale, surv);
        int256 realized = SwapFormulas.safeCast(_collateral(whale));
        uint256 exactReserve = _pos(realized - exact);
        uint256 ownReserve = _pos(realized - own);
        uint256 oldReserve = _collateral(whale) + _backing(whale);

        emit log_named_uint("exact-path reserve", exactReserve);
        emit log_named_uint("own-mark reserve", ownReserve);
        emit log_named_uint("old worst-case reserve", oldReserve);
        emit log_named_uint("survivor backing", _backing(surv));
        emit log_named_uint("whale collateral + backing", oldReserve);

        assertEq(ownReserve, 0, "whale at its cap: own mark withholds nothing");
        assertGt(exactReserve, 0, "netted step exists");
        assertLe(exactReserve, oldReserve, "old worst case covered the netted step");
    }

    /// The same step on the survivor's own pool-side liquidation: the old fallback booked
    /// realized + backing = 0 there, so this gap predates the own-mark change.
    function test_poolSideLiquidation_oldFallbackAlsoMissesCrossCapStep() public {
        Member memory whale = _whale();
        Member memory surv = _survivor();
        (int256 exact, int256 own) = _exactAndOwn(surv, whale);
        int256 realized = -SwapFormulas.safeCast(_backing(surv));
        uint256 exactReserve = _pos(realized - exact);
        uint256 ownReserve = _pos(realized - own);
        uint256 oldReserve = _pos(realized + SwapFormulas.safeCast(_backing(surv)));

        emit log_named_uint("exact-path reserve", exactReserve);
        emit log_named_uint("own-mark reserve", ownReserve);
        emit log_named_uint("old worst-case reserve", oldReserve);

        assertGt(exactReserve, 0, "netted step exists");
        assertEq(ownReserve, 0, "own mark misses it");
        assertEq(oldReserve, 0, "old fallback missed it too");
    }

    function _markSolo(Member memory m) internal pure returns (int256 accrued, int256 fair) {
        Types.Bucket memory b;
        _add(b, m);
        return _mark(b);
    }
}
