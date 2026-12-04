// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import {ERC165} from "@openzeppelin/contracts/utils/introspection/ERC165.sol";
import "../contracts/interfaces/External.sol";
import "../contracts/oracles/wrappers/BaseUpgradableOracleWrapper.sol";
import "../contracts/oracles/wrappers/UpgradableSidedPremiumOracle.sol";

/// @notice Mock implementation of `IDualSidedPremiumOracle` with adjustable per-side
///         rates and validity. Lets tests target every branch of the wrapper —
///         including downstream-bricked-on-activate paths — without having to set
///         up the full EIP-712 posting pipeline of `RiskRateOracle`.
contract MockDualSidedOracle is ERC165, IDualSidedPremiumOracle {
    int256 public upRate = 0.03e18;
    int256 public loRate = 0.01e18;
    bool public reportInvalid;
    bool public shouldRevert;
    uint8 internal _decimals = 18;

    function setRates(int256 _up, int256 _lo) external { upRate = _up; loRate = _lo; }
    function setInvalid(bool v) external { reportInvalid = v; }
    function setRevert(bool v) external { shouldRevert = v; }
    function setDecimals(uint8 d) external { _decimals = d; }

    function decimals() external view override returns (uint8) { return _decimals; }
    function description() external pure override returns (string memory) { return "MockDualSidedOracle"; }

    function getUpRateByTenor(uint256) external view override returns (int256, bool) {
        require(!shouldRevert, "reverted");
        return (upRate, !reportInvalid);
    }

    function getLoRateByTenor(uint256) external view override returns (int256, bool) {
        require(!shouldRevert, "reverted");
        return (loRate, !reportInvalid);
    }

    function getUpRates(uint256[] calldata tenors) external view override returns (int256[] memory r, bool ok) {
        require(!shouldRevert, "reverted");
        r = new int256[](tenors.length);
        for (uint256 i = 0; i < tenors.length; i++) r[i] = upRate;
        return (r, !reportInvalid);
    }

    function getLoRates(uint256[] calldata tenors) external view override returns (int256[] memory r, bool ok) {
        require(!shouldRevert, "reverted");
        r = new int256[](tenors.length);
        for (uint256 i = 0; i < tenors.length; i++) r[i] = loRate;
        return (r, !reportInvalid);
    }

    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC165) returns (bool) {
        return interfaceId == type(IOracleMetadata).interfaceId
            || interfaceId == type(IDualSidedPremiumOracle).interfaceId
            || super.supportsInterface(interfaceId);
    }
}

/// @notice ERC-165 mock that *does not* advertise `IDualSidedPremiumOracle`.
///         Used to verify the wrapper rejects an interface-incompatible downstream.
contract NotDualSidedOracle is ERC165 {
    function decimals() external pure returns (uint8) { return 18; }
    function description() external pure returns (string memory) { return "NotDualSidedOracle"; }
    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC165) returns (bool) {
        return interfaceId == type(IOracleMetadata).interfaceId || super.supportsInterface(interfaceId);
    }
}

