// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { Types } from "../contracts/interfaces/Types.sol";

/// @notice A bracketed bucket's corner enumeration is continuous in elapsed time at zero. A member
///         opened in the valuation block makes tHi == currentTime, and the (older index, tHi) corner
///         must still carry that index's realized growth: valuing it at 0 elapsed has to match valuing
///         it 1 second later to within one second of fixed/fee accrual. Without the 1s rule the
///         zero-elapsed corner drops the growth entirely, a jump of notional·(oracle/entry − 1)
///         (5% of notional here, far above the tolerance): every continuity test below fails.
contract BucketCornerZeroElapsed is Test {
    uint256 constant RAY = 1e27;
    uint256 constant YEAR = 365 days;
    uint256 constant NOW = 2_000_000_000;
    uint256 constant N = 1_000_000e6;

    function _params(Types.RateType rt, Types.RateConvention conv, uint256 tHi)
        internal
        pure
        returns (SwapFormulas.DualCornerParams memory p)
    {
        p.notional = N;
        p.rLo = 0.04e18;
        p.rHi = 0.07e18;
        p.iLo = RAY; // older member's entry index
        p.iHi = 105e25; // the same-block member's entry index == the oracle index
        p.fLo = 0.005e18;
        p.fHi = 0.012e18;
        p.tLo = NOW - 20 days;
        p.tHi = tHi;
        p.swapTerm = 30 days;
        p.rateType = rt;
        p.oracleIndex = 105e25;
        p.convention = conv;
        p.currentTime = NOW;
        p.leverageMultiplier = 2e18;
        p.fairProjectedRate = 0.06e18;
    }

    /// One second of the largest leg + fee rate on the box, both legs, with rounding headroom.
    function _oneSecondTol() internal pure returns (uint256) {
        return (N * (0.07e18 + 0.06e18 + 0.012e18) * 2) / (YEAR * 1e18) + 16;
    }

    function _absDiff(int256 a, int256 b) internal pure returns (uint256) {
        return a > b ? uint256(a - b) : uint256(b - a);
    }

    function _assertContinuous(Types.RateType rt, Types.RateConvention conv) internal pure {
        SwapFormulas.DualResult memory zero = SwapFormulas.calculateBucketPnLDualRange(_params(rt, conv, NOW));
        SwapFormulas.DualResult memory one = SwapFormulas.calculateBucketPnLDualRange(_params(rt, conv, NOW - 1));
        uint256 tol = _oneSecondTol();
        require(_absDiff(zero.accruedLo, one.accruedLo) <= tol, "accruedLo jumps at zero elapsed");
        require(_absDiff(zero.accruedHi, one.accruedHi) <= tol, "accruedHi jumps at zero elapsed");
        require(_absDiff(zero.fairLo, one.fairLo) <= tol, "fairLo jumps at zero elapsed");
        require(_absDiff(zero.fairHi, one.fairHi) <= tol, "fairHi jumps at zero elapsed");
    }

    function test_continuous_buyFixed_cumulative() public pure {
        _assertContinuous(Types.RateType.BUY_FIXED, Types.RateConvention.Cumulative);
    }

    function test_continuous_buyFloating_cumulative() public pure {
        _assertContinuous(Types.RateType.BUY_FLOATING, Types.RateConvention.Cumulative);
    }

    function test_continuous_buyFixed_spotRate() public pure {
        _assertContinuous(Types.RateType.BUY_FIXED, Types.RateConvention.SpotRate);
    }

    function test_continuous_buyFloating_spotRate() public pure {
        _assertContinuous(Types.RateType.BUY_FLOATING, Types.RateConvention.SpotRate);
    }

    function test_continuous_buyFixed_spotCompound() public pure {
        _assertContinuous(Types.RateType.BUY_FIXED, Types.RateConvention.SpotCompoundRate);
    }

    function test_continuous_buyFloating_spotCompound() public pure {
        _assertContinuous(Types.RateType.BUY_FLOATING, Types.RateConvention.SpotCompoundRate);
    }

    /// A single-index box (every member entered at the current index) has no growth to carry, so
    /// the zero-elapsed corner is unchanged by the rule: still continuous, no jump at open.
    function test_noGrowthBox_continuous() public pure {
        SwapFormulas.DualCornerParams memory z = _params(Types.RateType.BUY_FIXED, Types.RateConvention.Cumulative, NOW);
        SwapFormulas.DualCornerParams memory o = _params(Types.RateType.BUY_FIXED, Types.RateConvention.Cumulative, NOW - 1);
        z.iLo = z.oracleIndex;
        o.iLo = o.oracleIndex;
        SwapFormulas.DualResult memory zero = SwapFormulas.calculateBucketPnLDualRange(z);
        SwapFormulas.DualResult memory one = SwapFormulas.calculateBucketPnLDualRange(o);
        uint256 tol = _oneSecondTol();
        require(_absDiff(zero.accruedLo, one.accruedLo) <= tol, "accruedLo");
        require(_absDiff(zero.accruedHi, one.accruedHi) <= tol, "accruedHi");
    }
}
