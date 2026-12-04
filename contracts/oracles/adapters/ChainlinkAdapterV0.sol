// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import { ERC165 } from "@openzeppelin/contracts/utils/introspection/ERC165.sol";
import "../../interfaces/External.sol";

contract ChainlinkAdapterV0 is ERC165, IRateOracle {
    /// @notice Most negative value accepted for `minRateWad`. Mirrors `SwapFormulas.MAX_RATE_WAD`
    ///         (1e27 WAD = 1e9x notional/yr), the magnitude beyond which `Utils.normalizeRateInBounds`
    ///         rejects a reading outright (E725) — a floor below it could never bind before that gate.
    ///         Not imported from SwapFormulas so the adapter stays free of a library link.
    int256 public constant MIN_RATE_FLOOR_BOUND = -1e27;

    AggregatorV3Interface public immutable feed;
    AggregatorV3Interface public immutable sequencerUptimeFeed;
    uint256 public immutable maxAge;
    uint256 public immutable gracePeriod;
    /// @notice Saturating floor (WAD, non-positive) applied to the scaled feed answer.
    ///
    ///         Required by the `IRateOracle.getRate` precondition for adapters backing a
    ///         `RateConvention.SpotRate` or `.SpotCompoundRate` market: RateIndexLib integrates
    ///         rate·time into an index floored at `MIN_INDEX`, so unbounded negative readings pin
    ///         the index to that floor and settlement silently drops the accrual below it. A floor
    ///         here bounds how fast the index can decay and keeps the pinned regime unreachable in
    ///         practice. Clamping (not rejecting) is deliberate — returning `isValid = false`
    ///         would brick index updates (E606) for as long as the feed stays below the floor.
    ///
    ///         How to choose it: the most negative annualized rate the feed could legitimately
    ///         print, with headroom. e.g. -0.1e18 (-10%/yr) for a policy-rate feed. Set to
    ///         `MIN_RATE_FLOOR_BOUND` to disable the clamp — acceptable only for a feed that
    ///         backs no spot-convention market.
    int256 public immutable minRateWad;

    /// @param _sequencerUptimeFeed L2 sequencer uptime feed address, or address(0) to skip the check (e.g., on L1)
    /// @param _gracePeriod Seconds to wait after sequencer recovery before accepting data, or 0 to skip
    /// @param _minRateWad Saturating negative floor in WAD — see `minRateWad` for how to choose it.
    ///        Must be non-positive (a positive floor would clamp legitimate low rates upward) and at
    ///        or above `MIN_RATE_FLOOR_BOUND`.
    constructor(
        address _feed,
        uint256 _maxAge,
        address _sequencerUptimeFeed,
        uint256 _gracePeriod,
        int256 _minRateWad
    ) {
        require(_feed != address(0), "Invalid feed");
        require(_minRateWad <= 0 && _minRateWad >= MIN_RATE_FLOOR_BOUND, "Invalid min rate");
        feed = AggregatorV3Interface(_feed);
        sequencerUptimeFeed = AggregatorV3Interface(_sequencerUptimeFeed);
        maxAge = _maxAge;
        gracePeriod = _gracePeriod;
        minRateWad = _minRateWad;
    }

    function description() external view returns (string memory) {
        return feed.description();
    }

    function getRate() external view returns (int256 price, bool isValid) {
        (price, , isValid) = getPriceWithMetadata();
    }

    function decimals() external pure returns (uint8) {
        return 18;
    }

    function getPriceWithMetadata() public view returns (int256 price, uint256 updatedAt, bool isValid) {
        if (!_checkSequencer()) return (0, 0, false);

        try feed.latestRoundData() returns (
            uint80 roundId,
            int256 answer,
            uint256 /* startedAt */,
            uint256 _updatedAt,
            uint80 answeredInRound
        ) {
            if (_updatedAt == 0) return (0, 0, false);
            if (_updatedAt > block.timestamp) return (0, 0, false);
            if (answeredInRound < roundId) return (0, 0, false);
            if (block.timestamp - _updatedAt > maxAge) return (0, 0, false);

            int256 scaledRate = _scaleToWadSigned(answer, feed.decimals());
            // Saturate, never reject — see `minRateWad`.
            if (scaledRate < minRateWad) scaledRate = minRateWad;

            return (scaledRate, _updatedAt, true);
        } catch {
            return (0, 0, false);
        }
    }

    function _checkSequencer() internal view returns (bool) {
        if (address(sequencerUptimeFeed) == address(0)) return true;

        try sequencerUptimeFeed.latestRoundData() returns (
            uint80 /* roundId */,
            int256 answer,
            uint256 startedAt,
            uint256 /* updatedAt */,
            uint80 /* answeredInRound */
        ) {
            // answer == 0: sequencer is up, answer == 1: sequencer is down
            if (answer != 0) return false;
            if (startedAt == 0) return false;

            if (gracePeriod > 0 && startedAt <= block.timestamp && block.timestamp - startedAt < gracePeriod)
                return false;

            return true;
        } catch {
            return false;
        }
    }

    function _scaleToWadSigned(int256 value, uint8 dec) internal pure returns (int256) {
        if (dec > 18) {
            return value / int256(10 ** (dec - 18));
        } else if (dec < 18) {
            return value * int256(10 ** (18 - dec));
        }
        return value;
    }

    /// @inheritdoc ERC165
    /// @dev Both ids are advertised because `BaseUpgradableOracleWrapper` probes them
    ///      separately: `type(IRateOracle).interfaceId` covers only `getRate()`, since
    ///      Solidity excludes inherited functions from an interface's id.
    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC165) returns (bool) {
        return
            interfaceId == type(IOracleMetadata).interfaceId ||
            interfaceId == type(IRateOracle).interfaceId ||
            super.supportsInterface(interfaceId);
    }
}
