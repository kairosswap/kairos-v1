// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title VestBracketReleaseDirectionTest
/// @notice Direction pin for the bracketed-regime vest-continuity caveat (ghost-corner-findings.md
///         #9). When a bucket is cap-bound its burn price carries a conservative bracket haircut;
///         when the cap-binding member exits, that haircut releases and the burn price steps UP.
///         The forced-exit vest measures the jump on the NETTED mark, so the bracket component of
///         that step is not vested — it lands in the share price at once.
///
///         The finding is INFO because the step is not JIT-capturable: the per-LP profit-vest cap
///         (SwapCore.withdrawCollateral / getLpValue: burn capped at min(price, entryPrice) while
///         the deposit's vest window is open) means a depositor who mints right before the exit is
///         held at their entry price and cannot realize the released step, while incumbents past
///         their vest window do capture it. This file pins that direction end-to-end:
///           (a) the cap-bound bucket really brackets (fair > burn before the exit);
///           (b) the burn price steps UP when the cap-binding member exits (release is real);
///           (c) a JIT depositor's realizable value stays at their deposit — no capture;
///           (d) an incumbent LP's realizable value rises across the exit — release to incumbents.
contract VestBracketReleaseDirectionTest is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;
    bytes32 internal mkt;

    uint64 internal constant LEV = 6e18; // thin backing so the buyer-side cap binds under the gain
    uint32 internal constant TERM = 90 days;
    uint32 internal constant NB = 25;
    uint32 internal constant BI = (uint32(TERM) + 5) / 6; // E705/E729
    uint256 internal constant INCUMBENT_LP = 300_000e6;
    uint256 internal constant JIT_LP = 100_000e6;
    uint256 internal constant NOTIONAL = 1_000_000e6;

    bytes32 internal capMember; // the cap-binding swap we exit

    function setUp() public override {
        super.setUp();

        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();
        rpO.setValue(0);
        refO.setValue(0.05e18);
        baseO.setValue(0.05e18);
        floatBaseO.setValue(0.05e18);

        // SpotRate: gated OUT of danger-gate netting, so a heterogeneous bucket takes the composition
        // bracket — the regime this finding lives in. Zero util slope ⇒ swapRate == baseRate.
        (mkt, ) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            LEV, TERM, 0, 0.9e18, 0, true, DEFAULT_EARLY_EXIT_FEE, 0, NB, BI,
            address(rpO), address(rpO), false, 1, Types.RateConvention.SpotRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), 0, type(uint256).max
        );

        // Incumbent LP in at t0 — its 12h profit-vest window is long expired by exit time.
        _supplyCollateral(lp1, mkt, INCUMBENT_LP);

        // Two heterogeneous co-located buyers (6% / 5.5%, both band 4 = (5.26,8]).
        baseO.setValue(0.06e18); floatBaseO.setValue(0.06e18); swapCore.updateMarketRateIndex(mkt);
        capMember = _buySwap(buyer1, mkt, NOTIONAL);
        baseO.setValue(0.055e18); floatBaseO.setValue(0.055e18);
        _buySwap(buyer2, mkt, NOTIONAL);

        // Drive realized floating sharply negative: LP gain runs past buyer collateral ⇒ buyer-side
        // caps bind ⇒ the bucket prices on the conservative bracket, not a netted point.
        refO.setValue(-2.0e18);
        _advanceTime(TERM - 1 days);
        swapCore.updateMarketRateIndex(mkt);
    }

    function _exitEarly(bytes32 swapId, address buyer) internal {
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });
        vm.prank(buyer);
        swapCore.exitSwapEarly(reqs, buyer);
    }

    /// (a) Confirm the staged bucket is actually in the bracketed regime: the fair mark sits above
    ///     the burn mark, i.e. the LP eats a cap-bind haircut on withdrawal. Guards the whole file —
    ///     if this ever nets to a point, the release being tested doesn't exist.
    function test_stagedBucketIsBracketed() public view {
        uint256 fair = swapCore.getPoolSharePrice(mkt);
        uint256 burn = swapCore.getPoolBurnPrice(mkt);
        assertGt(fair, burn, "bucket did not bracket - no cap-bind haircut to release");
    }

    /// (b)+(d) The cap-binding member's exit releases the bracket haircut into the burn price, and
    ///         an incumbent LP (vest long expired) captures it: getLpValue rises across the exit.
    function test_capBindExit_stepsUpBurn_incumbentCaptures() public {
        (, uint256 burnBefore) = swapCore.getPoolMintAndBurnPrice(mkt);
        uint256 incumbentBefore = swapCore.getLpValue(mkt, lp1);

        _exitEarly(capMember, buyer1);

        (, uint256 burnAfter) = swapCore.getPoolMintAndBurnPrice(mkt);
        uint256 incumbentAfter = swapCore.getLpValue(mkt, lp1);

        emit log_named_uint("burn before exit", burnBefore);
        emit log_named_uint("burn after exit", burnAfter);
        emit log_named_uint("incumbent value before", incumbentBefore);
        emit log_named_uint("incumbent value after", incumbentAfter);

        assertGt(burnAfter, burnBefore, "cap-bind exit did not step up the burn price");
        assertGt(incumbentAfter, incumbentBefore, "incumbent LP did not capture the released step");
    }

    /// (c) A JIT depositor who mints right before the cap-binding exit cannot capture the released
    ///     step: the per-LP profit-vest cap holds its burn at entryPrice for the vest window, so its
    ///     realizable value never exceeds what it deposited. Contrast with the incumbent in (b).
    function test_capBindExit_jitDepositorCannotCapture() public {
        // JIT LP deposits at the current (pre-exit) mint price — vest window now open.
        _supplyCollateral(lp3, mkt, JIT_LP);
        uint256 jitValueBefore = swapCore.getLpValue(mkt, lp3);

        _exitEarly(capMember, buyer1);

        uint256 jitValueAfter = swapCore.getLpValue(mkt, lp3);
        emit log_named_uint("JIT deposit", JIT_LP);
        emit log_named_uint("JIT value before exit", jitValueBefore);
        emit log_named_uint("JIT value after exit", jitValueAfter);

        // The released step does not flow to the just-minted LP: capped at entry, its realizable
        // value stays at (≤) its deposit — no free step-up, even as the pool burn price rises.
        assertLe(jitValueAfter, JIT_LP + 1, "JIT depositor captured the bracket release (vest cap failed)");
    }
}
