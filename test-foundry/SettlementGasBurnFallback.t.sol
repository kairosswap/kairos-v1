// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @notice Cumulative reference oracle that, once armed, consumes ALL gas forwarded to
///         its read instead of reverting promptly. Models a gas-burning reference
///         dependency (adapter or downstream protocol): the caller's try/catch survives
///         via EIP-150's 1/64 reserve, but with almost no gas left.
contract GasBurningRefOracle {
    uint256 private _index = 1e27; // INITIAL_INDEX (RAY)
    bool public burn;

    function setBurn(bool b) external {
        burn = b;
    }

    function getCumulativeIndex() external view returns (uint256, bool) {
        if (burn) {
            assembly {
                for {} 1 {} {
                    pop(keccak256(0, 32))
                }
            }
        }
        return (_index, true);
    }
}

/// @title SettlementGasBurnFallbackTest
/// @notice Regression coverage for the gas-starved dead-oracle fallback: the uncapped
///         best-effort `updateMarketRateIndex` self-call in `_settleSwaps` runs only
///         INSIDE the settlement grace window. Past the grace, a gas-burning reference
///         dependency would otherwise consume all but 1/64 of the transaction's gas
///         before `Utils.resolveExpiryIndex` checks its MIN_FALLBACK_ADJUDICATION_GAS
///         gate, reverting E451 at any transaction gas limit (Base's 16,777,216 cap
///         included) and making the H-2 fallback permanently unreachable — an expired
///         unsettled swap then holds the E415 LP supply/withdraw freeze open forever.
///         With the skip, the fixed-budget adjudication retry inside
///         `resolveExpiryIndex` is the first (gas-capped) oracle attempt past the
///         grace, so the fallback stays reachable at ordinary gas limits.
contract SettlementGasBurnFallbackTest is BaseTest {
    uint256 internal constant LP_AMOUNT = 1_000_000e6;
    uint256 internal constant NOTIONAL = 100_000e6;
    /// @dev Current Base transaction gas limit — the PoC's reference ceiling.
    uint256 internal constant BASE_TX_GAS_LIMIT = 16_777_216;
    /// @dev Mirrors Utils.MIN_FALLBACK_ADJUDICATION_GAS (2.5M * 64/63 + 500k).
    uint256 internal constant MIN_FALLBACK_ADJUDICATION_GAS = 3_039_682;

    GasBurningRefOracle internal burner;
    bytes32 internal burnFixedId;
    bytes32 internal burnFloatingId;
    bytes32 internal swapId;
    uint256 internal expiry;

    function setUp() public override {
        super.setUp();
        burner = new GasBurningRefOracle();
        (burnFixedId, burnFloatingId) = swapCore.createMarket(
            address(burner),
            address(baseSwapRateOracle),
            address(floatingBaseSwapRateOracle),
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
        _supplyCollateral(lp1, burnFixedId, LP_AMOUNT);
        swapId = _buySwap(buyer1, burnFixedId, NOTIONAL);
        uint256 entryTs;
        (, , , , , , , , entryTs, , , , , ) = swapCore.swapPositions(swapId);
        expiry = entryTs + DEFAULT_SWAP_TERM;
    }

    // ── Helpers ────────────────────────────────────────────────────────

    function _settleWithGas(uint256 gasLimit) internal {
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        swapCore.makePayment{ gas: gasLimit }(ids);
    }

    function _isSettled() internal view returns (bool settled) {
        (, , settled, , , , , , , , , , , ) = swapCore.swapPositions(swapId);
    }

    function _isTerminated(bytes32 marketId) internal view returns (bool terminated) {
        (, , , , , , , , , , , , , , , , terminated, , , , , ) = swapCore.markets(marketId);
    }

    function _extrapolatedEventCount() internal returns (uint256 count) {
        bytes32 sig = keccak256("ExpiryIndexExtrapolated(bytes32,address,uint256,uint256,uint256)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == sig) count++;
        }
    }

    // ── Tests ──────────────────────────────────────────────────────────

    /// @notice Core regression: past the grace period, a gas-burning reference oracle
    ///         must not keep the fallback unreachable. At Base's transaction gas limit
    ///         the uncapped best-effort update is skipped, the adjudication retry burns
    ///         only its fixed 2.5M budget, and the swap fallback-settles (pre-fix: E451
    ///         even at this limit, and at any limit below ~100M).
    function test_settle_gasBurningOracle_pastGrace_fallbackSettlesAtBaseGasLimit() public {
        burner.setBurn(true);
        vm.warp(expiry + admin.settlementGracePeriodSec() + 1);

        vm.recordLogs();
        _settleWithGas(BASE_TX_GAS_LIMIT);

        assertTrue(_isSettled(), "fallback settlement must succeed at Base's tx gas limit");
        assertEq(_extrapolatedEventCount(), 1, "fallback must emit ExpiryIndexExtrapolated");
        assertTrue(_isTerminated(burnFixedId), "settling half must terminate on fallback");
        assertTrue(_isTerminated(burnFloatingId), "twin must terminate on the shared-oracle verdict");
    }

    /// @notice The E451 caller-starvation gate must still hold: past the grace, a
    ///         transaction funded below MIN_FALLBACK_ADJUDICATION_GAS cannot skip the
    ///         protected retry and force extrapolation.
    function test_settle_gasBurningOracle_pastGrace_underfundedRevertsE451() public {
        burner.setBurn(true);
        vm.warp(expiry + admin.settlementGracePeriodSec() + 1);

        vm.expectRevert(Errors.E451.selector);
        _settleWithGas(MIN_FALLBACK_ADJUDICATION_GAS - 100_000);
        assertFalse(_isSettled(), "underfunded settlement must not settle");
    }

    /// @notice Inside the grace window strict mode is unchanged: the best-effort update
    ///         still runs (and gets burned), and settlement refuses with E450 rather
    ///         than extrapolating — the burn leaves the 1/64 reserve, which is enough
    ///         to reach the E450 check.
    function test_settle_gasBurningOracle_withinGrace_revertsE450() public {
        burner.setBurn(true);
        vm.warp(expiry + 1);

        vm.expectRevert(Errors.E450.selector);
        _settleWithGas(BASE_TX_GAS_LIMIT);
        assertFalse(_isSettled(), "within-grace settlement must stay strict");
    }

    /// @notice Past the grace with a HEALTHY oracle and no post-maturity snapshot, the
    ///         adjudication retry (now the first oracle attempt) must succeed within its
    ///         fixed budget and settle on real data — no extrapolation, no termination.
    function test_settle_healthyOracle_pastGrace_adjudicationResolvesOnRealData() public {
        vm.warp(expiry + admin.settlementGracePeriodSec() + 1);

        (, uint256 lastUpdateBefore, , ) = swapCore.getOracleIndexData(address(burner));
        assertLt(lastUpdateBefore, expiry, "setup: no post-maturity snapshot may exist");

        vm.recordLogs();
        _settleWithGas(BASE_TX_GAS_LIMIT);

        assertTrue(_isSettled(), "healthy-oracle settlement must succeed past the grace");
        assertEq(_extrapolatedEventCount(), 0, "real-data resolution must not extrapolate");
        assertFalse(_isTerminated(burnFixedId), "market must stay live on real-data resolution");
        assertFalse(_isTerminated(burnFloatingId), "twin must stay live on real-data resolution");

        (, uint256 lastUpdateAfter, , ) = swapCore.getOracleIndexData(address(burner));
        assertGe(lastUpdateAfter, expiry, "adjudication retry must have written a real post-maturity snapshot");
    }

    /// @notice Within the grace window with a healthy oracle, the best-effort self-call
    ///         still runs and settles in one transaction (the pre-fix happy path is
    ///         preserved by the grace-window gate).
    function test_settle_healthyOracle_withinGrace_selfCallStillSettles() public {
        vm.warp(expiry + 1);

        _settleWithGas(BASE_TX_GAS_LIMIT);

        assertTrue(_isSettled(), "within-grace healthy settlement must succeed via the self-call");
        assertFalse(_isTerminated(burnFixedId), "no termination on the healthy path");
    }

    /// @dev Past the grace, records the only post-maturity snapshot and steps inside its
    ///      dedup window, then turns the oracle into a gas burner.
    function _pastGraceDedupWindowSnapshotThenBurn() internal {
        vm.warp(expiry + admin.settlementGracePeriodSec() + 1);
        swapCore.updateMarketRateIndex(burnFixedId);
        vm.warp(block.timestamp + 5);
        burner.setBurn(true);
    }

    /// @notice Past the grace, a post-maturity snapshot still inside its dedup window gets the
    ///         same fixed-budget update. A gas-burning oracle exhausts only that budget, and the
    ///         swap settles on the stored snapshot — no extrapolation, no termination.
    function test_settle_gasBurningOracle_pastGrace_dedupWindowSnapshot_settlesOnStored() public {
        _pastGraceDedupWindowSnapshotThenBurn();

        vm.recordLogs();
        _settleWithGas(BASE_TX_GAS_LIMIT);

        assertTrue(_isSettled(), "must settle on the stored snapshot at Base's tx gas limit");
        assertEq(_extrapolatedEventCount(), 0, "stored-snapshot resolution must not extrapolate");
        assertFalse(_isTerminated(burnFixedId), "market must stay live");
        assertFalse(_isTerminated(burnFloatingId), "twin must stay live");
    }

    /// @notice A caller cannot starve that update to pick the stored snapshot over the one a
    ///         prior `updateMarketRateIndex` would have overwritten it with.
    function test_settle_pastGrace_dedupWindowSnapshot_underfundedRevertsE451() public {
        _pastGraceDedupWindowSnapshotThenBurn();

        vm.expectRevert(Errors.E451.selector);
        _settleWithGas(MIN_FALLBACK_ADJUDICATION_GAS - 100_000);
        assertFalse(_isSettled(), "underfunded settlement must not settle");
    }
}