contract UpgradableSidedPremiumOracleTest is Test {
    address internal owner = address(0xA11CE);
    uint256 internal constant TENOR_30D = 30 days;

    MockDualSidedOracle internal downstream;
    UpgradableSidedPremiumOracle internal upWrapper;
    UpgradableSidedPremiumOracle internal loWrapper;

    function setUp() public {
        downstream = new MockDualSidedOracle();
        upWrapper = new UpgradableSidedPremiumOracle(true, TENOR_30D, address(downstream), owner);
        loWrapper = new UpgradableSidedPremiumOracle(false, TENOR_30D, address(downstream), owner);
    }

    // ─── Construction ──────────────────────────────────────────────────

    function test_constructor_setsImmutables() public view {
        assertEq(upWrapper.isUpperSide(), true);
        assertEq(loWrapper.isUpperSide(), false);
        assertEq(upWrapper.defaultTenorSeconds(), TENOR_30D);
        assertEq(upWrapper.downstream(), address(downstream));
    }

    function test_constructor_revertsOnZeroTenor() public {
        vm.expectRevert(UpgradableSidedPremiumOracle.InvalidTenor.selector);
        new UpgradableSidedPremiumOracle(true, 0, address(downstream), owner);
    }

    function test_constructor_revertsIfDownstreamMissingInterface() public {
        NotDualSidedOracle bad = new NotDualSidedOracle();
        vm.expectRevert(
            abi.encodeWithSelector(
                BaseUpgradableOracleWrapper.InterfaceNotSupported.selector,
                type(IDualSidedPremiumOracle).interfaceId
            )
        );
        new UpgradableSidedPremiumOracle(true, TENOR_30D, address(bad), owner);
    }

    // ─── Read routing ──────────────────────────────────────────────────

    function test_upWrapper_returnsUpRate() public {
        downstream.setRates(0.03e18, 0.01e18);
        (int256 rate, bool valid) = upWrapper.getRate();
        assertEq(rate, 0.03e18);
        assertTrue(valid);
    }

    function test_loWrapper_returnsLoRate() public {
        downstream.setRates(0.03e18, 0.01e18);
        (int256 rate, bool valid) = loWrapper.getRate();
        assertEq(rate, 0.01e18);
        assertTrue(valid);
    }

    function test_invalidPropagation_bothSides() public {
        downstream.setInvalid(true);
        (, bool upValid) = upWrapper.getRate();
        (, bool loValid) = loWrapper.getRate();
        assertFalse(upValid);
        assertFalse(loValid);
    }

    // ─── Emergency cutoff ──────────────────────────────────────────────

    function test_cutoff_independentPerWrapper() public {
        vm.prank(owner);
        upWrapper.engageEmergencyCutoff();

        (, bool upValid) = upWrapper.getRate();
        assertFalse(upValid, "up wrapper should report invalid under cutoff");

        // lo wrapper is a separate contract; its cutoff is unchanged.
        (, bool loValid) = loWrapper.getRate();
        assertTrue(loValid, "lo wrapper should remain valid");
    }

    function test_cutoff_stableInvalidWhenDownstreamReverts() public {
        // The cutoff must produce a stable invalid response even when the active
        // downstream has started reverting — the failure mode an operator engages
        // the cutoff to contain. The wrapper checks emergencyCutoff before the
        // downstream call, so the read never bubbles up the downstream revert.
        vm.prank(owner);
        upWrapper.engageEmergencyCutoff();

        downstream.setRevert(true);

        (int256 rate, bool valid) = upWrapper.getRate();
        assertEq(rate, 0);
        assertFalse(valid);
    }

    // ─── Upgrade path: queue + activate ───────────────────────────────

    function test_upgradeDownstream_routesToNewDownstream() public {
        MockDualSidedOracle replacement = new MockDualSidedOracle();
        replacement.setRates(0.05e18, 0.02e18);

        vm.prank(owner);
        upWrapper.queueDownstream(address(replacement));

        vm.warp(block.timestamp + 3 days);
        vm.prank(owner);
        upWrapper.activateDownstream();

        (int256 rate, bool valid) = upWrapper.getRate();
        assertEq(rate, 0.05e18);
        assertTrue(valid);
    }

    function test_upgradeDownstream_revertsIfBrickedOnActivation() public {
        MockDualSidedOracle replacement = new MockDualSidedOracle();
        replacement.setRates(0.05e18, 0.02e18);

        vm.prank(owner);
        upWrapper.queueDownstream(address(replacement));

        // Replacement reports invalid by the time activation runs.
        replacement.setInvalid(true);

        vm.warp(block.timestamp + 3 days);
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.DownstreamUnhealthy.selector);
        upWrapper.activateDownstream();
    }

    function test_upgradeDownstream_validatesSideSpecificMethod() public {
        // Bricked replacement: queue passes ERC-165/decimals, but activation
        // calls the side-specific read view (`getUpRateByTenor` for the up
        // wrapper) which reverts — so activation must surface DownstreamUnhealthy.
        MockDualSidedOracle replacement = new MockDualSidedOracle();

        vm.prank(owner);
        upWrapper.queueDownstream(address(replacement));

        replacement.setRevert(true);

        vm.warp(block.timestamp + 3 days);
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.DownstreamUnhealthy.selector);
        upWrapper.activateDownstream();
    }

    function test_decimalsMismatch_blocksUpgrade() public {
        MockDualSidedOracle replacement = new MockDualSidedOracle();
        replacement.setDecimals(6);

        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(BaseUpgradableOracleWrapper.DecimalsMismatch.selector, 18, 6)
        );
        upWrapper.queueDownstream(address(replacement));
    }

    // ─── Negative-premium gate (L-08) ─────────────────────────────────

    /// @notice KAIRO premiums are unconditionally non-negative (E612 at the consumer,
    ///         RiskRateOracle rejects negative posts at source). Activating a downstream
    ///         whose SELECTED side reads negative must revert instead of wedging every
    ///         buy on this side behind another 3-day replacement delay.
    function test_upSide_activateNegativeUpProbe_reverts_L08() public {
        MockDualSidedOracle replacement = new MockDualSidedOracle();
        replacement.setRates(-0.01e18, 0.02e18);

        vm.prank(owner);
        upWrapper.queueDownstream(address(replacement));

        vm.warp(block.timestamp + 3 days);
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                BaseUpgradableOracleWrapper.NegativeDownstreamRate.selector, TENOR_30D, -0.01e18
            )
        );
        upWrapper.activateDownstream();

        // Activation failed: the healthy original downstream stays active.
        assertEq(upWrapper.downstream(), address(downstream));
        (int256 rate, bool valid) = upWrapper.getRate();
        assertEq(rate, 0.03e18);
        assertTrue(valid);
    }

    function test_loSide_activateNegativeLoProbe_reverts_L08() public {
        MockDualSidedOracle replacement = new MockDualSidedOracle();
        replacement.setRates(0.02e18, -0.01e18);

        vm.prank(owner);
        loWrapper.queueDownstream(address(replacement));

        vm.warp(block.timestamp + 3 days);
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                BaseUpgradableOracleWrapper.NegativeDownstreamRate.selector, TENOR_30D, -0.01e18
            )
        );
        loWrapper.activateDownstream();
    }

    /// @notice The health probe is side-scoped: a negative OPPOSITE-side premium is the
    ///         pair's other wrapper's concern and must not block this side's activation.
    function test_upSide_negativeOppositeSideIgnored_L08() public {
        MockDualSidedOracle replacement = new MockDualSidedOracle();
        replacement.setRates(0.05e18, -0.01e18);

        vm.prank(owner);
        upWrapper.queueDownstream(address(replacement));

        vm.warp(block.timestamp + 3 days);
        vm.prank(owner);
        upWrapper.activateDownstream();

        (int256 rate, bool valid) = upWrapper.getRate();
        assertEq(rate, 0.05e18);
        assertTrue(valid);
    }

    /// @notice Runtime defense in depth: a downstream that turns negative POST-activation is
    ///         invalidated in the cutoff shape, never forwarded. The consumer
    ///         (`Utils.getRiskPremiumOracleRate`) then rejects the read as an invalid premium
    ///         (E605) rather than seeing the negative value.
    function test_runtimeNegativeFlip_readsInvalid_L08() public {
        downstream.setRates(-0.01e18, 0.01e18);
        (int256 rate, bool valid) = upWrapper.getRate();
        assertEq(rate, 0);
        assertFalse(valid);

        // The lo side is unaffected — its selected premium is still positive.
        (int256 loRate, bool loValid) = loWrapper.getRate();
        assertEq(loRate, 0.01e18);
        assertTrue(loValid);
    }

    /// @notice Recovery: after a negative flip, queueing a healthy replacement and waiting out
    ///         the 3-day timelock restores valid reads.
    function test_runtimeNegativeFlip_thenReplace_recovers_L08() public {
        downstream.setRates(-0.01e18, 0.01e18);
        (, bool valid) = upWrapper.getRate();
        assertFalse(valid);

        MockDualSidedOracle replacement = new MockDualSidedOracle();
        replacement.setRates(0.04e18, 0.02e18);

        vm.prank(owner);
        upWrapper.queueDownstream(address(replacement));
        vm.warp(block.timestamp + 3 days);
        vm.prank(owner);
        upWrapper.activateDownstream();

        (int256 rate, bool valid2) = upWrapper.getRate();
        assertEq(rate, 0.04e18);
        assertTrue(valid2);
    }

    // ─── ERC-165 ──────────────────────────────────────────────────────

    function test_supportsInterface_advertisesIRateOracle() public view {
        assertTrue(upWrapper.supportsInterface(type(IRateOracle).interfaceId));
        assertTrue(upWrapper.supportsInterface(type(IOracleMetadata).interfaceId));
        // Passthrough: a posted premium oracle has nothing to poke, so neither does its wrapper.
        assertFalse(upWrapper.supportsInterface(type(IPokeable).interfaceId), "premium wrapper is not pokeable");
        assertFalse(loWrapper.supportsInterface(type(IPokeable).interfaceId), "premium wrapper is not pokeable");
    }

    function test_requiredDownstreamInterface_isDualSided() public view {
        assertEq(upWrapper.requiredDownstreamInterface(), type(IDualSidedPremiumOracle).interfaceId);
    }
}
