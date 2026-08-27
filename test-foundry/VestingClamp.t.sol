// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Test } from "forge-std/Test.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { PoolInternalsLib } from "../contracts/lib/PoolInternalsLib.sol";
import { VirtualShareLib } from "../contracts/lib/VirtualShareLib.sol";
import { Utils } from "../contracts/lib/Utils.sol";

/// @title VestingClampTest
/// @notice Solvency floor of the early-exit / liquidation vesting reserve (PoolInternalsLib._bookVesting).
///         The reserve holds a forced-settlement NAV jump OUT of NAV and drips it back; every
///         share-price / capacity read subtracts vestingOutstanding. The reserve is therefore clamped
///         to the physically-present, not-already-withheld collateral (free = totalCollateral − live):
///
///             booked = min(amount, free);   v.amount = live + booked  ≤  live + free = totalCollateral
///
///         so vestingOutstanding can never exceed totalCollateral. Removing that clamp would let the
///         reserve withhold value the pool does not hold — corrupting every NAV read that excludes it
///         (and underflowing any non-saturating consumer). This exercises the `amount > free` branch
///         the reviewer flagged as reasoned-but-untested; the invariant assertions FAIL if the clamp
///         is ever removed, locking the solvency floor against a silent refactor.
contract VestingClampTest is Test {
    Types.VestingReserve internal v;
    Types.Pool internal pool;

    uint256 internal constant TERM = 30 days;

    function _reset(uint256 totalCollateral, uint256 totalShares) internal {
        delete v;
        pool.totalShares = totalShares;
        pool.totalCollateral = totalCollateral;
        pool.lockedCollateral = 0;
    }

    /// The core case: a single jump larger than the whole free collateral (near-wiped pool). The
    /// clamp books only `free`; the un-booked remainder is recognized into current NAV, not withheld.
    function test_bookVesting_clampsAtFree_invariantHolds() public {
        _reset(1_000e6, 1_000e18); // live == 0 ⇒ free == totalCollateral == 1_000e6

        uint256 amount = 5_000e6; // 5× the entire free collateral
        uint256 booked = PoolInternalsLib._bookVesting(v, pool, amount, TERM);

        // clamp fired
        assertEq(booked, 1_000e6, "booked must clamp to free");
        assertLt(booked, amount, "clamp must book strictly less than the full jump");

        // THE INVARIANT — fails if the clamp is removed (v.amount would be 5_000e6 > totalCollateral)
        assertLe(v.amount, pool.totalCollateral, "v.amount must never exceed totalCollateral");
        assertEq(v.amount, pool.totalCollateral, "boundary: reserve saturates exactly at totalCollateral");

        // outstanding is maximal at dripStart (nothing dripped yet) — still within backing
        assertLe(
            PoolInternalsLib.vestingOutstanding(v), pool.totalCollateral, "outstanding <= totalCollateral"
        );

        // remainder is NOT withheld: all free is now reserved, so the (amount − booked) excess stayed
        // in totalCollateral as current NAV rather than being deferred
        uint256 liveNow = PoolInternalsLib.vestingOutstanding(v);
        assertEq(pool.totalCollateral - liveNow, 0, "all free reserved; remainder recognized into NAV");

        // downstream NAV read stays solvent under a maxed reserve (no revert; floored, not garbage)
        uint256 price = VirtualShareLib.deductVesting(1e18, v, pool.totalShares);
        assertGe(price, Utils.MIN_SHARE_PRICE, "share price read must stay solvent");
    }

    /// Boundary: amount exactly equals free — books fully, lands precisely on the invariant edge.
    function test_bookVesting_boundaryEqualsFree() public {
        _reset(1_000e6, 1_000e18);
        uint256 booked = PoolInternalsLib._bookVesting(v, pool, 1_000e6, TERM);
        assertEq(booked, 1_000e6, "amount == free books fully");
        assertEq(v.amount, pool.totalCollateral, "v.amount == totalCollateral at the edge");
        assertLe(PoolInternalsLib.vestingOutstanding(v), pool.totalCollateral, "invariant holds at the edge");
    }

    /// One atom over free must clamp (the strict `amount > free` branch).
    function test_bookVesting_oneOverFreeClamps() public {
        _reset(1_000e6, 1_000e18);
        uint256 booked = PoolInternalsLib._bookVesting(v, pool, 1_000e6 + 1, TERM);
        assertEq(booked, 1_000e6, "one atom over free still books only free");
        assertLe(v.amount, pool.totalCollateral, "invariant holds one atom over");
    }

    /// Blend: a second jump stacked on a live reserve still cannot push the combined reserve over
    /// totalCollateral — free is measured against the already-outstanding amount.
    function test_bookVesting_blendStillClamps() public {
        _reset(1_000e6, 1_000e18);
        PoolInternalsLib._bookVesting(v, pool, 600e6, TERM); // live -> 600e6
        uint256 booked2 = PoolInternalsLib._bookVesting(v, pool, 900e6, TERM); // free now 400e6
        assertEq(booked2, 400e6, "second book clamps to remaining free");
        assertLe(v.amount, pool.totalCollateral, "combined reserve never exceeds totalCollateral");
        assertEq(v.amount, pool.totalCollateral, "blend saturates exactly at totalCollateral");
        assertLe(PoolInternalsLib.vestingOutstanding(v), pool.totalCollateral, "outstanding within backing");
    }

    /// Fuzz the invariant across pool sizes, existing reserve, and jump magnitudes.
    /// forge-config: default.fuzz.runs = 5000
    function testFuzz_bookVesting_invariant(uint256 totalCol, uint256 shares, uint256 pre, uint256 amount)
        public
    {
        totalCol = bound(totalCol, 1, 1e30);
        shares = bound(shares, 1e6, 1e30);
        pre = bound(pre, 0, totalCol); // any already-live reserve, itself within backing
        amount = bound(amount, 0, 1e30);
        _reset(totalCol, shares);

        if (pre > 0) PoolInternalsLib._bookVesting(v, pool, pre, TERM);
        PoolInternalsLib._bookVesting(v, pool, amount, TERM);

        // the solvency floor holds for ANY sequence
        assertLe(v.amount, pool.totalCollateral, "v.amount <= totalCollateral for all inputs");
        assertLe(PoolInternalsLib.vestingOutstanding(v), pool.totalCollateral, "outstanding <= totalCollateral");
        // and the NAV read never reverts / never drops below the floor
        uint256 price = VirtualShareLib.deductVesting(1e18, v, pool.totalShares);
        assertGe(price, Utils.MIN_SHARE_PRICE, "NAV read stays solvent");
    }
}
