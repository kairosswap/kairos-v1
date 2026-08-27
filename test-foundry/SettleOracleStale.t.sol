// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";

/// @title SettleOracleStaleTest
/// @notice Regression coverage for the `_settleSwaps` self-external-call try/catch path
///         introduced to keep normal-expiry settlement working during a reference-oracle
///         outage. The core invariant: settle succeeds whenever a maturity-bracketing
///         snapshot is recoverable (either already present, or writable in this tx via a
///         healthy oracle), and reverts cleanly with E450 only when neither is possible —
///         for as long as the swap is within `admin.settlementGracePeriodSec()` of maturity.
///         Past that grace window, settlement falls back to the extrapolated last-known
///         index (H-2 fix, `Utils.resolveExpiryIndex`) and terminates the market for new
///         swaps; all E450 cases in this file settle within the grace window, so their
///         strict-mode behavior is unchanged. The fallback itself is covered by the
///         Hardhat suite `test/contract/ValueLeakReview.test.ts` ("H-2 remediation").
///
///         Finding #3 (audit coupling-fragility note): the no-post-maturity-snapshot happy
///         path relies on `updateMarketRateIndex` remaining `external` and non-`nonReentrant`.
///         `test_settle_oracleHealthy_noPostMaturitySnapshot_succeedsViaSelfCall` locks that
///         in — if anyone adds `nonReentrant` to `updateMarketRateIndex`, that test fails
///         immediately because the self-call from inside makePayment's nonReentrant scope
///         would be blocked. Keep it.
contract SettleOracleStaleTest is BaseTest {
    bytes32 internal swapId;
    uint256 internal entryTs;

    function setUp() public override {
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        swapId = _buySwap(buyer1, fixedMarketId, 100_000e6);
        (, , , , , , , , entryTs, , , , , ) = swapCore.swapPositions(swapId);
    }

    function _settle() internal {
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        swapCore.makePayment(ids);
    }

    function _isSettled() internal view returns (bool settled) {
        (, , settled, , , , , , , , , , , ) = swapCore.swapPositions(swapId);
    }

    function _lastUpdate() internal view returns (uint256 lastUpdate) {
        (, lastUpdate, , ) = swapCore.getOracleIndexData(address(referenceRateOracle));
    }

    /// @dev Regression test for audit Finding #3: when no post-maturity snapshot exists yet
    ///      but the oracle is healthy, settle must succeed in one tx by writing the snapshot
    ///      inline via the self-external-call to updateMarketRateIndex. Will fail if anyone
    ///      adds `nonReentrant` to updateMarketRateIndex (the self-call would be blocked by
    ///      the outer makePayment's guard).
    function test_settle_oracleHealthy_noPostMaturitySnapshot_succeedsViaSelfCall() public {
        // Advance past maturity WITHOUT writing any new snapshot. The latest snapshot is
        // the one written during _buySwap at entryTimestamp, which is pre-maturity.
        _advanceTime(DEFAULT_SWAP_TERM + 1);

        // Precondition: no post-maturity snapshot exists.
        uint256 actualExpiry = entryTs + DEFAULT_SWAP_TERM;
        assertLt(_lastUpdate(), actualExpiry, "setup: post-maturity snapshot should not yet exist");

        // Settle succeeds via the self-call writing a fresh post-maturity snapshot.
        _settle();
        assertTrue(_isSettled(), "settle should succeed via self-call snapshot write");

        // Post-condition: a post-maturity snapshot now exists.
        assertGe(_lastUpdate(), actualExpiry, "self-call should have written a post-maturity snapshot");
    }

    /// @notice The new liveness behavior: when the oracle is unavailable but a post-maturity
    ///         snapshot already exists, settlement proceeds using that snapshot for
    ///         interpolation. Pre-fix, this case reverted with E606.
    function test_settle_oracleReverts_postMaturitySnapshotExists_succeeds() public {
        _advanceTime(DEFAULT_SWAP_TERM + 1);

        // Land a post-maturity snapshot while the oracle is healthy.
        swapCore.updateMarketRateIndex(fixedMarketId);

        // Oracle now reverts.
        referenceRateOracle.setShouldRevert(true);

        // Settle still succeeds — the best-effort update is caught silently, and the
        // existing post-maturity snapshot satisfies the post-check.
        _settle();
        assertTrue(_isSettled(), "settle should succeed from existing snapshot when oracle is down");
    }

    /// @notice Strict-mode A1: oracle unavailable AND no post-maturity snapshot — settlement
    ///         refuses with E450 rather than extrapolating from stale pre-maturity data.
    ///         (Settling at maturity+1s is deep inside the settlement grace period, so the
    ///         H-2 extrapolation fallback is not yet available — strict mode still applies.)
    function test_settle_oracleReverts_noPostMaturitySnapshot_revertsE450() public {
        _advanceTime(DEFAULT_SWAP_TERM + 1);
        referenceRateOracle.setShouldRevert(true);

        vm.expectRevert(Errors.E450.selector);
        _settle();
    }

    /// @notice Recovery flow: after an E450 revert, fixing the oracle and calling
    ///         updateMarketRateIndex permits the next settle attempt to succeed. This is the
    ///         operational mitigation path described in the E450 error doc.
    function test_settle_afterE450_oracleRecovers_thenSettleSucceeds() public {
        _advanceTime(DEFAULT_SWAP_TERM + 1);

        // Oracle outage — settle reverts E450.
        referenceRateOracle.setShouldRevert(true);
        vm.expectRevert(Errors.E450.selector);
        _settle();
        assertFalse(_isSettled(), "swap should remain unsettled after E450 revert");

        // Oracle recovers, anyone calls updateMarketRateIndex to seed the snapshot.
        referenceRateOracle.setShouldRevert(false);
        swapCore.updateMarketRateIndex(fixedMarketId);

        // Retry succeeds.
        _settle();
        assertTrue(_isSettled(), "settle should succeed after oracle recovery + index update");
    }

    /// @notice Confirms the existing hard-fail-on-stale behavior for early exit is unchanged.
    ///         Early exit prices current state and must have a fresh oracle read.
    function test_earlyExit_oracleReverts_stillReverts() public {
        // Advance partway through the term — still active, eligible for early exit.
        _advanceTime(DEFAULT_SWAP_TERM / 2);
        referenceRateOracle.setShouldRevert(true);

        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({swapId: swapId, minExitAmount: 0});

        vm.prank(buyer1);
        // The MockOracle's revert string bubbles up through rateIndex.update — no catch on
        // the early-exit branch.
        vm.expectRevert("Oracle reverted");
        swapCore.exitSwapEarly(reqs, buyer1);
    }
}
