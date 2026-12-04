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
///
///         Also pins the drip-horizon cap: _bookVesting clamps the term it is handed to MAX_VEST_DRIP,
///         measured from the booking instant, and blending keeps the later of the live and new horizons.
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

    // ── Drip-horizon cap ──────────────────────────────────────────────────

    uint256 internal constant T0 = 1_700_000_000; // fixed anchor: block.timestamp reads inline across warps

    /// A canceled term longer than MAX_VEST_DRIP drips over MAX_VEST_DRIP, measured from the booking
    /// instant: the reserve is gone exactly at the cap, not at the term.
    function test_bookVesting_capsHorizonAtMaxVestDrip() public {
        _reset(1_000e6, 1_000e18);
        vm.warp(T0);
        uint256 term = 365 days;
        assertGt(term, PoolInternalsLib.MAX_VEST_DRIP, "positive control: the term must exceed the cap");

        uint256 booked = PoolInternalsLib._bookVesting(v, pool, 100e6, term);
        assertEq(booked, 100e6, "well within free: books in full");
        assertEq(uint256(v.dripStart), T0, "dripStart is the booking instant");
        assertEq(uint256(v.dripEnd), T0 + PoolInternalsLib.MAX_VEST_DRIP, "dripEnd clamped to MAX_VEST_DRIP");

        // Linear over the CAPPED horizon: half gone at the cap's midpoint, all gone at the cap.
        vm.warp(T0 + PoolInternalsLib.MAX_VEST_DRIP / 2);
        assertEq(PoolInternalsLib.vestingOutstanding(v), 50e6, "half dripped at the cap midpoint");
        vm.warp(T0 + PoolInternalsLib.MAX_VEST_DRIP);
        assertEq(PoolInternalsLib.vestingOutstanding(v), 0, "fully dripped at the cap");
    }

    /// A canceled term at or below the cap keeps its own horizon: the cap is a ceiling, never a floor.
    function test_bookVesting_shortHorizonUncapped() public {
        _reset(1_000e6, 1_000e18);
        vm.warp(T0);
        PoolInternalsLib._bookVesting(v, pool, 100e6, 10 days);
        assertEq(uint256(v.dripEnd), T0 + 10 days, "short term keeps its own horizon");

        _reset(1_000e6, 1_000e18);
        PoolInternalsLib._bookVesting(v, pool, 100e6, PoolInternalsLib.MAX_VEST_DRIP);
        assertEq(uint256(v.dripEnd), T0 + PoolInternalsLib.MAX_VEST_DRIP, "term equal to the cap is unchanged");
    }

    /// Blending under the cap: the combined reserve re-bases to now and keeps the LATER horizon. A
    /// short second booking never pulls a live horizon in; a long one extends it, but only to
    /// MAX_VEST_DRIP past ITS booking instant.
    function test_bookVesting_blendKeepsLaterHorizon() public {
        _reset(1_000e6, 1_000e18);
        vm.warp(T0);
        PoolInternalsLib._bookVesting(v, pool, 90e6, 365 days); // dripEnd T0 + cap

        // 10d in, a third has dripped. A 5-day booking would end at T0+15d — earlier than the live
        // horizon — so the horizon holds and the blended amount re-bases to now.
        vm.warp(T0 + 10 days);
        assertEq(PoolInternalsLib.vestingOutstanding(v), 60e6, "positive control: a third has dripped");
        PoolInternalsLib._bookVesting(v, pool, 50e6, 5 days);
        assertEq(uint256(v.dripStart), T0 + 10 days, "re-based to the second booking");
        assertEq(uint256(v.dripEnd), T0 + PoolInternalsLib.MAX_VEST_DRIP, "shorter booking never pulls the horizon in");
        assertEq(v.amount, 110e6, "live remainder + new booking");

        // A long booking 10d later extends the horizon — to now + cap, not now + term.
        vm.warp(T0 + 20 days);
        PoolInternalsLib._bookVesting(v, pool, 10e6, 365 days);
        assertEq(
            uint256(v.dripEnd),
            T0 + 20 days + PoolInternalsLib.MAX_VEST_DRIP,
            "extension is capped from its own booking instant"
        );
    }

    /// zz_POCs/AccruedMintProjectedExitGainPoC's attacker-profit bound is calibrated to this value (a
    /// shorter horizon drips faster). Changing the constant must re-base that PoC first.
    function test_maxVestDrip_calibrationPin() public pure {
        assertEq(PoolInternalsLib.MAX_VEST_DRIP, 30 days, "re-base AccruedMintProjectedExitGainPoC before changing MAX_VEST_DRIP");
    }
}
