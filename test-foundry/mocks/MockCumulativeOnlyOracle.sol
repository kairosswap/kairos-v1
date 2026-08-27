
// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import {ERC165} from "@openzeppelin/contracts/utils/introspection/ERC165.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import "../../contracts/interfaces/External.sol";
import "../../contracts/lib/SwapFormulas.sol";

/// @notice Mock oracle that ONLY implements ICumulativeRateOracle (no getRate()).
///         Mirrors real cumulative adapters (Aave, Compound, Morpho) which do not
///         implement IRateOracle. Used to verify that SwapCore never calls getRate()
///         on cumulative-convention oracles.

contract MockCumulativeOnlyOracle is ERC165, ICumulativeRateOracle {
    uint256 private _cumulativeIndex;
    uint256 private _cumulativeIndexTimestamp;
    int256 private _projectionRate;

    string public description;

    /// @notice Morpho market id this source claims to track. Defaults to bytes32(0); set via
    ///         `setMarketId` for `MorphoBaseRateV1`'s source↔market binding guard. Ignored by
    ///         market-agnostic consumers (e.g. `IndexBaseRateV1`).
    bytes32 public marketId;

    constructor() {
        _cumulativeIndex = 1e27; // INITIAL_INDEX (RAY)
        _cumulativeIndexTimestamp = block.timestamp;
        _projectionRate = 5e16; // 5% default rate for auto-projection
        description = "MockCumulativeOnlyOracle";
    }

    function decimals() external pure returns (uint8) {
        return 27;
    }

    function setReferenceRate(int256) external {
        // No-op — matches real cumulative adapters
    }

    function setCumulativeIndex(uint256 idx) external {
        _cumulativeIndex = idx;
        _cumulativeIndexTimestamp = block.timestamp;
    }

    function setProjectionRate(int256 rate) external {
        _projectionRate = rate;
    }

    function setMarketId(bytes32 id) external {
        marketId = id;
    }

    function getCumulativeIndex() external view returns (uint256, bool) {
        uint256 elapsed = block.timestamp - _cumulativeIndexTimestamp;
        if (elapsed == 0) {
            return (_cumulativeIndex, true);
        }
        uint256 projected = SwapFormulas.calculateNewRateIndex(_cumulativeIndex, _projectionRate, elapsed);
        return (projected, true);
    }


    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC165) returns (bool) {
        return interfaceId == type(IOracleMetadata).interfaceId
            || interfaceId == type(ICumulativeRateOracle).interfaceId
            || super.supportsInterface(interfaceId);
    }
}
