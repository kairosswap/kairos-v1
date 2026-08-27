// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import { SwapCore } from "../../contracts/SwapCore.sol";
import { SwapStoreGovernor } from "../../contracts/SwapStoreGovernor.sol";
import { SwapCoreHarness } from "./SwapCoreHarness.sol";

/// @notice Mixin that deploys the production topology: SwapCore logic behind a
///         SwapStore, governed by a SwapStoreGovernor. Returns the STORE address cast
///         to the logic type, so tests exercise the exact delegatecall path production
///         uses. Governance owner is the test contract (`address(this)`), matching the
///         repo's "test contract owns all" convention (see BaseTest.setUp).
abstract contract CoreDeployer {
    /// @notice Governor of the most recently deployed core; exposed for upgrade-path tests.
    SwapStoreGovernor internal coreGovernor;

    function deployCore(address admin_) internal returns (SwapCore) {
        coreGovernor = new SwapStoreGovernor(address(new SwapCore(admin_)), address(this), address(this));
        return SwapCore(address(coreGovernor.store()));
    }

    function deployCoreHarness(address admin_) internal returns (SwapCoreHarness) {
        coreGovernor = new SwapStoreGovernor(address(new SwapCoreHarness(admin_)), address(this), address(this));
        return SwapCoreHarness(address(coreGovernor.store()));
    }
}
