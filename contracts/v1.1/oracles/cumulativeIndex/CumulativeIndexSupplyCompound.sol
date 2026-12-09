// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { AbstractCumulativeIndex } from "../../../oracles/cumulativeIndex/AbstractCumulativeIndex.sol";
import { IPokeable } from "../../../interfaces/External.sol";

/// @dev Compound V3 Comet TotalsBasic struct — matches on-chain layout (CometStorage.sol)
struct TotalsBasic {
    uint64 baseSupplyIndex;
    uint64 baseBorrowIndex;
    uint64 trackingSupplyIndex;
    uint64 trackingBorrowIndex;
    uint104 totalSupplyBase;
    uint104 totalBorrowBase;
    uint40 lastAccrualTime;
    uint8 pauseFlags;
}

/// @notice Minimal interface for Compound V3 Comet contract
interface IComet {
    function totalsBasic() external view returns (TotalsBasic memory);
    function getUtilization() external view returns (uint256);
    function getSupplyRate(uint256 utilization) external view returns (uint256);
    function accrueAccount(address account) external;
}

/// @title CumulativeIndexSupplyCompound
/// @notice Adapter that exposes Compound V3's baseSupplyIndex as a cumulative oracle,
///         projected forward to the current block using the same formula as Comet's
///         internal accruedInterestIndices(). Compound V3 stores the index at 1e15 scale
///         (BASE_INDEX_SCALE); this adapter scales it to RAY (1e27) for RateIndexLib's
///         Cumulative convention.
/// @dev Pokeable: `poke()` checkpoints Comet, for the same reason as
///      `CumulativeIndexBorrowCompound`: between checkpoints the read is one simple-interest
///      projection, so a trailing log-growth base quote drifts from the forward growth
///      settlement realizes. SwapCore's pre-update poke bounds segments to
///      `Admin.pokeMinSpacingSec` only while the market is active; idle periods rely on the
///      same off-chain keeper.
contract CumulativeIndexSupplyCompound is AbstractCumulativeIndex, IPokeable {
    IComet public immutable comet;

    /// @dev Compound V3 BASE_INDEX_SCALE = 1e15; multiply by 1e12 to get RAY (1e27)
    uint256 internal constant SCALE_FACTOR = 1e12;

    /// @dev Compound V3 FACTOR_SCALE = 1e18 — used in mulFactor for interest accrual
    uint256 internal constant FACTOR_SCALE = 1e18;

    constructor(address _comet, string memory description_)
        AbstractCumulativeIndex(description_)
    {
        require(_comet != address(0), "Invalid comet");
        comet = IComet(_comet);
    }

    function getCumulativeIndex() external view returns (uint256 cumulativeIndex, bool isValid) {
        try comet.totalsBasic() returns (TotalsBasic memory t) {
            uint256 supplyIndex = uint256(t.baseSupplyIndex);
            if (supplyIndex == 0) return (0, false);

            // Project forward if stale. If projection fails, surface that to the caller —
            // do NOT return a stale supply index with isValid=true.
            uint256 elapsed = block.timestamp - uint256(t.lastAccrualTime);
            if (elapsed > 0) {
                bool ok;
                (supplyIndex, ok) = _tryProject(supplyIndex, elapsed);
                if (!ok) return (0, false);
            }

            return (supplyIndex * SCALE_FACTOR, true);
        } catch {
            return (0, false);
        }
    }

    /// @dev Projects baseSupplyIndex forward using Comet's accruedInterestIndices() formula.
    ///      Returns (projected, true) on success.
    ///      Returns (0, false) when getUtilization or getSupplyRate reverts — the current
    ///      index is unknowable and callers must treat the reading as invalid.
    function _tryProject(uint256 supplyIndex, uint256 elapsed) private view returns (uint256, bool) {
        try comet.getUtilization() returns (uint256 utilization) {
            try comet.getSupplyRate(utilization) returns (uint256 supplyRate) {
                uint256 projected = supplyIndex + supplyIndex * supplyRate * elapsed / FACTOR_SCALE;
                // Comet stores baseSupplyIndex as a uint64 and applies safe64 in accruedInterestIndices;
                // a projection past the uint64 cap is one Comet itself could never store — fail closed
                // rather than snapshot an impossible index.
                if (projected > type(uint64).max) return (0, false);
                return (projected, true);
            } catch {
                return (0, false); // getSupplyRate failed — projection unknowable
            }
        } catch {
            return (0, false); // getUtilization failed — projection unknowable
        }
    }

    /// @notice Checkpoints Comet's interest indices through its permissionless `accrueAccount`.
    /// @dev Read-invariant (`IPokeable`): Comet commits exactly the value `getCumulativeIndex`
    ///      projects, so a same-block read is unchanged. Same Comet trust assumption, permission
    ///      model and failure handling as `CumulativeIndexBorrowCompound.poke`.
    function poke() external {
        try comet.accrueAccount(address(this)) {} catch {}
    }

    /// @inheritdoc AbstractCumulativeIndex
    function supportsInterface(bytes4 interfaceId) public view override returns (bool) {
        return interfaceId == type(IPokeable).interfaceId || super.supportsInterface(interfaceId);
    }

    function decimals() external pure returns (uint8) {
        return 27;
    }
}
