// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../contracts/lib/RateIndexLib.sol";
import "../contracts/interfaces/Types.sol";
import "./mocks/MockOracle.sol";
import { RateIndexHarness } from "./RateIndexSnapshot.t.sol";

/// @title RateIndexFirstSnapshotEqualityTest
/// @notice I-12 behavior-equivalence regression: `getIndexAt(targetTime)` at exactly the
///         first snapshot's timestamp must return the first snapshot's value — identical
///         to the just-below case — regardless of whether the first-snapshot check
///         short-circuits on equality (`<=`) or falls through to the exact-match /
///         binary-search path (`<`). The I-12 fix is a pure gas short-circuit, so these
///         assertions pass both before and after it; they pin the equality semantics so
///         the short-circuit can never drift them.
contract RateIndexFirstSnapshotEqualityTest is Test {
    RateIndexHarness public harness;
    MockOracle public oracle;

    uint256 constant INITIAL_INDEX = 1e27;

    function setUp() public {
        harness = new RateIndexHarness();
        oracle = new MockOracle();
        oracle.setValue(0.05e18); // 5% rate

        vm.warp(1000);
        harness.initialize(address(oracle), Types.RateConvention.SpotRate);
        // First snapshot: (t=1000, INITIAL_INDEX)
    }

    // ── Single snapshot: equality hits the len==1 exact-match path pre-fix ──

    function test_singleSnapshot_atFirstTimestamp_returnsFirstValue() public view {
        assertEq(
            harness.getIndexAt(address(oracle), 1000),
            INITIAL_INDEX,
            "targetTime == snaps[0].timestamp must return snaps[0].indexValue"
        );
    }

    function test_singleSnapshot_justBelowAndAbove_bracketEquality() public view {
        // Just below: the before-first branch returns the first value.
        assertEq(harness.getIndexAt(address(oracle), 999), INITIAL_INDEX, "just below first snapshot");
        // Just above (single snapshot): zero-growth assumption returns the same value.
        assertEq(harness.getIndexAt(address(oracle), 1001), INITIAL_INDEX, "just above single snapshot");
        // Continuity: equality must agree with the just-below value.
        assertEq(
            harness.getIndexAt(address(oracle), 1000),
            harness.getIndexAt(address(oracle), 999),
            "equality must match the before-first return"
        );
    }

    // ── Multiple snapshots: equality hits the binary-search exact-match pre-fix ──

    function test_multiSnapshot_atFirstTimestamp_returnsFirstValue() public {
        // Grow real history: snapshots at t=1000, 1100, 1200.
        vm.warp(1100);
        harness.update(address(oracle));
        vm.warp(1200);
        harness.update(address(oracle));
        assertEq(harness.getSnapshotCount(address(oracle)), 3, "three snapshots expected");

        (uint48 ts0, uint208 val0) = harness.getSnapshot(address(oracle), 0);
        assertEq(ts0, 1000, "first snapshot timestamp");

        // Equality with the first snapshot: must be exactly its stored value.
        assertEq(
            harness.getIndexAt(address(oracle), 1000),
            uint256(val0),
            "targetTime == first snapshot ts must return the stored first value"
        );
        // And identical to the just-below (before-first branch) return.
        assertEq(
            harness.getIndexAt(address(oracle), 999),
            uint256(val0),
            "just-below must return the same first value"
        );
    }

    /// @notice Deterministic injected history — pins exact values on both sides of the
    ///         first-snapshot boundary so any behavioral drift in the equality branch
    ///         (wrong value, wrong bracket) fails loudly.
    function test_injectedSnapshots_boundaryValuesExact() public {
        address mkt = address(0xF00D);
        harness.pushSnapshot(mkt, 2000, 5e26);
        harness.pushSnapshot(mkt, 2100, 6e26);
        harness.pushSnapshot(mkt, 2200, 7e26);

        // Below first: conservative zero-growth returns first value.
        assertEq(harness.getIndexAt(mkt, 1999), 5e26, "below first snapshot");
        // Exactly at first: must equal the first stored value (I-12 equality case).
        assertEq(harness.getIndexAt(mkt, 2000), 5e26, "exactly at first snapshot");
        // Just above first: linear interpolation toward snap[1].
        // 5e26 + (6e26 - 5e26) * 1 / 100 = 5.01e26
        assertEq(harness.getIndexAt(mkt, 2001), 5.01e26, "one second above first snapshot");
        // Interior exact matches unaffected.
        assertEq(harness.getIndexAt(mkt, 2100), 6e26, "exact match on middle snapshot");
        assertEq(harness.getIndexAt(mkt, 2200), 7e26, "exact match on last snapshot");
    }
}
