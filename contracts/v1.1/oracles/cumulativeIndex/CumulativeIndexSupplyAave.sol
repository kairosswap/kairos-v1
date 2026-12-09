// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { Ownable2Step, Ownable } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { AbstractCumulativeIndex } from "../../../oracles/cumulativeIndex/AbstractCumulativeIndex.sol";

/// @notice Minimal interface for Aave V3 Pool — projected liquidity (supply) index
interface IAavePool {
    /// @notice Returns the normalized income (liquidity index), projected to the current block
    /// @dev Uses the same binomial approximation as Aave's internal accrual logic,
    ///      so the returned value matches what Aave would store on the next state update.
    /// @param asset The address of the underlying supply asset
    /// @return The cumulative liquidity index in RAY (1e27)
    function getReserveNormalizedIncome(address asset) external view returns (uint256);

    /// @notice Share of the flash loan premium accrued to the treasury, in bps (10000 = 100%)
    function FLASHLOAN_PREMIUM_TO_PROTOCOL() external view returns (uint128);
}

/// @title CumulativeIndexSupplyAave
/// @notice Adapter that exposes Aave V3's projected liquidity index as a cumulative oracle.
///         Returns the index in RAY (1e27) — no conversion needed for RateIndexLib's Cumulative convention.
contract CumulativeIndexSupplyAave is AbstractCumulativeIndex, Ownable2Step {
    /// @dev Aave PercentageMath basis: 10000 bps = 100%
    uint128 private constant FULL_PREMIUM_TO_PROTOCOL = 100_00;

    IAavePool public immutable aavePool;
    address public immutable asset;

    /// @notice Exact FLASHLOAN_PREMIUM_TO_PROTOCOL the pool must report for reads to be valid.
    /// @dev Any premium share not routed to the treasury is cumulated straight into the
    ///      liquidity index, letting a flash loan instantaneously move this oracle's reading.
    ///      The pool proxy is governance-upgradeable, so the value is rechecked on every read,
    ///      not just at construction — a drift makes getCumulativeIndex() fail closed until the
    ///      owner has reviewed the new pool implementation and updated this expectation.
    uint128 public expectedFlashloanPremiumToProtocol;

    event ExpectedFlashloanPremiumToProtocolSet(uint128 previousValue, uint128 newValue);

    constructor(address _aavePool, address _asset, string memory description_)
        AbstractCumulativeIndex(description_)
        Ownable(msg.sender)
    {
        require(_aavePool != address(0), "Invalid pool");
        require(_asset != address(0), "Invalid asset");
        // Fail fast at deploy: hardcoded to 100% in Aave v3.3+ implementations
        // (configurator-settable before that). getCumulativeIndex() re-enforces this
        // against expectedFlashloanPremiumToProtocol on every read thereafter.
        require(
            IAavePool(_aavePool).FLASHLOAN_PREMIUM_TO_PROTOCOL() == FULL_PREMIUM_TO_PROTOCOL,
            "Flash premium not 100% treasury"
        );
        aavePool = IAavePool(_aavePool);
        asset = _asset;
        expectedFlashloanPremiumToProtocol = FULL_PREMIUM_TO_PROTOCOL;
    }

    /// @notice Updates the FLASHLOAN_PREMIUM_TO_PROTOCOL value the adapter requires from the pool.
    /// @dev Only set below 100_00 after verifying the active pool implementation does NOT
    ///      cumulate the LP premium share into the liquidity index — otherwise a flash loan
    ///      can move this oracle's reading within a single block. Values above Aave's 100%
    ///      basis are rejected outright.
    function setExpectedFlashloanPremiumToProtocol(uint128 newExpected) external onlyOwner {
        require(newExpected <= FULL_PREMIUM_TO_PROTOCOL, "Premium exceeds 100% basis");
        emit ExpectedFlashloanPremiumToProtocolSet(expectedFlashloanPremiumToProtocol, newExpected);
        expectedFlashloanPremiumToProtocol = newExpected;
    }

    function getCumulativeIndex() external view returns (uint256 cumulativeIndex, bool isValid) {
        // Recheck premium routing on every read: the pool proxy is upgradeable, and an
        // implementation that shares the flash-loan premium with suppliers makes the
        // liquidity index flash-loan-manipulable. Fail closed on mismatch or a missing getter.
        try aavePool.FLASHLOAN_PREMIUM_TO_PROTOCOL() returns (uint128 premiumToProtocol) {
            if (premiumToProtocol != expectedFlashloanPremiumToProtocol) {
                return (0, false);
            }
        } catch {
            return (0, false);
        }
        try aavePool.getReserveNormalizedIncome(asset) returns (uint256 index) {
            return (index, index > 0);
        } catch {
            return (0, false);
        }
    }

    function decimals() external pure returns (uint8) {
        return 27;
    }
}
