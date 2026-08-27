// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

import "forge-std/Test.sol";
import { Utils } from "../contracts/lib/Utils.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { Errors } from "../contracts/lib/Errors.sol";

/// @dev External wrapper so vm.expectRevert observes a plain external call rather
///      than the public-library delegatecall.
contract ValidateHarness {
    function validate(Types.CreateMarketParams memory p) external pure {
        Utils.validateMarketParams(p);
    }
}

/**
 * @title ValidateMarketParamsTest
 * @notice Pins validateMarketParams' swapTerm range check (E715): zero and above-cap
 *         terms reject cleanly, the 10-year cap boundary is inclusive, and the
 *         uint32-overflow region of the E705 coverage sum (swapTerm + bucketInterval
 *         past 2^32, reachable only above the cap) reports E715 instead of panicking.
 */
contract ValidateMarketParamsTest is Test {
    uint256 constant MAX_SWAP_TERM = 10 * 365 days;

    ValidateHarness h;

    function setUp() public {
        h = new ValidateHarness();
    }

    function _validParams() internal pure returns (Types.CreateMarketParams memory p) {
        p.referenceRateOracle = address(0x1);
        p.baseSwapRateOracle = address(0x2);
        p.swapToken = address(0x3);
        p.leverageMultiplier = 1e18;
        p.swapTerm = 30 days;
        p.rateType = Types.RateType.BUY_FIXED;
        p.numBuckets = 31;
        p.bucketInterval = 5 days; // >= term/MAX_ACTIVE_WINDOWS (30d/6) — E729 DoS floor
        p.minCollateral = 1;
    }

    function test_accepts_valid_params() public view {
        h.validate(_validParams());
    }

    function test_rejects_zero_swapTerm() public {
        Types.CreateMarketParams memory p = _validParams();
        p.swapTerm = 0;
        vm.expectRevert(Errors.E715.selector);
        h.validate(p);
    }

    // The cap is inclusive: exactly 10 years validates, with buckets sized to satisfy
    // both the E705 coverage floor and the E729 fineness (DoS) floor at that term.
    function test_accepts_swapTerm_at_cap() public view {
        Types.CreateMarketParams memory p = _validParams();
        p.swapTerm = uint32(MAX_SWAP_TERM);
        p.bucketInterval = uint32((MAX_SWAP_TERM + Utils.MAX_ACTIVE_WINDOWS - 1) / Utils.MAX_ACTIVE_WINDOWS); // E729 boundary (ceil(term/MAX_ACTIVE_WINDOWS))
        p.numBuckets = 11; // >= ceil(term/interval) + 1 = 8 — E705
        h.validate(p);
    }

    // E729 DoS floor: an interval finer than term/MAX_ACTIVE_WINDOWS admits too many active
    // windows (occupied sub-buckets) and must reject.
    function test_rejects_bucketInterval_too_fine() public {
        Types.CreateMarketParams memory p = _validParams();
        p.swapTerm = 30 days;
        p.bucketInterval = uint32((uint256(30 days) + Utils.MAX_ACTIVE_WINDOWS - 1) / Utils.MAX_ACTIVE_WINDOWS) - 1; // just under ceil(term/MAX_ACTIVE_WINDOWS)
        p.numBuckets = 31;
        vm.expectRevert(Errors.E729.selector);
        h.validate(p);
    }

    function test_rejects_swapTerm_above_cap() public {
        Types.CreateMarketParams memory p = _validParams();
        p.swapTerm = uint32(MAX_SWAP_TERM + 1);
        p.bucketInterval = uint32(MAX_SWAP_TERM / 24);
        p.numBuckets = 25;
        vm.expectRevert(Errors.E715.selector);
        h.validate(p);
    }

    // Regression: these params pass every bucket check in widened arithmetic but drive
    // the E705 coverage sum past uint32, which used to surface as panic 0x11 mid-
    // validation. The term cap now rejects them first with a protocol error.
    function test_overflow_region_reverts_E715_not_panic() public {
        Types.CreateMarketParams memory p = _validParams();
        p.swapTerm = type(uint32).max;
        p.bucketInterval = 171798692;
        p.numBuckets = 26;
        vm.expectRevert(Errors.E715.selector);
        h.validate(p);
    }
}
