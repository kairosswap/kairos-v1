// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { RiskRateOracle } from "../contracts/oracles/RiskRateOracle.sol";
import { BaseTimelockedOracle } from "../contracts/oracles/BaseTimelockedOracle.sol";

/// @notice L-05: the posting cadence must be gated on OBSERVATION time, not relay
///         (`block.timestamp`) time. A valid-but-near-stale signed payload posted at the
///         cadence boundary previously reset `lastPostTimestamp = block.timestamp`, which
///         blocked a fresher corrective payload with `UpdateTooFrequent` while the stored
///         observation it carried expired almost immediately — opening a window where the
///         oracle read invalid yet fresh data was cadence-locked. The fix keys the cooldown
///         to `observedAt`, so a corrective post whose observation is >= minUpdateInterval
///         newer than the previous one always lands regardless of how recently the prior
///         payload was relayed.
///
///         maxAgeSec == minUpdateIntervalSec == 1 hour mirrors the audit PoC's parameters.
contract RiskRateOracleCadenceL05Test is Test {
    RiskRateOracle oracle;

    uint256 constant SIGNER_PK = 0xA11CE;
    address signer;

    uint256 constant MAX_AGE = 1 hours;
    uint256 constant MIN_INTERVAL = 1 hours;
    uint256 constant MAX_RATE_CHANGE = 1e18;
    int256 constant MAX_BOUND = 0.5e18;
    int256 constant MIN_BOUND = 0;
    int256 constant ABS_MAX = 2e18;
    int256 constant ABS_MIN = -1e18;
    uint256 constant TENOR = 30 days;
    uint256 constant SETUP_TIME = 1_700_000_000;

    int256 constant PREMIUM = 0.01e18;

    function setUp() public {
        vm.warp(SETUP_TIME);
        signer = vm.addr(SIGNER_PK);
        address[] memory signers = new address[](1);
        signers[0] = signer;
        uint256[] memory buckets = new uint256[](1);
        buckets[0] = TENOR;
        oracle = new RiskRateOracle(
            "risk-L05", MAX_AGE, MAX_RATE_CHANGE, MAX_BOUND, MIN_BOUND, ABS_MAX, ABS_MIN,
            MIN_INTERVAL, buckets, signers, 1, true
        );
    }

    // ── Helpers ────────────────────────────────────────────────────────

    function _tenors() internal pure returns (uint256[] memory t) {
        t = new uint256[](1);
        t[0] = TENOR;
    }

    function _one(int256 v) internal pure returns (int256[] memory a) {
        a = new int256[](1);
        a[0] = v;
    }

    function _sign(int256[] memory up, int256[] memory lo, uint256 observedAt, uint256 deadline)
        internal
        view
        returns (bytes[] memory sigs)
    {
        uint256[] memory tenors = _tenors();
        bytes32 structHash = keccak256(abi.encode(
            oracle.RISK_PREMIUM_UPDATE_TYPEHASH(),
            deadline,
            observedAt,
            keccak256(abi.encodePacked(tenors)),
            keccak256(abi.encodePacked(up)),
            keccak256(abi.encodePacked(lo))
        ));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", oracle.domainSeparator(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_PK, digest);
        sigs = new bytes[](1);
        sigs[0] = abi.encodePacked(r, s, v);
    }

    function _post(int256 up, int256 lo, uint256 observedAt, uint256 deadline) internal {
        bytes[] memory sigs = _sign(_one(up), _one(lo), observedAt, deadline);
        oracle.postRiskPremiums(_tenors(), _one(up), _one(lo), observedAt, deadline, sigs);
    }

    // ── Tests ──────────────────────────────────────────────────────────

    /// @notice The fix: a corrective post whose observation is >= minUpdateInterval newer than
    ///         the prior post lands even when relayed only moments after a near-stale payload.
    function test_correctivePostLandsWhenPriorWasNearStale() public {
        // P1 relayed now but observed 59 min ago (within the 60 min maxAge) — "near-stale".
        uint256 r1 = block.timestamp;
        uint256 obs1 = r1 - 59 minutes;
        _post(PREMIUM, PREMIUM, obs1, obs1 + 1 hours);
        assertEq(oracle.lastObservedAt(), obs1, "anchor set to P1 observation");

        // 2 minutes later in RELAY time, a corrective post observed *now* — 61 min newer than P1.
        // Relay gap (2 min) < minInterval (60 min): the old block.timestamp-based cadence
        // reverted UpdateTooFrequent here. Observation gap (61 min) >= minInterval, so the
        // observation-time cadence accepts it (audit L-05).
        vm.warp(r1 + 2 minutes);
        uint256 obs2 = block.timestamp;
        _post(PREMIUM, PREMIUM, obs2, obs2 + 1 hours);

        (int256 upR, bool upValid) = oracle.getUpRateByTenor(TENOR);
        assertTrue(upValid, "corrective post reads valid - no cadence-locked invalid window");
        assertEq(upR, PREMIUM, "corrective premium stored");
        assertEq(oracle.lastObservedAt(), obs2, "cadence anchor advanced to corrective observation");
        assertEq(oracle.lastPostTimestamp(), r1 + 2 minutes, "relay-time field still tracks block.timestamp");
    }

    /// @notice Control: the cadence still functions — two observations closer together than
    ///         minUpdateInterval are still rejected, just measured on observation time.
    function test_cadenceStillBlocksObservationsCloserThanInterval() public {
        uint256 obs1 = block.timestamp;
        _post(PREMIUM, PREMIUM, obs1, obs1 + 1 hours);

        // The contract reverts UpdateTooFrequent(lastObservedAt, minUpdateIntervalSec). Read both
        // values back from the oracle so the expected revert can't drift from what was stored
        // (and so the assertion is independent of the absolute timestamp base).
        uint256 anchor = oracle.lastObservedAt();
        uint256 interval = oracle.minUpdateIntervalSec();

        // A second post observed only 30 min after the first (< 60 min minInterval) must revert,
        // even though it is relayed 30 min later.
        vm.warp(block.timestamp + 30 minutes);
        uint256 obs2 = block.timestamp; // 30 min newer than obs1
        bytes[] memory sigs = _sign(_one(PREMIUM), _one(PREMIUM), obs2, obs2 + 1 hours);
        vm.expectRevert(
            abi.encodeWithSelector(BaseTimelockedOracle.UpdateTooFrequent.selector, anchor, interval)
        );
        oracle.postRiskPremiums(_tenors(), _one(PREMIUM), _one(PREMIUM), obs2, obs2 + 1 hours, sigs);
    }
}
