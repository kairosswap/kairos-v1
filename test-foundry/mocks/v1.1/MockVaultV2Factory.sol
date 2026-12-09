// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.34;

import "./MockVaultV2.sol";

/**
 * @title MockVaultV2Factory
 * @notice Mock factory for testing Morpho Vault V2 integration locally
 */
contract MockVaultV2Factory {
    event CreateVaultV2(address owner, address asset, bytes32 salt, address newVaultV2);

    mapping(address => bool) public isVaultV2;

    function createVaultV2(address owner, address asset, bytes32 salt) external returns (address vault) {
        // Deploy a new MockVaultV2
        vault = address(new MockVaultV2{ salt: salt }(owner, asset));
        isVaultV2[vault] = true;
        emit CreateVaultV2(owner, asset, salt, vault);
    }
}
