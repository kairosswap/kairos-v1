// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {ICumulativeRateOracle, IOracleMetadata, IPokeable} from "../../contracts/interfaces/External.sol";
import {CumulativeIndexBorrowAave, IAavePool} from "../../contracts/oracles/cumulativeIndex/CumulativeIndexBorrowAave.sol";
import {CumulativeIndexSupplyAave} from "../../contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexSupplyAave.sol";
import {CumulativeIndexBorrowCompound} from "../../contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexBorrowCompound.sol";
import {CumulativeIndexSupplyCompound} from "../../contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexSupplyCompound.sol";
import {CumulativeIndexBorrowMorpho} from "../../contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexBorrowMorpho.sol";
import {CumulativeIndexSupplyMorpho} from "../../contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexSupplyMorpho.sol";

/// @notice Minimal Aave pool returning a fixed RAY index for both borrow and supply reads,
///         so an adapter backed by it reports a healthy cumulative index.
contract MockAavePool {
    uint256 public index;

    constructor(uint256 _index) {
        index = _index;
    }

    function getReserveNormalizedVariableDebt(address) external view returns (uint256) {
        return index;
    }

    // Nonzero scaled debt keeps the borrow adapter on the projected-index path; the pool is its own debt token.
    function scaledTotalSupply() external pure returns (uint256) {
        return 1;
    }

    function getReserveData(address) external view returns (IAavePool.ReserveDataLegacy memory r) {
        r.variableBorrowIndex = uint128(index);
        r.variableDebtTokenAddress = address(this);
    }

    function getReserveNormalizedIncome(address) external view returns (uint256) {
        return index;
    }

    function FLASHLOAN_PREMIUM_TO_PROTOCOL() external pure returns (uint128) {
        return 100_00;
    }
}

/// @notice Shared helpers for the L-21 suites (this file and `test-foundry/v1.2/FluidAndWrapperErc165L21.t.sol`).
abstract contract CumulativeIndexErc165Base is Test {
    bytes32 internal constant MARKET_ID = bytes32(uint256(1));

    function _assertAdvertisesOracleInterfaces(address adapter) internal view {
        // Sanity: the read methods are implemented...
        assertGt(IOracleMetadata(adapter).decimals(), 0, "decimals() implemented");
        // ...and now the interfaces are advertised via ERC-165.
        assertTrue(
            IERC165(adapter).supportsInterface(type(IOracleMetadata).interfaceId),
            "IOracleMetadata advertised"
        );
        assertTrue(
            IERC165(adapter).supportsInterface(type(ICumulativeRateOracle).interfaceId),
            "ICumulativeRateOracle advertised"
        );
        assertTrue(IERC165(adapter).supportsInterface(type(IERC165).interfaceId), "IERC165 advertised");
        // ERC-165 requires the invalid id to be unsupported.
        assertFalse(IERC165(adapter).supportsInterface(0xffffffff), "invalid id unsupported");
    }
}

/// @notice L-21: first-party cumulative-index adapters must advertise ERC-165 support for
///         IOracleMetadata + ICumulativeRateOracle so they can serve as downstreams of
///         UpgradableCumulativeRateOracle (whose _requireDownstreamInterface gates on ERC-165
///         at construction, queue, and activation). The fix adds ERC165 + supportsInterface to
///         the shared AbstractCumulativeIndex base, so every adapter inherits it. The Fluid
///         adapter and wrapper cases live in `test-foundry/v1.2/FluidAndWrapperErc165L21.t.sol`.
contract CumulativeIndexErc165L21Test is CumulativeIndexErc165Base {
    /// @notice Every first-party Aave/Compound/Morpho borrow & supply adapter advertises the
    ///         oracle interfaces. Pre-fix these all returned false / reverted.
    function test_allAdaptersAdvertiseOracleInterfaces() public {
        // Real mock, not makeAddr: the supply adapter's constructor probes FLASHLOAN_PREMIUM_TO_PROTOCOL.
        address pool = address(new MockAavePool(1e27));
        address asset = makeAddr("asset");
        address comet = makeAddr("comet");
        address morpho = makeAddr("morpho");

        _assertAdvertisesOracleInterfaces(address(new CumulativeIndexBorrowAave(pool, asset, "aave-b")));
        _assertAdvertisesOracleInterfaces(address(new CumulativeIndexSupplyAave(pool, asset, "aave-s")));
        _assertAdvertisesOracleInterfaces(address(new CumulativeIndexBorrowCompound(comet, "comp-b")));
        _assertAdvertisesOracleInterfaces(address(new CumulativeIndexSupplyCompound(comet, "comp-s")));
        _assertAdvertisesOracleInterfaces(address(new CumulativeIndexBorrowMorpho(morpho, MARKET_ID, 1, 1e6, "morpho-b")));
        _assertAdvertisesOracleInterfaces(address(new CumulativeIndexSupplyMorpho(morpho, MARKET_ID, 1, 1e6, "morpho-s")));
    }

    /// @notice `IPokeable` is advertised only by adapters whose poke advances state: the Morpho
    ///         supply ratchet (its own checkpoint) and both Compound adapters (Comet's accrual
    ///         checkpoint). `OraclePokeLib.poke` probes this live once per spacing window, so a
    ///         missing advertisement silently disables the checkpoint and a spurious one wastes a
    ///         bounded-gas call once per window.
    function test_onlyStatefulAdaptersAdvertisePokeable() public {
        address pool = address(new MockAavePool(1e27));
        address asset = makeAddr("asset");
        address comet = makeAddr("comet");
        address morpho = makeAddr("morpho");

        assertTrue(
            IERC165(address(new CumulativeIndexSupplyMorpho(morpho, MARKET_ID, 1, 1e6, "morpho-s")))
                .supportsInterface(type(IPokeable).interfaceId),
            "Morpho supply ratchet must advertise IPokeable"
        );
        assertTrue(
            IERC165(address(new CumulativeIndexBorrowCompound(comet, "comp-b")))
                .supportsInterface(type(IPokeable).interfaceId),
            "Compound borrow adapter must advertise IPokeable (Comet checkpoint)"
        );
        assertTrue(
            IERC165(address(new CumulativeIndexSupplyCompound(comet, "comp-s")))
                .supportsInterface(type(IPokeable).interfaceId),
            "Compound supply adapter must advertise IPokeable (Comet checkpoint)"
        );

        // The rest are stateless views. In particular the Morpho borrow adapter shares a base
        // with the supply one, so this pins the advertisement to the child rather than the base.
        assertFalse(
            IERC165(address(new CumulativeIndexBorrowMorpho(morpho, MARKET_ID, 1, 1e6, "morpho-b")))
                .supportsInterface(type(IPokeable).interfaceId),
            "Morpho borrow adapter is stateless"
        );
        assertFalse(
            IERC165(address(new CumulativeIndexBorrowAave(pool, asset, "aave-b")))
                .supportsInterface(type(IPokeable).interfaceId),
            "Aave borrow adapter is stateless"
        );
        assertFalse(
            IERC165(address(new CumulativeIndexSupplyAave(pool, asset, "aave-s")))
                .supportsInterface(type(IPokeable).interfaceId),
            "Aave supply adapter is stateless"
        );
    }
}
