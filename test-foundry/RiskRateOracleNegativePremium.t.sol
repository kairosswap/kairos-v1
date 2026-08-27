// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { RiskRateOracle } from "../contracts/oracles/RiskRateOracle.sol";
import { BaseTimelockedOracle } from "../contracts/oracles/BaseTimelockedOracle.sol";

/// @notice L-19: RiskRateOracle.postRiskPremiums must reject negative premiums on either
///         side. The inherited rate bounds (minRateBoundWad) can be negative, but the
///         consumer Utils.getRiskPremiumOracleRate reverts (E612) on a negative rate, so a
///         negative premium would brick buySwap for every market using this oracle. The
///         producer enforces the non-negativity the consumer assumes.
///
///         Bounds are deliberately set with a NEGATIVE minRateBoundWad so a slightly-negative
///         rate clears the inherited bounds check and reaches the new sign guard (rather than
///         reverting earlier with RateExceedsBounds).
contract RiskRateOracleNegativePremiumTest is Test {
    RiskRateOracle oracle;

    uint256 constant SIGNER_PK = 0xA11CE;
    address signer;

    uint256 constant MAX_AGE = 1 days;
    uint256 constant MAX_RATE_CHANGE = 1e18;
    int256 constant MAX_BOUND = 0.5e18;
    int256 constant MIN_BOUND = -0.1e18; // negative floor: lets a small negative rate pass bounds
    int256 constant ABS_MAX = 2e18;
    int256 constant ABS_MIN = -1e18;
    uint256 constant MIN_INTERVAL = 1;
    uint256 constant TENOR = 30 days;

    function setUp() public {
        signer = vm.addr(SIGNER_PK);
        address[] memory signers = new address[](1);
        signers[0] = signer;
        uint256[] memory buckets = new uint256[](1);
        buckets[0] = TENOR;
        oracle = new RiskRateOracle(
            "risk", MAX_AGE, MAX_RATE_CHANGE, MAX_BOUND, MIN_BOUND, ABS_MAX, ABS_MIN,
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

    // ── Tests ──────────────────────────────────────────────────────────

    function test_postRiskPremiums_rejectsNegativeUpRate() public {
        uint256 obs = block.timestamp;
        uint256 deadline = block.timestamp + 1 hours;
        int256[] memory up = _one(-1); // negative but within [MIN_BOUND, MAX_BOUND]
        int256[] memory lo = _one(0.01e18);
        bytes[] memory sigs = _sign(up, lo, obs, deadline);

        vm.expectRevert(abi.encodeWithSelector(RiskRateOracle.NegativeRiskPremium.selector, TENOR, int256(-1)));
        oracle.postRiskPremiums(_tenors(), up, lo, obs, deadline, sigs);
    }

    function test_postRiskPremiums_rejectsNegativeLoRate() public {
        uint256 obs = block.timestamp;
        uint256 deadline = block.timestamp + 1 hours;
        int256[] memory up = _one(0.01e18);
        int256[] memory lo = _one(-0.05e18); // within bounds, but negative
        bytes[] memory sigs = _sign(up, lo, obs, deadline);

        vm.expectRevert(abi.encodeWithSelector(RiskRateOracle.NegativeRiskPremium.selector, TENOR, int256(-0.05e18)));
        oracle.postRiskPremiums(_tenors(), up, lo, obs, deadline, sigs);
    }

    function test_postRiskPremiums_acceptsNonNegative() public {
        uint256 obs = block.timestamp;
        uint256 deadline = block.timestamp + 1 hours;
        int256[] memory up = _one(0.02e18);
        int256[] memory lo = _one(0); // zero is allowed
        bytes[] memory sigs = _sign(up, lo, obs, deadline);

        oracle.postRiskPremiums(_tenors(), up, lo, obs, deadline, sigs);

        (int256 upR, bool upValid) = oracle.getUpRateByTenor(TENOR);
        assertTrue(upValid, "up rate valid");
        assertEq(upR, 0.02e18, "up rate stored");
        (int256 loR, bool loValid) = oracle.getLoRateByTenor(TENOR);
        assertTrue(loValid, "lo rate valid");
        assertEq(loR, 0, "zero lo premium allowed");
    }
}
