// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { RiskRateOracle } from "../contracts/oracles/RiskRateOracle.sol";
import { BaseTimelockedOracle } from "../contracts/oracles/BaseTimelockedOracle.sol";
import { IDualSidedPremiumOracle, IOracleMetadata, IPokeable, ITenorRateOracle } from "../contracts/interfaces/External.sol";

/// @notice Foundry port of the core RiskRateOracle scenarios from
///         test/contract/RiskRateOracle.test.ts: constructor config, dual-sided
///         posting/reading, tenor interpolation (linear between buckets, flat below the
///         shortest, fail-closed above the longest), staleness, circuit breakers
///         (bounds, per-side rate-change delta, cadence), EIP-712 signature checks
///         (deadline, authorization, nonce replay), and observedAt handling (audit L-11).
///
///         Deliberately NOT covered here:
///         - UpgradableSidedPremiumOracle wrapper describe — covered elsewhere.
///         - Negative-premium rejection — RiskRateOracleNegativePremium.t.sol.
///         - Observation-vs-relay cadence details (audit L-05) — RiskRateOracleCadenceL05.t.sol.
contract RiskRateOracleCoreTest is Test {
    RiskRateOracle oracle;

    uint256 constant SIGNER_PK = 0xA11CE;
    uint256 constant OTHER_PK = 0xB0B;
    address signer1;
    address other;

    // Mirrors the Hardhat suite's defaultConfig (4 tenor buckets so interpolation
    // between interior points is exercised).
    uint256 constant MAX_AGE = 24 hours;
    uint256 constant MAX_RATE_CHANGE = 0.02e18; // 2%
    int256 constant MAX_BOUND = 0.10e18; // 10%
    int256 constant MIN_BOUND = 0;
    int256 constant ABS_MAX = 0.20e18; // 20%
    int256 constant ABS_MIN = 0;
    uint256 constant MIN_INTERVAL = 1; // minimal for testing

    uint256 constant TENOR_7D = 7 days;
    uint256 constant TENOR_14D = 14 days;
    uint256 constant TENOR_30D = 30 days;
    uint256 constant TENOR_90D = 90 days;

    uint256 constant SETUP_TIME = 1_700_000_000;

    function setUp() public {
        vm.warp(SETUP_TIME);
        signer1 = vm.addr(SIGNER_PK);
        other = vm.addr(OTHER_PK);
        oracle = _deploy(MAX_AGE, MIN_INTERVAL, _tenors());
    }

    // ── Helpers ────────────────────────────────────────────────────────

    function _deploy(uint256 maxAge, uint256 minInterval, uint256[] memory buckets)
        internal
        returns (RiskRateOracle)
    {
        address[] memory signers = new address[](1);
        signers[0] = signer1;
        return new RiskRateOracle(
            "Test Risk Rate Oracle", maxAge, MAX_RATE_CHANGE, MAX_BOUND, MIN_BOUND,
            ABS_MAX, ABS_MIN, minInterval, buckets, signers, 1, true
        );
    }

    function _tenors() internal pure returns (uint256[] memory t) {
        t = new uint256[](4);
        t[0] = TENOR_7D;
        t[1] = TENOR_14D;
        t[2] = TENOR_30D;
        t[3] = TENOR_90D;
    }

    function _flat(int256 v) internal pure returns (int256[] memory a) {
        a = new int256[](4);
        for (uint256 i = 0; i < 4; i++) a[i] = v;
    }

    function _curve(int256 v0, int256 v1, int256 v2, int256 v3) internal pure returns (int256[] memory a) {
        a = new int256[](4);
        a[0] = v0;
        a[1] = v1;
        a[2] = v2;
        a[3] = v3;
    }

    function _signAs(
        RiskRateOracle target,
        uint256 pk,
        int256[] memory up,
        int256[] memory lo,
        uint256 observedAt,
        uint256 deadline
    ) internal view returns (bytes[] memory sigs) {
        uint256[] memory tenors = _tenors();
        bytes32 structHash = keccak256(abi.encode(
            target.RISK_PREMIUM_UPDATE_TYPEHASH(),
            deadline,
            observedAt,
            keccak256(abi.encodePacked(tenors)),
            keccak256(abi.encodePacked(up)),
            keccak256(abi.encodePacked(lo))
        ));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", target.domainSeparator(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        sigs = new bytes[](1);
        sigs[0] = abi.encodePacked(r, s, v);
    }

    function _sign(int256[] memory up, int256[] memory lo, uint256 observedAt, uint256 deadline)
        internal
        view
        returns (bytes[] memory sigs)
    {
        return _signAs(oracle, SIGNER_PK, up, lo, observedAt, deadline);
    }

    /// @dev Posts with observedAt = now and a 1h deadline (mirrors the Hardhat postPremiums helper).
    ///      NOTE: tests that vm.warp use `_postAt` with ABSOLUTE timestamps instead — under
    ///      via-IR the optimizer treats TIMESTAMP as constant within a call frame, so
    ///      `block.timestamp` reads can be CSE'd/rematerialized across `vm.warp`.
    function _postNow(int256[] memory up, int256[] memory lo) internal {
        _postAt(up, lo, block.timestamp, block.timestamp + 1 hours);
    }

    function _postAt(int256[] memory up, int256[] memory lo, uint256 observedAt, uint256 deadline) internal {
        bytes[] memory sigs = _sign(up, lo, observedAt, deadline);
        oracle.postRiskPremiums(_tenors(), up, lo, observedAt, deadline, sigs);
    }

    // ── Constructor ────────────────────────────────────────────────────

    function test_constructor_storesDescriptionAndConfig() public view {
        assertEq(oracle.description(), "Test Risk Rate Oracle", "description");
        assertEq(oracle.maxAgeSec(), MAX_AGE, "maxAgeSec");
        assertEq(oracle.tenorBucketCount(), 4, "tenorBucketCount");
    }

    function test_constructor_registersInitialSigner() public view {
        assertTrue(oracle.isSigner(signer1), "initial signer registered");
        assertEq(oracle.signerCount(), 1, "signerCount");
        assertEq(oracle.requiredSignatures(), 1, "requiredSignatures");
    }

    function test_constructor_supportsExpectedInterfaces() public view {
        assertTrue(oracle.supportsInterface(type(IDualSidedPremiumOracle).interfaceId), "IDualSidedPremiumOracle");
        assertTrue(oracle.supportsInterface(type(IOracleMetadata).interfaceId), "IOracleMetadata");
        assertTrue(oracle.supportsInterface(type(ITenorRateOracle).interfaceId), "ITenorRateOracle");
        assertTrue(oracle.supportsInterface(0x01ffc9a7), "ERC-165 itself");
        assertFalse(oracle.supportsInterface(0xffffffff), "0xffffffff must be false");
        assertFalse(oracle.supportsInterface(type(IPokeable).interfaceId), "posted premium: nothing to poke");
    }

    function test_constructor_revertsOnZeroMaxAge() public {
        vm.expectRevert(BaseTimelockedOracle.InvalidMaxAge.selector);
        _deploy(0, MIN_INTERVAL, _tenors());
    }

    function test_constructor_revertsOnUnsortedTenorBuckets() public {
        uint256[] memory unsorted = new uint256[](2);
        unsorted[0] = TENOR_30D;
        unsorted[1] = TENOR_7D;
        vm.expectRevert(BaseTimelockedOracle.TenorBucketsNotSorted.selector);
        _deploy(MAX_AGE, MIN_INTERVAL, unsorted);
    }

    // ── Posting & reading ──────────────────────────────────────────────

    function test_post_storesUpAndLoIndependentlyPerTenor() public {
        int256[] memory up = _curve(0.02e18, 0.025e18, 0.03e18, 0.035e18);
        int256[] memory lo = _curve(0.01e18, 0.015e18, 0.02e18, 0.025e18);
        _postNow(up, lo);

        uint256[] memory tenors = _tenors();
        for (uint256 i = 0; i < tenors.length; i++) {
            (int256 upR, bool upValid) = oracle.getUpRateByTenor(tenors[i]);
            assertEq(upR, up[i], "up rate");
            assertTrue(upValid, "up valid");

            (int256 loR, bool loValid) = oracle.getLoRateByTenor(tenors[i]);
            assertEq(loR, lo[i], "lo rate");
            assertTrue(loValid, "lo valid");
        }
    }

    function test_getRateByTenor_returnsUpSide() public {
        _postNow(_flat(0.03e18), _flat(0.01e18));
        (int256 rate, bool isValid) = oracle.getRateByTenor(TENOR_30D);
        assertTrue(isValid, "valid");
        assertEq(rate, 0.03e18, "inherited surface returns the up (BUY_FIXED) rate");
    }

    function test_post_incrementsNonce() public {
        uint256 nonceBefore = oracle.forecastNonce();
        _postNow(_flat(0.01e18), _flat(0.01e18));
        assertEq(oracle.forecastNonce(), nonceBefore + 1, "nonce incremented once per post");
    }

    function test_post_emitsRiskPremiumPostedPerTenor() public {
        int256[] memory up = _flat(0.03e18);
        int256[] memory lo = _flat(0.02e18);
        uint256[] memory tenors = _tenors();
        for (uint256 i = 0; i < tenors.length; i++) {
            vm.expectEmit(true, false, false, true, address(oracle));
            emit RiskRateOracle.RiskPremiumPosted(tenors[i], up[i], lo[i]);
        }
        _postNow(up, lo);
    }

    function test_post_revertsOnMismatchedUpArrayLength() public {
        int256[] memory upShort = new int256[](3);
        for (uint256 i = 0; i < 3; i++) upShort[i] = 0.01e18;
        int256[] memory lo = _flat(0.01e18);
        uint256 observedAt = block.timestamp;
        uint256 deadline = block.timestamp + 1 hours;
        bytes[] memory sigs = _sign(upShort, lo, observedAt, deadline);

        vm.expectRevert(BaseTimelockedOracle.ArrayLengthMismatch.selector);
        oracle.postRiskPremiums(_tenors(), upShort, lo, observedAt, deadline, sigs);
    }

    // ── Tenor interpolation ────────────────────────────────────────────

    function test_interpolation_linearBetweenBucketsOnBothSides() public {
        int256[] memory up = _curve(0.02e18, 0.03e18, 0.04e18, 0.05e18);
        int256[] memory lo = _curve(0.01e18, 0.015e18, 0.02e18, 0.025e18);
        _postNow(up, lo);

        // 14d is an exact bucket — returned verbatim.
        (int256 up14d,) = oracle.getUpRateByTenor(TENOR_14D);
        assertEq(up14d, up[1], "exact bucket returns stored value");

        // 21d sits 7/16 of the way from 14d to 30d — exact linear interpolation.
        uint256 tenor21d = 21 days;
        (int256 up21d, bool upValid) = oracle.getUpRateByTenor(tenor21d);
        assertTrue(upValid, "up 21d valid");
        assertEq(up21d, 0.034375e18, "up: 0.03 + 0.01 * 7/16");

        (int256 lo21d, bool loValid) = oracle.getLoRateByTenor(tenor21d);
        assertTrue(loValid, "lo 21d valid");
        assertEq(lo21d, 0.0171875e18, "lo: 0.015 + 0.005 * 7/16");
    }

    function test_interpolation_flatExtrapolatesBelowShortestTenor() public {
        int256[] memory up = _curve(0.025e18, 0.04e18, 0.04e18, 0.04e18);
        int256[] memory lo = _curve(0.015e18, 0.02e18, 0.02e18, 0.02e18);
        _postNow(up, lo);

        (int256 up3d, bool upValid) = oracle.getUpRateByTenor(3 days);
        assertTrue(upValid, "up 3d valid");
        assertEq(up3d, up[0], "flat extrapolation below shortest bucket (up)");

        (int256 lo3d, bool loValid) = oracle.getLoRateByTenor(3 days);
        assertTrue(loValid, "lo 3d valid");
        assertEq(lo3d, lo[0], "flat extrapolation below shortest bucket (lo)");
    }

    function test_interpolation_failsClosedAboveLongestTenor() public {
        int256[] memory up = _flat(0.04e18);
        int256[] memory lo = _flat(0.02e18);
        _postNow(up, lo);

        // The exact longest bucket is a real data point — still valid.
        (int256 upMax, bool upMaxValid) = oracle.getUpRateByTenor(TENOR_90D);
        assertTrue(upMaxValid, "longest bucket valid");
        assertEq(upMax, up[3], "longest bucket returns stored value");

        // One second past the longest bucket: no posted data, so no quote.
        (int256 upOver, bool upOverValid) = oracle.getUpRateByTenor(TENOR_90D + 1);
        assertFalse(upOverValid, "up past longest invalid");
        assertEq(upOver, 0, "up past longest zero");

        (int256 loOver, bool loOverValid) = oracle.getLoRateByTenor(TENOR_90D + 1);
        assertFalse(loOverValid, "lo past longest invalid");
        assertEq(loOver, 0, "lo past longest zero");

        // The inherited ITenorRateOracle surface fails closed too.
        (, bool rateValid) = oracle.getRateByTenor(TENOR_90D + 1);
        assertFalse(rateValid, "getRateByTenor past longest invalid");
    }

    function test_batchRead_invalidatesWholeBatchWhenAnyTenorExceedsLongest() public {
        _postNow(_flat(0.04e18), _flat(0.02e18));

        // All requested tenors within range → valid batch.
        (, bool validAll) = oracle.getUpRates(_tenors());
        assertTrue(validAll, "in-range batch valid");

        // A single over-long tenor poisons the entire batch.
        uint256[] memory mixed = new uint256[](2);
        mixed[0] = TENOR_7D;
        mixed[1] = TENOR_90D + 1;
        (, bool validMixed) = oracle.getUpRates(mixed);
        assertFalse(validMixed, "one over-long tenor invalidates the batch");
    }

    function test_batchRead_returnsBothSides() public {
        int256[] memory up = _curve(0.02e18, 0.025e18, 0.03e18, 0.035e18);
        int256[] memory lo = _curve(0.01e18, 0.015e18, 0.02e18, 0.025e18);
        _postNow(up, lo);

        (int256[] memory upBatch, bool upValid) = oracle.getUpRates(_tenors());
        assertTrue(upValid, "up batch valid");
        (int256[] memory loBatch, bool loValid) = oracle.getLoRates(_tenors());
        assertTrue(loValid, "lo batch valid");
        for (uint256 i = 0; i < 4; i++) {
            assertEq(upBatch[i], up[i], "up batch element");
            assertEq(loBatch[i], lo[i], "lo batch element");
        }
    }

    // ── Staleness ──────────────────────────────────────────────────────

    function test_read_invalidWhenDataStale() public {
        _postNow(_flat(0.02e18), _flat(0.02e18));

        vm.warp(SETUP_TIME + 25 hours); // maxAge is 24h

        (, bool upValid) = oracle.getUpRateByTenor(TENOR_7D);
        assertFalse(upValid, "up stale after maxAge");
        (, bool loValid) = oracle.getLoRateByTenor(TENOR_7D);
        assertFalse(loValid, "lo stale after maxAge");
    }

    function test_read_invalidWhenNeverPosted() public view {
        (int256 up, bool upValid) = oracle.getUpRateByTenor(TENOR_7D);
        assertEq(up, 0, "up zero when never posted");
        assertFalse(upValid, "up invalid when never posted");
        (int256 lo, bool loValid) = oracle.getLoRateByTenor(TENOR_7D);
        assertEq(lo, 0, "lo zero when never posted");
        assertFalse(loValid, "lo invalid when never posted");
    }

    // ── Circuit breakers ───────────────────────────────────────────────

    function test_post_revertsWhenUpRateExceedsMaxBound() public {
        int256[] memory up = _flat(0.15e18); // 15% > 10% max bound
        int256[] memory lo = _flat(0.01e18);
        uint256 observedAt = block.timestamp;
        uint256 deadline = block.timestamp + 1 hours;
        bytes[] memory sigs = _sign(up, lo, observedAt, deadline);

        vm.expectRevert(
            abi.encodeWithSelector(BaseTimelockedOracle.RateExceedsBounds.selector, TENOR_7D, int256(0.15e18))
        );
        oracle.postRiskPremiums(_tenors(), up, lo, observedAt, deadline, sigs);
    }

    function test_post_revertsWhenLoRateExceedsMaxBound() public {
        int256[] memory up = _flat(0.02e18);
        int256[] memory lo = _flat(0.15e18);
        uint256 observedAt = block.timestamp;
        uint256 deadline = block.timestamp + 1 hours;
        bytes[] memory sigs = _sign(up, lo, observedAt, deadline);

        vm.expectRevert(
            abi.encodeWithSelector(BaseTimelockedOracle.RateExceedsBounds.selector, TENOR_7D, int256(0.15e18))
        );
        oracle.postRiskPremiums(_tenors(), up, lo, observedAt, deadline, sigs);
    }

    function test_rateChangeDelta_enforcedPerSideIndependently() public {
        int256[] memory small = _flat(0.01e18);
        _postAt(small, small, SETUP_TIME, SETUP_TIME + 1 hours);

        vm.warp(SETUP_TIME + 1 hours); // satisfy cadence + ObservationNotNewer
        uint256 observedAt = SETUP_TIME + 1 hours;
        uint256 deadline = SETUP_TIME + 2 hours;
        int256[] memory jump = _flat(0.05e18); // +4% delta > 2% maxRateChange

        // Up jumps, lo unchanged — must still revert.
        bytes[] memory sigsUpJump = _sign(jump, small, observedAt, deadline);
        vm.expectRevert(abi.encodeWithSelector(
            BaseTimelockedOracle.RateChangeTooLarge.selector, TENOR_7D, int256(0.01e18), int256(0.05e18), uint256(0.04e18)
        ));
        oracle.postRiskPremiums(_tenors(), jump, small, observedAt, deadline, sigsUpJump);

        // Symmetric: lo jumps, up unchanged.
        bytes[] memory sigsLoJump = _sign(small, jump, observedAt, deadline);
        vm.expectRevert(abi.encodeWithSelector(
            BaseTimelockedOracle.RateChangeTooLarge.selector, TENOR_7D, int256(0.01e18), int256(0.05e18), uint256(0.04e18)
        ));
        oracle.postRiskPremiums(_tenors(), small, jump, observedAt, deadline, sigsLoJump);
    }

    /// @dev Mirrors the Hardhat "cadence is enforced once per post" test: a dual-sided post
    ///      succeeds (the cadence helper runs once, not once per rate vector — a per-vector
    ///      check would trip itself on the second side), and a second post inside the
    ///      interval reverts UpdateTooFrequent. Observation-vs-relay cadence nuance (L-05)
    ///      is covered in RiskRateOracleCadenceL05.t.sol, not here.
    function test_cadence_singlePostValidatesBothSidesThenBlocksSecondPost() public {
        RiskRateOracle tight = _deploy(MAX_AGE, 1 hours, _tenors());

        int256[] memory rates = _flat(0.01e18);
        uint256 obs1 = SETUP_TIME;
        bytes[] memory sigs1 = _signAs(tight, SIGNER_PK, rates, rates, obs1, obs1 + 1 hours);
        tight.postRiskPremiums(_tenors(), rates, rates, obs1, obs1 + 1 hours, sigs1); // both sides in one post: no double-trip

        // Read the anchor/interval back from the oracle so the expected revert can't
        // drift from what was actually stored (matches the L05 suite's approach).
        uint256 anchor = tight.lastObservedAt();
        uint256 interval = tight.minUpdateIntervalSec();
        assertEq(anchor, obs1, "cadence anchor is the first observation");

        // Second post observed only 30 min later (< 1h interval) must revert.
        vm.warp(SETUP_TIME + 30 minutes);
        uint256 obs2 = SETUP_TIME + 30 minutes;
        bytes[] memory sigs2 = _signAs(tight, SIGNER_PK, rates, rates, obs2, obs2 + 1 hours);
        vm.expectRevert(
            abi.encodeWithSelector(BaseTimelockedOracle.UpdateTooFrequent.selector, anchor, interval)
        );
        tight.postRiskPremiums(_tenors(), rates, rates, obs2, obs2 + 1 hours, sigs2);
    }

    function test_rateChangeDelta_bypassedWhenPreviousDataStale() public {
        _postAt(_flat(0.01e18), _flat(0.01e18), SETUP_TIME, SETUP_TIME + 1 hours);

        // 25h later the previous observation is past maxAge (24h): the delta breaker
        // relaxes and a +4% move lands.
        vm.warp(SETUP_TIME + 25 hours);
        _postAt(_flat(0.05e18), _flat(0.05e18), SETUP_TIME + 25 hours, SETUP_TIME + 26 hours);

        (int256 up, bool upValid) = oracle.getUpRateByTenor(TENOR_7D);
        assertTrue(upValid, "post-stale jump valid");
        assertEq(up, 0.05e18, "post-stale jump stored");
    }

    // ── EIP-712 signatures ─────────────────────────────────────────────

    function test_post_revertsOnExpiredDeadline() public {
        int256[] memory rates = _flat(0.01e18);
        uint256 observedAt = block.timestamp;
        uint256 deadline = block.timestamp - 1;
        bytes[] memory sigs = _sign(rates, rates, observedAt, deadline);

        vm.expectRevert(BaseTimelockedOracle.DeadlineExpired.selector);
        oracle.postRiskPremiums(_tenors(), rates, rates, observedAt, deadline, sigs);
    }

    function test_post_revertsOnDeadlineTooFar() public {
        int256[] memory rates = _flat(0.01e18);
        uint256 observedAt = block.timestamp;
        uint256 deadline = block.timestamp + oracle.MAX_DEADLINE_WINDOW_SEC() + 1;
        bytes[] memory sigs = _sign(rates, rates, observedAt, deadline);

        vm.expectRevert(abi.encodeWithSelector(
            BaseTimelockedOracle.DeadlineTooFar.selector,
            deadline,
            block.timestamp + oracle.MAX_DEADLINE_WINDOW_SEC()
        ));
        oracle.postRiskPremiums(_tenors(), rates, rates, observedAt, deadline, sigs);
    }

    function test_post_deadlineWindowBoundsPayloadShelfLife() public {
        // A payload stamped with the maximum permitted deadline is postable for exactly
        // MAX_DEADLINE_WINDOW_SEC after signing. The guard makes the signer's short-deadline
        // policy a contract invariant: no signed curve can outlive the window and be relayed
        // later (stalled tx, captured mempool payload) against a reference state the signers
        // never priced.
        // Absolute timestamps (not block.timestamp arithmetic) — this test warps; see _postNow note.
        assertEq(oracle.MAX_DEADLINE_WINDOW_SEC(), 1 hours, "window constant changed - update this test");
        int256[] memory rates = _flat(0.01e18);
        uint256 observedAt = SETUP_TIME;
        uint256 deadline = SETUP_TIME + 1 hours; // boundary: == observedAt + MAX_DEADLINE_WINDOW_SEC
        bytes[] memory sigs = _sign(rates, rates, observedAt, deadline);

        vm.warp(SETUP_TIME + 1 hours); // full shelf life elapsed — still postable exactly at the boundary
        oracle.postRiskPremiums(_tenors(), rates, rates, observedAt, deadline, sigs);
        (int256 up,,) = oracle.riskPremiums(TENOR_7D);
        assertEq(up, 0.01e18, "boundary-deadline payload landed");
    }

    function test_post_revertsOnUnauthorizedSigner() public {
        int256[] memory rates = _flat(0.01e18);
        uint256 observedAt = block.timestamp;
        uint256 deadline = block.timestamp + 1 hours;
        bytes[] memory sigs = _signAs(oracle, OTHER_PK, rates, rates, observedAt, deadline);

        vm.expectRevert(abi.encodeWithSelector(BaseTimelockedOracle.UnauthorizedSigner.selector, other));
        oracle.postRiskPremiums(_tenors(), rates, rates, observedAt, deadline, sigs);
    }

    function test_post_revertsOnReplaySameObservedAt() public {
        int256[] memory rates = _flat(0.01e18);
        uint256 observedAt = block.timestamp;
        uint256 deadline = block.timestamp + 1 hours;
        bytes[] memory sigs = _sign(rates, rates, observedAt, deadline);

        oracle.postRiskPremiums(_tenors(), rates, rates, observedAt, deadline, sigs);

        // H-02: replay protection is now strictly-increasing `observedAt`, not a nonce.
        // The digest no longer binds the nonce, so an identical replay produces the SAME
        // (still-valid) signature — it is rejected by the observation-cadence gate, not by
        // signature recovery. `lastObservedAt` was set to `observedAt` by the first post,
        // so `observedAt < lastObservedAt + minUpdateIntervalSec` holds and reverts.
        vm.expectRevert(abi.encodeWithSelector(
            BaseTimelockedOracle.UpdateTooFrequent.selector,
            observedAt,
            oracle.minUpdateIntervalSec()
        ));
        oracle.postRiskPremiums(_tenors(), rates, rates, observedAt, deadline, sigs);
    }

    // ── H-02: confirmation-independent ordering (nonce removed from digest) ──
    //
    // Pre-fix, the digest bound the on-chain `forecastNonce`, which advances only
    // when some permissionless relayer confirms a packet. Two independently signed,
    // quorum-valid, breaker-compliant observations therefore shared one nonce until
    // one landed; a relayer holding both could land the STALE one, advancing the
    // nonce and making the fresher (already-signed) correction unrecoverable
    // (`UnauthorizedSigner`). With the nonce out of the digest, each packet stands
    // on its own and ordering is decided solely by strictly-increasing `observedAt`.

    function test_h02_stalePacketDoesNotBurnFresherCorrection() public {
        uint256 tStale = SETUP_TIME;             // older observation
        uint256 tFresh = SETUP_TIME + 1 hours;   // strictly-later observation
        uint256 deadline = SETUP_TIME + 1 hours; // shared; within MAX_DEADLINE_WINDOW_SEC at both relays

        int256[] memory stale = _flat(0.01e18);  // 1%
        int256[] memory fresh = _flat(0.025e18); // 2.5% (delta 1.5% < 2% breaker cap)

        // Both signed up-front against the same on-chain state (one shared nonce pre-fix).
        bytes[] memory sigStale = _sign(stale, stale, tStale, deadline);
        bytes[] memory sigFresh = _sign(fresh, fresh, tFresh, deadline);

        // Relayer lands the STALE packet first.
        vm.warp(tStale);
        oracle.postRiskPremiums(_tenors(), stale, stale, tStale, deadline, sigStale);
        (int256 upAfterStale,,) = oracle.riskPremiums(TENOR_7D);
        assertEq(upAfterStale, 0.01e18, "stale packet landed");

        // The fresher correction must STILL land — landing the stale one did not
        // invalidate its signature (pre-fix this reverted UnauthorizedSigner).
        vm.warp(tFresh);
        oracle.postRiskPremiums(_tenors(), fresh, fresh, tFresh, deadline, sigFresh);
        (int256 upAfterFresh,,) = oracle.riskPremiums(TENOR_7D);
        assertEq(upAfterFresh, 0.025e18, "fresher correction landed on top of the stale post");
    }

    function test_h02_reverseOrder_staleCannotOverwriteFresh() public {
        // Same two packets, opposite submission order from the same snapshot: the
        // fresher one lands first, then the stale one (older observedAt) is rejected —
        // a relayer cannot roll the curve back to the stale favorable value.
        uint256 tStale = SETUP_TIME;
        uint256 tFresh = SETUP_TIME + 1 hours;
        uint256 deadline = SETUP_TIME + 1 hours;
        int256[] memory stale = _flat(0.01e18);
        int256[] memory fresh = _flat(0.025e18);
        bytes[] memory sigStale = _sign(stale, stale, tStale, deadline);
        bytes[] memory sigFresh = _sign(fresh, fresh, tFresh, deadline);

        vm.warp(tFresh);
        oracle.postRiskPremiums(_tenors(), fresh, fresh, tFresh, deadline, sigFresh);

        // Stale packet rejected: its observedAt is not newer than the stored one.
        // The cadence gate fires first (observedAt < lastObservedAt + minInterval).
        vm.expectRevert(abi.encodeWithSelector(
            BaseTimelockedOracle.UpdateTooFrequent.selector, tFresh, oracle.minUpdateIntervalSec()
        ));
        oracle.postRiskPremiums(_tenors(), stale, stale, tStale, deadline, sigStale);
    }

    function test_h02_equalObservedAt_secondCurveRejected() public {
        // Boundary control: two DIFFERENT curves signed with the SAME observedAt. The
        // first to land wins; the second is rejected (not strictly newer). This is the
        // residual signer-discipline invariant — the contract must never accept two
        // curves at one observation instant, else a relayer could again pick the survivor.
        uint256 t = SETUP_TIME;
        uint256 deadline = SETUP_TIME + 1 hours;
        int256[] memory curveA = _flat(0.01e18);
        int256[] memory curveB = _flat(0.02e18);
        bytes[] memory sigA = _sign(curveA, curveA, t, deadline);
        bytes[] memory sigB = _sign(curveB, curveB, t, deadline);

        vm.warp(t);
        oracle.postRiskPremiums(_tenors(), curveA, curveA, t, deadline, sigA);

        vm.expectRevert(abi.encodeWithSelector(
            BaseTimelockedOracle.UpdateTooFrequent.selector, t, oracle.minUpdateIntervalSec()
        ));
        oracle.postRiskPremiums(_tenors(), curveB, curveB, t, deadline, sigB);
    }

    // ── Forced bounds activation: replay floor ─────────────────────────

    /// @dev A forced activation wipes the stored `updatedAt`s and `lastObservedAt`, switching off
    ///      the cooldown and per-tenor ordering. A superseded report that is still in bounds and
    ///      unexpired must not land again; a fresh recovery post still lands in one step.
    function test_forcedBoundsActivation_rejectsReplayOfSupersededReport() public {
        oracle.queueRateBoundsChange(MIN_BOUND, 0.07e18);
        uint256 tA = SETUP_TIME + oracle.SIGNER_TIMELOCK();
        uint256 tB = tA + 10 minutes;

        vm.warp(tA);
        int256[] memory reportA = _flat(0.065e18);
        bytes[] memory sigsA = _sign(reportA, reportA, tA, tA + 1 hours);
        oracle.postRiskPremiums(_tenors(), reportA, reportA, tA, tA + 1 hours, sigsA);

        vm.warp(tB);
        _postAt(_flat(0.08e18), _flat(0.08e18), tB, tB + 1 hours); // breaches the queued 7% cap

        oracle.activateRateBoundsChange(true);
        assertEq(oracle.lastObservedAt(), 0, "forced reset cleared the cooldown anchor");
        (, bool validAfterReset) = oracle.getUpRateByTenor(TENOR_7D);
        assertFalse(validAfterReset, "forced reset cleared the stored rates");
        assertEq(oracle.highestObservedAt(), tB, "replay floor survives the reset");

        // Report A is in the new bounds, inside maxAge and before its deadline: only the
        // replay floor stops it.
        vm.expectRevert(abi.encodeWithSelector(BaseTimelockedOracle.ObservationNotAfterHighest.selector, tA, tB));
        oracle.postRiskPremiums(_tenors(), reportA, reportA, tA, tA + 1 hours, sigsA);

        // Fresh recovery far below the breached rate: delta and cadence checks stay skipped.
        vm.warp(tB + 1);
        _postAt(_flat(0.01e18), _flat(0.01e18), tB + 1, tB + 1 + 1 hours);
        (int256 up, bool ok) = oracle.getUpRateByTenor(TENOR_7D);
        assertTrue(ok, "recovery post landed");
        assertEq(up, 0.01e18, "recovery rate stored");
        assertEq(oracle.highestObservedAt(), tB + 1, "floor advances with the recovery post");
    }

    // ── observedAt (audit L-11) ────────────────────────────────────────

    function test_post_revertsOnFutureObservedAt() public {
        int256[] memory rates = _flat(0.02e18);
        uint256 future = block.timestamp + 1 hours;
        uint256 deadline = block.timestamp + 1 hours;
        bytes[] memory sigs = _sign(rates, rates, future, deadline);

        vm.expectRevert(abi.encodeWithSelector(BaseTimelockedOracle.ObservedAtInFuture.selector, future));
        oracle.postRiskPremiums(_tenors(), rates, rates, future, deadline, sigs);
    }

    function test_post_revertsOnObservedAtOlderThanMaxAge() public {
        int256[] memory rates = _flat(0.02e18);
        uint256 stale = block.timestamp - 25 hours; // maxAge is 24h
        uint256 deadline = block.timestamp + 1 hours;
        bytes[] memory sigs = _sign(rates, rates, stale, deadline);

        vm.expectRevert(abi.encodeWithSelector(BaseTimelockedOracle.ObservedAtTooStale.selector, stale));
        oracle.postRiskPremiums(_tenors(), rates, rates, stale, deadline, sigs);
    }

    function test_post_storesObservedAtNotRelayTimeAsFreshnessTimestamp() public {
        int256[] memory rates = _flat(0.02e18);
        uint256 observedAt = SETUP_TIME - 20 hours; // in-range for the 24h maxAge
        uint256 deadline = SETUP_TIME + 3 hours;
        bytes[] memory sigs = _sign(rates, rates, observedAt, deadline); // signed at SETUP_TIME

        // Relay lands 2h after signing — data is now 22h old by observation time.
        vm.warp(SETUP_TIME + 2 hours);
        oracle.postRiskPremiums(_tenors(), rates, rates, observedAt, deadline, sigs);

        (,, uint256 updatedAt) = oracle.riskPremiums(TENOR_7D);
        assertEq(updatedAt, observedAt, "stored timestamp is observedAt, not the relay block time");

        (, bool validBefore) = oracle.getUpRateByTenor(TENOR_7D);
        assertTrue(validBefore, "22h-old observation still fresh");

        // 3h later the data is 25h old by OBSERVATION time — stale — even though the
        // relay block is only 3h old. A relay-stamped timestamp would still read fresh.
        vm.warp(SETUP_TIME + 5 hours);
        (, bool upValidAfter) = oracle.getUpRateByTenor(TENOR_7D);
        assertFalse(upValidAfter, "up staleness derives from observedAt");
        (, bool loValidAfter) = oracle.getLoRateByTenor(TENOR_7D);
        assertFalse(loValidAfter, "lo staleness derives from observedAt");
    }
}
