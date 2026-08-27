// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../contracts/oracles/BaseTimelockedOracle.sol";

/// @dev Minimal storage child that exercises BaseTimelockedOracle's production
///      ownership + pause surface with no other moving parts (audit I-21).
contract RenounceOracleHarness is BaseTimelockedOracle {
    struct Observation {
        int256 rate;
        uint256 updatedAt;
    }

    mapping(uint256 => Observation) private observations;

    constructor(uint256[] memory buckets)
        BaseTimelockedOracle(
            "renounce-harness",
            1 days,
            1e18,
            1e18,
            -1e18,
            2e18,
            -2e18,
            1,
            buckets,
            _oneSigner(),
            1,
            true,
            "RenounceOracleHarness",
            "1"
        )
    {}

    function seed(int256[] calldata rates) external {
        require(rates.length == tenorBuckets.length, "length");
        for (uint256 i; i < rates.length; ++i) {
            observations[tenorBuckets[i]] = Observation(rates[i], block.timestamp);
        }
        lastPostTimestamp = block.timestamp;
        lastObservedAt = block.timestamp;
    }

    function _getStoredRate(uint256 tenorSeconds) internal view override returns (int256 rate, uint256 updatedAt) {
        Observation memory observation = observations[tenorSeconds];
        return (observation.rate, observation.updatedAt);
    }

    function _resetStoredRates() internal override {
        for (uint256 i; i < tenorBuckets.length; ++i) {
            delete observations[tenorBuckets[i]];
        }
    }

    function _oneSigner() private pure returns (address[] memory signers) {
        signers = new address[](1);
        signers[0] = address(1);
    }
}

/// @dev Audit I-21: an immediate `renounceOwnership()` on a paused oracle would set
///      `owner() == address(0)` while `isPaused` stays true, leaving every rate read
///      permanently `isValid = false` with no account able to call `unpause()`.
///      `renounceOwnership` is therefore disabled outright, mirroring
///      `BaseUpgradableOracleWrapper`; permanent removal of the emergency controls
///      goes through the timelocked `queueRevokePausability` →
///      `activateRevokePausability` flow, which clears `isPaused` on activation.
contract TimelockedOracleRenounceI21Test is Test {
    uint256 internal constant TENOR = 28_800;

    RenounceOracleHarness internal oracle;

    function setUp() public {
        uint256[] memory buckets = new uint256[](1);
        buckets[0] = TENOR;
        oracle = new RenounceOracleHarness(buckets);
        int256[] memory storedRates = new int256[](1);
        storedRates[0] = 5e16;
        oracle.seed(storedRates);
    }

    function test_renounceOwnershipDisabledWhilePaused() public {
        oracle.pause();

        vm.expectRevert(BaseTimelockedOracle.RenounceOwnershipDisabled.selector);
        oracle.renounceOwnership();

        // Owner is unchanged and can still recover the oracle.
        assertEq(oracle.owner(), address(this), "owner unchanged after blocked renounce");
        assertTrue(oracle.isPaused());

        oracle.unpause();
        assertFalse(oracle.isPaused());
        (int256 rate, bool valid) = oracle.getRateByTenor(TENOR);
        assertTrue(valid, "unpause restores valid reads");
        assertEq(rate, 5e16);
    }

    function test_renounceOwnershipDisabledForNonOwnerToo() public {
        // The disable is unconditional (pure), so it reverts with
        // RenounceOwnershipDisabled before any ownership check.
        vm.prank(address(0xBEEF));
        vm.expectRevert(BaseTimelockedOracle.RenounceOwnershipDisabled.selector);
        oracle.renounceOwnership();

        assertEq(oracle.owner(), address(this));
    }

    function test_timelockedRevokePausabilityRemainsTheSanctionedPath() public {
        oracle.pause();
        oracle.queueRevokePausability();
        vm.warp(block.timestamp + oracle.SIGNER_TIMELOCK());
        oracle.activateRevokePausability();

        // The sanctioned permanent-removal flow clears the pause on activation.
        assertFalse(oracle.isPaused(), "activation clears isPaused");
        assertFalse(oracle.isPausable());

        // Rates seeded at t0 went stale during the 3-day timelock (maxAgeSec = 1 day);
        // re-seed fresh ones to show reads are healthy once data is fresh again.
        int256[] memory freshRates = new int256[](1);
        freshRates[0] = 5e16;
        oracle.seed(freshRates);
        (, bool valid) = oracle.getRateByTenor(TENOR);
        assertTrue(valid, "reads are valid after pausability is revoked");
    }
}
