// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Errors.sol";
import "../contracts/interfaces/External.sol";
import {ERC165} from "@openzeppelin/contracts/utils/introspection/ERC165.sol";

/// @notice Spot reference-rate oracle that passes getRate() but is broken on the
///         decimals() read that RateIndexLib.update() needs for normalization. Used to
///         prove the creation-time decimals probe (finding L-41) rejects such an oracle
///         before the market is recorded, rather than after time advances when update()
///         (and every buySwap/withdraw/settle that calls it) would brick the market.
contract SpotRefBadDecimals is ERC165, IRateOracle {
    enum DecMode { Healthy, Reverts, OutOfRange }

    DecMode public decMode;
    int256 private constant RATE = 0.05e18;

    constructor(DecMode m) {
        decMode = m;
    }

    function getRate() external pure returns (int256, bool) {
        return (RATE, true); // healthy on the path the creation probe used to check
    }

    function decimals() external view returns (uint8) {
        if (decMode == DecMode.Reverts) revert("decimals reverts");
        if (decMode == DecMode.OutOfRange) return 30; // > 27 sane ceiling
        return 18;
    }

    function description() external pure returns (string memory) {
        return "SpotRefBadDecimals";
    }

    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC165) returns (bool) {
        return interfaceId == type(IOracleMetadata).interfaceId
            || interfaceId == type(IRateOracle).interfaceId
            || super.supportsInterface(interfaceId);
    }
}

/// @title CreateMarketSpotDecimalsProbeTest
/// @notice Asserts the SpotRate/SpotCompoundRate creation probe in _initializeMarket reads
///         decimals() (mirroring RateIndexLib.update()), so a spot reference oracle whose
///         decimals() reverts or sits outside a sane range is rejected at creation. Without
///         this, such an oracle passes the getRate()-only gate, allows same-block activity
///         (update() short-circuits on elapsed == 0), then bricks once time advances.
contract CreateMarketSpotDecimalsProbeTest is BaseTest {
    function _tryCreateSpot(SpotRefBadDecimals ref, Types.RateConvention convention)
        internal
        returns (bytes32 spotFixedMarketId, bytes32 spotFloatingMarketId)
    {
        (spotFixedMarketId, spotFloatingMarketId) = swapCore.createMarket(
            address(ref),
            address(floatingBaseSwapRateOracle), // fixedBaseSwapRateOracle (un-attested: Spot slots forbid the compounded attestation)
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1,
            convention,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    function test_createMarket_revertsWhenSpotRateDecimalsReverts() public {
        SpotRefBadDecimals ref = new SpotRefBadDecimals(SpotRefBadDecimals.DecMode.Reverts);
        vm.expectRevert(Errors.E606.selector);
        _tryCreateSpot(ref, Types.RateConvention.SpotRate);
    }

    function test_createMarket_revertsWhenSpotRateDecimalsOutOfRange() public {
        SpotRefBadDecimals ref = new SpotRefBadDecimals(SpotRefBadDecimals.DecMode.OutOfRange);
        vm.expectRevert(Errors.E606.selector);
        _tryCreateSpot(ref, Types.RateConvention.SpotRate);
    }

    function test_createMarket_revertsWhenSpotCompoundDecimalsReverts() public {
        SpotRefBadDecimals ref = new SpotRefBadDecimals(SpotRefBadDecimals.DecMode.Reverts);
        vm.expectRevert(Errors.E606.selector);
        _tryCreateSpot(ref, Types.RateConvention.SpotCompoundRate);
    }

    function test_createMarket_revertsWhenSpotCompoundDecimalsOutOfRange() public {
        SpotRefBadDecimals ref = new SpotRefBadDecimals(SpotRefBadDecimals.DecMode.OutOfRange);
        vm.expectRevert(Errors.E606.selector);
        _tryCreateSpot(ref, Types.RateConvention.SpotCompoundRate);
    }

    /// @dev Control: a healthy 18-decimals spot oracle still creates and survives an update
    ///      after time advances (the path that would have reverted on a bad-decimals oracle).
    function test_createMarket_succeedsWithHealthySpotDecimals() public {
        SpotRefBadDecimals ref = new SpotRefBadDecimals(SpotRefBadDecimals.DecMode.Healthy);
        // no expectRevert
        (bytes32 spotFixedMarketId, ) = _tryCreateSpot(ref, Types.RateConvention.SpotRate);

        _advanceTime(1 days);
        swapCore.updateMarketRateIndex(spotFixedMarketId); // would revert on a bad-decimals reference oracle
    }
}
