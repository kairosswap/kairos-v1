// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { ERC165 } from "@openzeppelin/contracts/utils/introspection/ERC165.sol";
import { ICumulativeRateOracle, IOracleMetadata } from "../../interfaces/External.sol";

/// @title AbstractCumulativeIndex
/// @notice Base contract for cumulative index oracle adapters.
///         Provides shared boilerplate: description storage and setReferenceRate no-op.
///         Children must implement getCumulativeIndex() and decimals().
/// @dev Inherits ERC165 and advertises both IOracleMetadata and ICumulativeRateOracle
///      (UpgradableCumulativeRateOracle's _requireDownstreamInterface() gates on
///      ERC-165 support at construction, queue, and activation). The advertisement is retained
///      for uniform introspection and the interface-gate regression tests, but note
///      the deployment policy documented on UpgradableCumulativeRateOracle: these adapters are consumed DIRECTLY as a
///      market's referenceRateOracle — the upgradable wrapper must NOT be deployed in front
///      of them in that slot (a downstream repoint would splice unrelated absolute index
///      levels under one RateIndexLib history key). Every cumulative adapter
///      (Aave/Compound/Morpho) inherits this, so the advertisement is shared in one place.
abstract contract AbstractCumulativeIndex is ERC165, ICumulativeRateOracle {
    string private _description;

    constructor(string memory description_) {
        _description = description_;
    }

    function description() external view returns (string memory) {
        return _description;
    }

    function setReferenceRate(int256) external {
        // No-op — cumulative index is read from an external protocol, not settable
    }

    /// @inheritdoc ERC165
    /// @dev Advertises the oracle interfaces the upgradable wrapper requires
    ///      (IOracleMetadata + ICumulativeRateOracle); IERC165 itself is handled by super.
    function supportsInterface(bytes4 interfaceId)
        public
        view
        virtual
        override(ERC165)
        returns (bool)
    {
        return interfaceId == type(IOracleMetadata).interfaceId
            || interfaceId == type(ICumulativeRateOracle).interfaceId
            || super.supportsInterface(interfaceId);
    }
}
