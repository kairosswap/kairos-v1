// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/ViewsParityBase.sol";

/// @title VestingClaimViewsTest
/// @notice Pins Views.lpVestingClaim — the per-LP pro-rata slice of the pool-level vesting
///         reserve — to the protocol's own accounting:
///           1. exact match with the VirtualShareLib._vestingClaim add-back formula
///              (floor the per-share deduction, then multiply by shares and floor again);
///           2. claims never over-distribute the outstanding reserve across LPs;
///           3. linear decay to zero exactly at the event-published dripEnd (the frontend's
///              route to the drip horizon — the VestingReserve struct has no getter);
///           4. blended re-based reserves (sequential exits) stay consistent;
///           5. zero for unknown markets and share-less LPs.
contract VestingClaimViewsTest is ViewsParityBase {
    /// @dev The forced-exit add-back rounding, byte-for-byte (VirtualShareLib._vestingClaim).
    function _adapterAddBack(bytes32 marketId, address lp) internal view returns (uint256) {
        uint256 shares = swapCore.getLpShares(marketId, lp);
        if (shares == 0) return 0;
        uint256 outstanding = swapCore.vestingOutstanding(marketId);
        if (outstanding == 0) return 0;
        (uint256 totalShares, , ) = swapCore.getPoolMetrics(marketId);
        if (totalShares == 0) return 0;
        return Math.mulDiv(shares, Math.mulDiv(outstanding, WAD, totalShares), WAD);
    }

    /// @notice Sole LP: claim equals the adapter formula and captures (up to two flooring steps)
    ///         the entire outstanding reserve.
    function test_claim_soleLp_matchesAdapterFormula() public {
        bytes32 s = _armForfeit();
        (uint256 booked, ) = _exitEarlyCapturingVest(s, buyer1);
        assertGt(booked, 0, "positive control: reserve must be booked");

        uint256 outstanding = swapCore.vestingOutstanding(mkt);
        assertGt(outstanding, 0, "positive control: outstanding must be nonzero");

        uint256 claim = views.lpVestingClaim(mkt, lp1);
        assertEq(claim, _adapterAddBack(mkt, lp1), "claim == adapter add-back");
        assertLe(claim, outstanding, "claim never exceeds the pool total");
        assertGe(claim + 2, outstanding, "sole LP owns the reserve up to two floors");
    }

    /// @notice Two LPs mid-drip: each claim matches the formula, both are nonzero, and the sum
    ///         never exceeds the outstanding reserve (rounding never over-distributes).
    function test_claim_twoLps_neverOverDistributes() public {
        bytes32 s = _armForfeit();
        _exitEarlyCapturingVest(s, buyer1);
        vm.roll(block.number + 1);
        _supplyCollateral(lp2, mkt, LP_AMT / 3); // mid-drip entrant

        uint256 outstanding = swapCore.vestingOutstanding(mkt);
        uint256 claim1 = views.lpVestingClaim(mkt, lp1);
        uint256 claim2 = views.lpVestingClaim(mkt, lp2);

        assertGt(outstanding, 0, "positive control: outstanding nonzero");
        assertGt(claim1, 0, "positive control: incumbent claim nonzero");
        assertGt(claim2, 0, "positive control: entrant claim nonzero");
        assertEq(claim1, _adapterAddBack(mkt, lp1), "lp1 claim == adapter add-back");
        assertEq(claim2, _adapterAddBack(mkt, lp2), "lp2 claim == adapter add-back");
        assertLe(claim1 + claim2, outstanding, "claims must not over-distribute the reserve");
    }

    /// @notice The claim decays with the reserve and reads exactly zero at the event's dripEnd.
    function test_claim_decaysToZeroAtEventDripEnd() public {
        bytes32 s = _armForfeit();
        (, uint64 dripEnd) = _exitEarlyCapturingVest(s, buyer1);
        assertGt(uint256(dripEnd), block.timestamp, "positive control: drip horizon is in the future");

        uint256 c0 = views.lpVestingClaim(mkt, lp1);
        assertGt(c0, 0, "claim nonzero at booking");

        _advanceTime(10 days);
        uint256 c1 = views.lpVestingClaim(mkt, lp1);
        assertLt(c1, c0, "claim decays with the drip");
        assertEq(c1, _adapterAddBack(mkt, lp1), "decayed claim still matches the formula");

        vm.warp(uint256(dripEnd) - 1);
        assertGt(views.lpVestingClaim(mkt, lp1), 0, "ceil keeps >= 1 atom claimable until dripEnd");

        vm.warp(dripEnd);
        assertEq(views.lpVestingClaim(mkt, lp1), 0, "claim reads zero at dripEnd");
        assertEq(swapCore.vestingOutstanding(mkt), 0, "outstanding reads zero at dripEnd");
    }

    /// @notice Sequential exits blend into one re-based reserve (later dripEnd wins); the claim
    ///         keeps matching the formula and zeroes only at the later horizon.
    function test_claim_blendedReservesStayConsistent() public {
        _supplyCollateral(lp1, mkt, LP_AMT);
        _seasonSeed();
        bytes32 s1 = _buySwap(buyer1, mkt, NOTIONAL / 2);
        _advanceTime(10 days);
        bytes32 s2 = _buySwap(buyer2, mkt, NOTIONAL / 2);
        _advanceTime(20 days);
        baseO.setValue(SPIKE_RATE);

        (uint256 booked1, uint64 dripEnd1) = _exitEarlyCapturingVest(s1, buyer1);
        assertGt(booked1, 0, "positive control: first exit books");

        _advanceTime(10 days); // first reserve partially drained
        (uint256 booked2, uint64 dripEnd2) = _exitEarlyCapturingVest(s2, buyer2);
        assertGt(booked2, 0, "positive control: second exit books");
        assertGe(dripEnd2, dripEnd1, "re-based horizon holds the later dripEnd");

        assertEq(views.lpVestingClaim(mkt, lp1), _adapterAddBack(mkt, lp1), "blended claim matches formula");

        vm.warp(uint256(dripEnd2) - 1);
        assertGt(views.lpVestingClaim(mkt, lp1), 0, "claim persists until the blended horizon");
        vm.warp(dripEnd2);
        assertEq(views.lpVestingClaim(mkt, lp1), 0, "claim zeroes at the blended horizon");
    }

    /// @notice Unknown markets and share-less LPs read zero instead of reverting.
    function test_claim_zeroCases() public {
        assertEq(views.lpVestingClaim(bytes32(uint256(0xdead)), lp1), 0, "unknown market reads 0");

        bytes32 s = _armForfeit();
        _exitEarlyCapturingVest(s, buyer1);
        assertGt(swapCore.vestingOutstanding(mkt), 0, "positive control: reserve booked");
        assertEq(views.lpVestingClaim(mkt, lp3), 0, "share-less LP reads 0");
    }
}
