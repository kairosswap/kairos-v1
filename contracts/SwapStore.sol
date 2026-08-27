// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

/*//////////////////////////////////////////////////////////////
    ██╗  ██╗ █████╗ ██╗██████╗  ██████╗ ███████╗
    ██║ ██╔╝██╔══██╗██║██╔══██╗██╔═══██╗██╔════╝
    █████╔╝ ███████║██║██████╔╝██║   ██║███████╗
    ██╔═██╗ ██╔══██║██║██╔══██╗██║   ██║╚════██║
    ██║  ██╗██║  ██║██║██║  ██║╚██████╔╝███████║
    ╚═╝  ╚═╝╚═╝  ╚═╝╚═╝╚═╝  ╚═╝ ╚═════╝ ╚══════╝

    permissionless, onchain: interest rate swaps
                                     PROTOCOL v1
//////////////////////////////////////////////////////////////*/

import { Proxy } from "@openzeppelin/contracts/proxy/Proxy.sol";
import { ERC1967Utils } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

/**
 * @title SwapStore
 * @notice Holds ALL protocol storage and ALL protocol-held tokens, delegatecalling every
 *         call into the current SwapCore implementation. SwapCore itself is a stateless
 *         logic module: its storage layout is executed here, its linked libraries
 *         (Utils / VirtualShareLib / RateIndexLib / SwapFormulas) delegatecall-chain
 *         through in this contract's context, and every protocol event is emitted under
 *         this address. Users, satellites (Views, SwapPositionWrapper, adapters), and
 *         indexers bind to THIS address; it is stable across logic upgrades.
 *
 *         The only mutable authority over this contract is the immutable
 *         `SwapStoreGovernor`, which can repoint the implementation behind a 3-day
 *         timelock and can renounce that power permanently (one-way). See
 *         SwapStoreGovernor for the governance surface.
 *
 * @dev Storage-safety invariants (load-bearing — see contracts/CLAUDE.md):
 *      - This contract declares ZERO storage variables. Its only state is the standard
 *        ERC-1967 implementation slot (`keccak256("eip1967.proxy.implementation") - 1`),
 *        which cannot collide with SwapCore's sequential layout (slot 0 =
 *        ReentrancyGuard `_status`, then SwapCore's declared slots). Any ordinary state
 *        variable added here would silently alias a SwapCore slot — never add one.
 *      - SwapCore needs no initialization through the proxy: its constructor writes only
 *        the `admin` immutable, and OZ 5.0.2 ReentrancyGuard treats the zero-initialized
 *        `_status` slot exactly like NOT_ENTERED (it only rejects `_status == ENTERED`).
 *      - The inherited OZ `Proxy` fallback is payable (SwapCore.createMarket is payable)
 *        and bubbles returndata verbatim (SwapCore's internal `try this.updateMarketRateIndex`
 *        self-call routes back through this fallback and relies on faithful revert data).
 *        There is deliberately NO `receive()`: an empty-calldata ETH send delegatecalls
 *        into SwapCore, which has no fallback, so it reverts — identical to sending ETH
 *        to the monolithic SwapCore today, and no ETH can be stranded here.
 *      - The three external functions below are the store's entire own ABI surface. They
 *        shadow their 4-byte selectors for ALL callers, so they are distinctively
 *        `kairos`-prefixed and a forge test (SwapStore.t.sol) asserts none of them
 *        collides with any SwapCore / harness selector.
 */
contract SwapStore is Proxy {
    /// @notice Sole upgrade authority. Immutable — renouncing upgradability happens
    ///         inside the governor, which permanently refuses to call `kairosUpgradeTo`
    ///         once renounced; there is no other caller and no way to rebind it.
    address public immutable KAIROS_GOVERNOR;

    error NotGovernor();
    error ZeroAddress();

    /// @param initialImplementation First SwapCore logic module. Validated (non-zero,
    ///        has code) and set by `ERC1967Utils.upgradeToAndCall`, which also emits the
    ///        standard ERC-1967 `Upgraded` event so explorers proxy-detect this contract.
    /// @param governor_ The SwapStoreGovernor that deploys this store from its constructor.
    constructor(address initialImplementation, address governor_) {
        if (governor_ == address(0)) revert ZeroAddress();
        KAIROS_GOVERNOR = governor_;
        ERC1967Utils.upgradeToAndCall(initialImplementation, "");
    }

    /// @notice Repoint the implementation. Callable ONLY by the immutable governor, which
    ///         enforces the 3-day timelock, implementation validation, and renouncement.
    function kairosUpgradeTo(address newImplementation) external {
        if (msg.sender != KAIROS_GOVERNOR) revert NotGovernor();
        ERC1967Utils.upgradeToAndCall(newImplementation, "");
    }

    /// @notice Currently active SwapCore implementation (the ERC-1967 slot).
    function kairosImplementation() external view returns (address) {
        return ERC1967Utils.getImplementation();
    }

    function _implementation() internal view override returns (address) {
        return ERC1967Utils.getImplementation();
    }
}
