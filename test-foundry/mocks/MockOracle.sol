// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import {ERC165} from "@openzeppelin/contracts/utils/introspection/ERC165.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import "../../contracts/interfaces/External.sol";
import "../../contracts/lib/SwapFormulas.sol";

contract MockOracle is ERC165, IRateOracle, ITenorRateOracle, ICumulativeRateOracle {
    int256 private _value;
    bool private _shouldRevert;

    // Tenor-based rate curve support
    mapping(uint256 => int256) private _tenorRates;
    uint256[] private _tenorPoints; // Sorted list of tenor points for interpolation
    bool private _useTenorCurve;

    // Whether this mock advertises a compounded-equivalent (bumped) tenor quote (default: simple).
    bool private _compoundedQuote;

    // Cumulative oracle support — auto-projects using current rate when queried
    uint256 private _cumulativeIndex;
    uint256 private _cumulativeIndexTimestamp;

    string public description;

    uint8 private _decimals = 18;

    constructor() {
        _value = 1e18; // Default to 1 WAD;
        _cumulativeIndex = 1e27; // INITIAL_INDEX (RAY)
        _cumulativeIndexTimestamp = block.timestamp;
        description = "MockOracle";
        _useTenorCurve = false;
    }

    function setValue(int256 value) external {
        _value = value;
    }

    function setReferenceRate(int256 newRate) external {
        _value = newRate;
    }

    function setCompoundedQuote(bool b) external {
        _compoundedQuote = b;
    }

    // Simulate a downstream gone fully dead on the capability getter (reverts on read).
    bool private _compoundedQuoteReverts;

    function setCompoundedQuoteReverts(bool b) external {
        _compoundedQuoteReverts = b;
    }

    function isCompoundedTenorQuote() external view returns (bool) {
        require(!_compoundedQuoteReverts, "dead");
        return _compoundedQuote;
    }

    function setShouldRevert(bool shouldRevert) external {
        _shouldRevert = shouldRevert;
    }

    /// @notice Set a rate for a specific tenor (enables tenor curve mode)
    /// @param tenorSeconds The tenor in seconds
    /// @param rate The rate for this tenor (in WAD), can be negative
    function setTenorRate(uint256 tenorSeconds, int256 rate) external {
        // Add to tenor points if new (check if tenor exists using a separate mapping would be cleaner but this works)
        bool tenorExists = false;
        for (uint256 i = 0; i < _tenorPoints.length; i++) {
            if (_tenorPoints[i] == tenorSeconds) {
                tenorExists = true;
                break;
            }
        }
        if (!tenorExists) {
            _insertSorted(tenorSeconds);
        }
        _tenorRates[tenorSeconds] = rate;
        _useTenorCurve = true;
    }

    /// @notice Insert a tenor point in sorted order
    function _insertSorted(uint256 tenor) private {
        uint256 len = _tenorPoints.length;
        _tenorPoints.push(tenor);

        // Bubble up to maintain sorted order
        for (uint256 i = len; i > 0; i--) {
            if (_tenorPoints[i] < _tenorPoints[i - 1]) {
                uint256 temp = _tenorPoints[i];
                _tenorPoints[i] = _tenorPoints[i - 1];
                _tenorPoints[i - 1] = temp;
            } else {
                break;
            }
        }
    }

    /// @notice Disable tenor curve mode (revert to flat rate)
    function disableTenorCurve() external {
        _useTenorCurve = false;
    }

    /// @notice Check if tenor curve mode is enabled
    function isTenorCurveEnabled() external view returns (bool) {
        return _useTenorCurve;
    }

    /// @notice Get the rate for a specific tenor (for testing)
    function getTenorRate(uint256 tenorSeconds) external view returns (int256) {
        return _tenorRates[tenorSeconds];
    }

    function latestRoundData() public view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, _value, block.timestamp, block.timestamp, 1);
    }

    function setDecimals(uint8 d) external {
        _decimals = d;
    }

    function decimals() external view returns (uint8) {
        return _decimals;
    }

    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC165) returns (bool) {
        return interfaceId == type(IOracleMetadata).interfaceId
            || interfaceId == type(IRateOracle).interfaceId
            || interfaceId == type(ITenorRateOracle).interfaceId
            || interfaceId == type(ICumulativeRateOracle).interfaceId
            || super.supportsInterface(interfaceId);
    }

    function getRate() external view returns (int256 rate, bool isValid) {
        require(!_shouldRevert, "Oracle reverted");
        (, rate, , , ) = latestRoundData();
        return (rate, true);
    }

    /// @notice Explicitly set the cumulative index (resets the auto-projection anchor)
    function setCumulativeIndex(uint256 idx) external {
        _cumulativeIndex = idx;
        _cumulativeIndexTimestamp = block.timestamp;
    }

    /// @notice Returns the cumulative index, auto-projected from the anchor using the current rate.
    ///         This mimics a real oracle adapter that reports a continuously-updated cumulative value.
    function getCumulativeIndex() external view returns (uint256, bool) {
        require(!_shouldRevert, "Oracle reverted");
        uint256 elapsed = block.timestamp - _cumulativeIndexTimestamp;
        if (elapsed == 0) {
            return (_cumulativeIndex, true);
        }
        uint256 projected = SwapFormulas.calculateNewRateIndex(_cumulativeIndex, _value, elapsed);
        return (projected, true);
    }

    // ITenorRateOracle implementation - supports tenor-based rate curve with interpolation
    function getRateByTenor(uint256 tenorSeconds) external view returns (int256 rate, bool isValid) {
        require(!_shouldRevert, "Oracle reverted");
        if (!_useTenorCurve || _tenorPoints.length == 0) {
            return (_value, true);
        }

        // Exact match - check if tenor exists in array
        for (uint256 i = 0; i < _tenorPoints.length; i++) {
            if (_tenorPoints[i] == tenorSeconds) {
                return (_tenorRates[tenorSeconds], true);
            }
        }

        // Find surrounding tenor points for interpolation
        uint256 lowerTenor = 0;
        uint256 upperTenor = 0;
        bool foundLower = false;
        bool foundUpper = false;

        for (uint256 i = 0; i < _tenorPoints.length; i++) {
            if (_tenorPoints[i] <= tenorSeconds) {
                lowerTenor = _tenorPoints[i];
                foundLower = true;
            }
            if (_tenorPoints[i] >= tenorSeconds && !foundUpper) {
                upperTenor = _tenorPoints[i];
                foundUpper = true;
            }
        }

        // Edge cases: tenor outside defined range
        if (!foundLower) {
            // Below all defined tenors - use lowest rate
            return (_tenorRates[_tenorPoints[0]], true);
        }
        if (!foundUpper) {
            // Above all defined tenors - use highest rate
            return (_tenorRates[_tenorPoints[_tenorPoints.length - 1]], true);
        }
        if (lowerTenor == upperTenor) {
            return (_tenorRates[lowerTenor], true);
        }

        // Linear interpolation between the two points (supports negative rates)
        int256 lowerRate = _tenorRates[lowerTenor];
        int256 upperRate = _tenorRates[upperTenor];

        // rate = lowerRate + (upperRate - lowerRate) * (tenorSeconds - lowerTenor) / (upperTenor - lowerTenor)
        int256 tenorRange = int256(upperTenor - lowerTenor);
        int256 tenorOffset = int256(tenorSeconds - lowerTenor);

        int256 interpolatedRate = lowerRate + ((upperRate - lowerRate) * tenorOffset) / tenorRange;

        return (interpolatedRate, true);
    }

    // ITenorRateOracle batch implementation — simple loop wrapper for testing
    function getRates(uint256[] calldata tenorSeconds) external view returns (int256[] memory rates, bool isValid) {
        rates = new int256[](tenorSeconds.length);
        for (uint256 i = 0; i < tenorSeconds.length; i++) {
            bool valid;
            (rates[i], valid) = this.getRateByTenor(tenorSeconds[i]);
            if (!valid) return (rates, false);
        }
        return (rates, true);
    }

}

// function setRate(uint256 rate) external {
//     _rate = rate;
// }

// function setForwardCurve(uint256 forwardCurve) external {
//     _forwardCurve = forwardCurve;
// }

// function setDiscountCurve(uint256 discountCurve) external {
//     _discountCurve = discountCurve;
// }

// function collateralPriceWad() external view override returns (uint256) {
//     return _value;
// }

// function baseSwapRateWad() external view override returns (uint256) {
//     return _rate; // Return in basis points as expected by the contract
// }

// function referenceRateWad() external view override returns (uint256) {
//     return _rate; // Return in basis points as expected by the contract
// }

// function forwardCurveWad() external view override returns (uint256) {
//     return _forwardCurve;
// }

// function discountCurveWad() external view override returns (uint256) {
//     return _discountCurve;
// }
