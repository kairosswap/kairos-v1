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
    function getBorrowRate(uint256 utilization) external view returns (uint256);
    function accrueAccount(address account) external;
}

/// @title CumulativeIndexBorrowCompound
/// @notice Adapter that exposes Compound V3's baseBorrowIndex as a cumulative oracle,
///         projected forward to the current block using the same formula as Comet's
///         internal accruedInterestIndices().
///         Compound V3 stores the index at 1e15 scale (BASE_INDEX_SCALE); this adapter
///         scales it to RAY (1e27) for RateIndexLib's Cumulative convention.
/// @dev Pokeable: `poke()` checkpoints Comet. Between checkpoints the read is one
///      simple-interest projection whose relative growth decays with the time since
///      `lastAccrualTime`, so a trailing log-growth base quote drifts from the forward growth
///      settlement realizes (the BUY_FIXED quote undershoots after a checkpoint, the
///      BUY_FLOATING quote overshoots while none lands). SwapCore pokes the reference before
///      each index update (once per `Admin.pokeMinSpacingSec`), so segments stay within the
///      poke spacing only while the market is active. An idle market needs an off-chain
///      keeper that accrues Comet once `lastAccrualTime` is stale.
contract CumulativeIndexBorrowCompound is AbstractCumulativeIndex, IPokeable {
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
            uint256 borrowIndex = uint256(t.baseBorrowIndex);
            if (borrowIndex == 0) return (0, false);

            // Project forward if stale. If projection fails, surface that to the caller —
            // do NOT return a stale borrow index with isValid=true.
            uint256 elapsed = block.timestamp - uint256(t.lastAccrualTime);
            if (elapsed > 0) {
                bool ok;
                (borrowIndex, ok) = _tryProject(borrowIndex, elapsed);
                if (!ok) return (0, false);
            }

            return (borrowIndex * SCALE_FACTOR, true);
        } catch {
            return (0, false);
        }
    }

    /// @dev Projects baseBorrowIndex forward using Comet's accruedInterestIndices() formula.
    ///      Returns (projected, true) on success.
    ///      Returns (0, false) when getUtilization or getBorrowRate reverts — the current
    ///      index is unknowable and callers must treat the reading as invalid.
    function _tryProject(uint256 borrowIndex, uint256 elapsed) private view returns (uint256, bool) {
        try comet.getUtilization() returns (uint256 utilization) {
            try comet.getBorrowRate(utilization) returns (uint256 borrowRate) {
                uint256 projected = borrowIndex + borrowIndex * borrowRate * elapsed / FACTOR_SCALE;
                // Comet stores baseBorrowIndex as a uint64 and applies safe64 in accruedInterestIndices;
                // a projection past the uint64 cap is one Comet itself could never store — fail closed
                // rather than snapshot an impossible index.
                if (projected > type(uint64).max) return (0, false);
                return (projected, true);
            } catch {
                return (0, false); // getBorrowRate failed — projection unknowable
            }
        } catch {
            return (0, false); // getUtilization failed — projection unknowable
        }
    }

    /// @notice Checkpoints Comet's interest indices through its permissionless `accrueAccount`.
    /// @dev Read-invariant (`IPokeable`): Comet commits exactly the value `getCumulativeIndex`
    ///      projects, so a same-block read is unchanged. This assumes Comet's accrual matches
    ///      `_tryProject`; Comet is upgradeable by Compound governance, and an implementation
    ///      that changed its accrual formula would break the invariant.
    ///      Permissionless: `accrueAccount` is already callable by anyone, so exposing it here
    ///      grants no new capability. The account argument is arbitrary; the adapter's own costs
    ///      a one-time tracking write. A failed accrual is swallowed so the caller keeps its poke
    ///      window instead of retrying the call on every entry.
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
