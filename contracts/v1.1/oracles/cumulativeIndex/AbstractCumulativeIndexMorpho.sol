// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { AbstractCumulativeIndex } from "../../../oracles/cumulativeIndex/AbstractCumulativeIndex.sol";

/// @dev Morpho Blue market state — matches Morpho's on-chain struct layout
struct Market {
    uint128 totalSupplyAssets;
    uint128 totalSupplyShares;
    uint128 totalBorrowAssets;
    uint128 totalBorrowShares;
    uint128 lastUpdate;
    uint128 fee;
}

/// @dev Morpho Blue market parameters — needed for IRM calls
struct MarketParams {
    address loanToken;
    address collateralToken;
    address oracle;
    address irm;
    uint256 lltv;
}

/// @notice Minimal interface for the Morpho Blue core contract
interface IMorpho {
    function market(bytes32 id) external view returns (Market memory);
    function idToMarketParams(bytes32 id) external view returns (MarketParams memory);
}

/// @notice Minimal interface for Morpho Blue Interest Rate Model
interface IIrm {
    function borrowRateView(MarketParams memory marketParams, Market memory market) external view returns (uint256);
}

/// @title AbstractCumulativeIndexMorpho
/// @notice Base contract for Morpho Blue cumulative index adapters (borrow & supply).
///         Consolidates shared Morpho types, constants, state, and the Taylor series helper.
///         Children only need to implement getCumulativeIndex().
abstract contract AbstractCumulativeIndexMorpho is AbstractCumulativeIndex {
    IMorpho public immutable morpho;
    bytes32 public immutable marketId;

    /// @dev Morpho Blue virtual offsets from SharesMathLib — prevent division by zero
    ///      and first-depositor inflation attacks
    uint256 internal constant VIRTUAL_ASSETS = 1;
    uint256 internal constant VIRTUAL_SHARES = 1e6;

    uint256 internal constant WAD = 1e18;

    /// @notice Exposure floors below which getCumulativeIndex() fails closed.
    /// @dev Unlike Aave's protocol-level accumulator, the Morpho share ratio is only a
    ///      trustworthy cumulative index while its side carries real exposure. Near zero the
    ///      ratio is dominated by the virtual offsets and per-operation rounding residue:
    ///      a fully repaid/withdrawn side resets the ratio to the virtual-offset baseline
    ///      (~1e21), and dust-level share totals let supplier-favorable rounding residue move
    ///      the ratio without any interest accruing. Both readings would be recorded (or
    ///      monotone-clamped against) as if they were genuine index movement. Below the
    ///      floors the adapter reports isValid=false instead; RateIndexLib.update() then
    ///      reverts E606, making a full unwind of the source a hard epoch boundary — no
    ///      baseline reset is spliced into the recorded history, and the old high-water is
    ///      never silently reused against post-reset exposure. Size the floors to the
    ///      smallest economically meaningful side (e.g. one whole loan-token unit of assets
    ///      and the matching minAssets × VIRTUAL_SHARES of shares); they are a dust/epoch
    ///      gate, not a market-depth guard — depth relative to Kairos exposure is an
    ///      operational concern, monitored off-chain.
    uint256 public immutable minAssets;
    uint256 public immutable minShares;

    constructor(
        address _morpho,
        bytes32 _marketId,
        uint256 _minAssets,
        uint256 _minShares,
        string memory description_
    ) AbstractCumulativeIndex(description_) {
        require(_morpho != address(0), "Invalid morpho");
        require(_minAssets > 0, "Invalid minAssets");
        // At minShares == VIRTUAL_SHARES the virtual offset is already half the denominator;
        // anything smaller would let it dominate and defeat the floor entirely.
        require(_minShares >= VIRTUAL_SHARES, "Invalid minShares");
        morpho = IMorpho(_morpho);
        marketId = _marketId;
        minAssets = _minAssets;
        minShares = _minShares;
    }

    /// @dev True when a side's raw (pre-projection) totals sit below the configured floors.
    ///      Checked against raw values on purpose: projection only inflates assets, so the
    ///      raw reading is the strictest test of whether real exposure backs the ratio.
    function _belowExposureFloor(uint256 assets, uint256 shares) internal view returns (bool) {
        return assets < minAssets || shares < minShares;
    }

    /// @dev Informational only — RateIndexLib does not use decimals() for Cumulative convention
    ///      (rate derivation divides one index by another, so the scale cancels).
    ///      The index is assets-per-share scaled by exactly 1e27, so 27 is the accurate value.
    ///      Note the level itself starts near 1e21, not 1e27: Morpho's VIRTUAL_SHARES (1e6)
    ///      makes one share worth ~1e-6 assets in an empty market. That is a property of the
    ///      quantity being measured, not of its encoding — consumers scaling the raw index by
    ///      10**decimals() must use 27 or they misread it by 1e9.
    function decimals() external pure returns (uint8) {
        return 27;
    }

    /// @dev 3-term Taylor series approximation of e^x - 1, matching Morpho's MathLib.
    ///      wTaylorCompounded(x) = x + x²/2 + x³/6
    function _wTaylorCompounded(uint256 x) internal pure returns (uint256) {
        uint256 firstTerm = x;
        uint256 secondTerm = x * x / 2 / WAD;
        uint256 thirdTerm = secondTerm * x / 3 / WAD;
        return firstTerm + secondTerm + thirdTerm;
    }
}
