// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";
import "./mocks/MockOracle.sol";
import { UpgradableTenorRateOracle } from "../contracts/oracles/wrappers/UpgradableTenorRateOracle.sol";

/// @title CreateMarketQuoteSemanticsGateTest
/// @notice Creation-time quote-semantics gate: a compounded-equivalent (bumped) tenor quote
///         is required in exactly one convention-slot combination — the BUY_FIXED slot of a
///         Cumulative market, whose floating leg settles as raw compounding index growth
///         against a straight-line fixed leg — and an explicit compounded attestation is
///         rejected everywhere else (Cumulative floating: overpays buyers from the pool;
///         Spot conventions: both legs settle linearized, so a bumped quote misprices either
///         slot). A missing/reverting attestation fails closed only on Cumulative, where
///         both quote shapes are plausible; Spot conventions accept unattested oracles.
contract CreateMarketQuoteSemanticsGateTest is BaseTest {
    function _create(address fixedBase, address floatingBase, address refOracle, Types.RateConvention convention)
        internal
        returns (bytes32, bytes32)
    {
        return swapCore.createMarket(
            refOracle,
            fixedBase,
            floatingBase,
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1,
            convention,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    function _newBase(bool compounded) internal returns (MockOracle m) {
        m = new MockOracle();
        m.setValue(DEFAULT_BASE_RATE);
        m.setCompoundedQuote(compounded);
    }

    // ── Fixed slot ────────────────────────────────────────────────────

    /// @dev The finding's scenario: a RawIndexBaseRateV1-style oracle (explicit un-bumped
    ///      attestation) in the BUY_FIXED slot of a Cumulative market.
    function test_fixedSlot_rejectsExplicitlyUnbumpedOracle() public {
        MockOracle raw = _newBase(false);
        MockOracle floating = _newBase(false);
        vm.expectRevert(Errors.E613.selector);
        _create(address(raw), address(floating), address(referenceRateOracle), Types.RateConvention.Cumulative);
    }

    /// @dev Fail closed on unknown semantics: an oracle whose attestation getter is
    ///      missing/reverting cannot take the fixed slot of a Cumulative market.
    function test_fixedSlot_rejectsUnattestedOracle() public {
        MockOracle unattested = _newBase(true);
        unattested.setCompoundedQuoteReverts(true); // reads as unimplemented
        MockOracle floating = _newBase(false);
        vm.expectRevert(Errors.E613.selector);
        _create(address(unattested), address(floating), address(referenceRateOracle), Types.RateConvention.Cumulative);
    }

    // ── Floating slot ─────────────────────────────────────────────────

    /// @dev H-02 direction: a bumped (compounded-equivalent) quote may exceed what a
    ///      sub-exponentially-compounding reference index realizes; reject it on the
    ///      side where the pool pays the fixed leg.
    function test_floatingSlot_rejectsBumpedOracle() public {
        MockOracle fixedBase = _newBase(true);
        MockOracle bumped = _newBase(true);
        vm.expectRevert(Errors.E614.selector);
        _create(address(fixedBase), address(bumped), address(referenceRateOracle), Types.RateConvention.Cumulative);
    }

    /// @dev The floating slot also fails closed on unknown semantics: an oracle whose
    ///      attestation getter is missing/reverting is rejected, same as the fixed slot.
    ///      Every base oracle on a Cumulative market must answer explicitly.
    function test_floatingSlot_rejectsUnattestedOracle() public {
        MockOracle fixedBase = _newBase(true);
        MockOracle unattested = _newBase(false);
        unattested.setCompoundedQuoteReverts(true);
        vm.expectRevert(Errors.E614.selector);
        _create(address(fixedBase), address(unattested), address(referenceRateOracle), Types.RateConvention.Cumulative);
    }

    // ── Pairing ───────────────────────────────────────────────────────

    function test_properPairingSucceeds() public {
        MockOracle fixedBase = _newBase(true);
        MockOracle floatingBase = _newBase(false);
        (bytes32 fid, bytes32 flid) =
            _create(address(fixedBase), address(floatingBase), address(referenceRateOracle), Types.RateConvention.Cumulative);
        assertTrue(fid != bytes32(0) && flid != bytes32(0));
    }

    /// @dev The two gates jointly forbid one oracle serving both slots of a Cumulative
    ///      pair: no single attestation satisfies opposite bounds.
    function test_sharedOracleBothSlotsRejected() public {
        MockOracle sharedTrue = _newBase(true);
        vm.expectRevert(Errors.E614.selector); // fixed side passes, floating side rejects
        _create(address(sharedTrue), address(sharedTrue), address(referenceRateOracle), Types.RateConvention.Cumulative);

        MockOracle sharedFalse = _newBase(false);
        vm.expectRevert(Errors.E613.selector); // fixed side rejects immediately
        _create(address(sharedFalse), address(sharedFalse), address(referenceRateOracle), Types.RateConvention.Cumulative);
    }

    // ── Convention scoping ────────────────────────────────────────────

    /// @dev Spot conventions settle the floating leg linearized (deriveRateFromIndex), so an
    ///      un-bumped quote is the only correct shape on both slots — a shared explicitly
    ///      un-bumped oracle passes, and so does a shared unattested one (silence is fatal
    ///      only on Cumulative, where both quote shapes are plausible).
    function test_spotConventions_acceptUnbumpedAndUnattestedShared() public {
        MockOracle freshRef = new MockOracle(); // BaseTest's reference is locked to Cumulative (E607)
        freshRef.setValue(DEFAULT_REF_RATE);
        MockOracle shared = _newBase(false);
        _create(address(shared), address(shared), address(freshRef), Types.RateConvention.SpotRate);

        MockOracle unattested = _newBase(false);
        unattested.setCompoundedQuoteReverts(true);
        MockOracle freshRef2 = new MockOracle();
        freshRef2.setValue(DEFAULT_REF_RATE);
        _create(address(unattested), address(unattested), address(freshRef2), Types.RateConvention.SpotCompoundRate);
    }

    /// @dev A compounded-equivalent quote is the right model only in the Cumulative fixed
    ///      slot; an oracle explicitly attesting one is rejected from either slot of a Spot
    ///      market — in the floating slot it would overpay buyers from the pool, in the
    ///      fixed slot it misprices against the linearized floating leg.
    function test_spotConventions_rejectBumpedEitherSlot() public {
        MockOracle bumped = _newBase(true);
        MockOracle plain = _newBase(false);

        MockOracle freshRef = new MockOracle();
        freshRef.setValue(DEFAULT_REF_RATE);
        vm.expectRevert(Errors.E613.selector);
        _create(address(bumped), address(plain), address(freshRef), Types.RateConvention.SpotRate);

        vm.expectRevert(Errors.E614.selector);
        _create(address(plain), address(bumped), address(freshRef), Types.RateConvention.SpotRate);

        MockOracle freshRef2 = new MockOracle();
        freshRef2.setValue(DEFAULT_REF_RATE);
        vm.expectRevert(Errors.E613.selector);
        _create(address(bumped), address(plain), address(freshRef2), Types.RateConvention.SpotCompoundRate);

        vm.expectRevert(Errors.E614.selector);
        _create(address(plain), address(bumped), address(freshRef2), Types.RateConvention.SpotCompoundRate);
    }

    // ── Wrapper composition ───────────────────────────────────────────

    /// @dev UpgradableTenorRateOracle freezes its downstream's attestation at construction,
    ///      so the gate composes through the wrapper: a wrapper built over a raw downstream
    ///      is rejected from the fixed slot, one over a bumped downstream from the floating
    ///      slot, and the properly paired wrappers pass.
    function test_gateComposesThroughWrapper() public {
        MockOracle rawDs = _newBase(false);
        MockOracle bumpedDs = _newBase(true);
        UpgradableTenorRateOracle rawWrapped =
            new UpgradableTenorRateOracle(DEFAULT_SWAP_TERM, Types.RateConvention.Cumulative, address(rawDs), address(this));
        UpgradableTenorRateOracle bumpedWrapped =
            new UpgradableTenorRateOracle(DEFAULT_SWAP_TERM, Types.RateConvention.Cumulative, address(bumpedDs), address(this));

        vm.expectRevert(Errors.E613.selector);
        _create(address(rawWrapped), address(rawWrapped), address(referenceRateOracle), Types.RateConvention.Cumulative);

        vm.expectRevert(Errors.E614.selector);
        _create(address(bumpedWrapped), address(bumpedWrapped), address(referenceRateOracle), Types.RateConvention.Cumulative);

        _create(address(bumpedWrapped), address(rawWrapped), address(referenceRateOracle), Types.RateConvention.Cumulative);
    }
}
