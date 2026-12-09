// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../../base/BaseTest.sol";
import "../../../contracts/lib/Errors.sol";
import "../../../contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexBorrowMorpho.sol";
import "../../../contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexSupplyMorpho.sol";
import { Market, MarketParams } from "../../../contracts/v1.1/oracles/cumulativeIndex/AbstractCumulativeIndexMorpho.sol";

/// @notice Resolution proof for audit L-10 ("Morpho index can change unexpectedly").
///
///         Morpho's totalAssets/totalShares ratio is not a lifetime accumulator: fully
///         unwinding a side resets it to the virtual-offset baseline (~1e21), and near dust
///         the supplier-favorable rounding residue can move it upward with no interest
///         accrued. Pre-fix, the adapters reported those readings with isValid=true, so
///         RateIndexLib either spliced a baseline reset into the recorded history (M-18
///         consequence) or monotone-clamped new exposure against a stale high-water epoch.
///
///         Post-fix, both adapters carry configured minAssets/minShares exposure floors and
///         report (0, false) whenever the relevant raw side sits below them. Consumed through
///         SwapCore, an update over a below-floor source reverts E606 — a full unwind is a
///         hard epoch boundary, never data.
contract WorkingIrm {
    function borrowRateView(MarketParams memory, Market memory) external pure returns (uint256) {
        return 1e16;
    }
}

contract LocalMockMorpho {
    mapping(bytes32 => Market) public markets;
    mapping(bytes32 => MarketParams) public marketParamsMap;

    function setMarket(bytes32 marketId, Market memory m) external {
        markets[marketId] = m;
    }

    function setMarketParams(bytes32 marketId, MarketParams memory p) external {
        marketParamsMap[marketId] = p;
    }

    function market(bytes32 id) external view returns (Market memory) {
        return markets[id];
    }

    function idToMarketParams(bytes32 id) external view returns (MarketParams memory) {
        return marketParamsMap[id];
    }
}

contract L10MorphoIndexEpochResetResolvedTest is BaseTest {
    bytes32 internal constant MARKET_ID = bytes32(uint256(0x10AA));

    // Floors sized as recommended for a 6-decimals loan token: 1 whole unit of assets,
    // matching share amount (× 1e6 Morpho VIRTUAL_SHARES).
    uint256 internal constant MIN_ASSETS = 1e6;
    uint256 internal constant MIN_SHARES = 1e12;

    LocalMockMorpho internal morpho;
    WorkingIrm internal irm;
    CumulativeIndexBorrowMorpho internal borrowOracle;
    CumulativeIndexSupplyMorpho internal supplyOracle;

    function setUp() public override {
        super.setUp();
        morpho = new LocalMockMorpho();
        irm = new WorkingIrm();
        borrowOracle = new CumulativeIndexBorrowMorpho(address(morpho), MARKET_ID, MIN_ASSETS, MIN_SHARES, "L10 borrow");
        supplyOracle = new CumulativeIndexSupplyMorpho(address(morpho), MARKET_ID, MIN_ASSETS, MIN_SHARES, "L10 supply");
        _setHealthyMarket();
    }

    function _setHealthyMarket() internal {
        morpho.setMarket(
            MARKET_ID,
            Market({
                totalSupplyAssets: 1_000_000e6,
                totalSupplyShares: 1_000_000e12,
                totalBorrowAssets: 500_000e6,
                totalBorrowShares: 500_000e12,
                lastUpdate: uint128(block.timestamp),
                fee: 0
            })
        );
        morpho.setMarketParams(
            MARKET_ID,
            MarketParams({
                loanToken: address(0xCAFE),
                collateralToken: address(0xBEEF),
                oracle: address(0xFADE),
                irm: address(irm),
                lltv: 0.8e18
            })
        );
    }

    // ── Adapter-level: the reset readings the finding describes are no longer data ──

    function test_borrow_fullRepayReset_failsClosed() public {
        (, bool okBefore) = borrowOracle.getCumulativeIndex();
        assertTrue(okBefore, "healthy market must read valid");

        // Borrow side fully repaid: assets and shares both zero, lastUpdate still nonzero.
        // Pre-fix this returned the virtual-offset baseline (~1e21) with isValid=true.
        morpho.setMarket(
            MARKET_ID,
            Market({
                totalSupplyAssets: 1_000_000e6,
                totalSupplyShares: 1_000_000e12,
                totalBorrowAssets: 0,
                totalBorrowShares: 0,
                lastUpdate: uint128(block.timestamp),
                fee: 0
            })
        );
        (uint256 index, bool isValid) = borrowOracle.getCumulativeIndex();
        assertEq(index, 0, "reset reading must not be reported");
        assertFalse(isValid, "fully repaid borrow side must fail closed");
    }

    function test_supply_fullWithdrawReset_failsClosed() public {
        (, bool okBefore) = supplyOracle.getCumulativeIndex();
        assertTrue(okBefore, "healthy market must read valid");

        // All borrows repaid and all supply withdrawn — the analogous supply-side reset.
        morpho.setMarket(
            MARKET_ID,
            Market({
                totalSupplyAssets: 0,
                totalSupplyShares: 0,
                totalBorrowAssets: 0,
                totalBorrowShares: 0,
                lastUpdate: uint128(block.timestamp),
                fee: 0
            })
        );
        (uint256 index, bool isValid) = supplyOracle.getCumulativeIndex();
        assertEq(index, 0);
        assertFalse(isValid, "fully withdrawn supply side must fail closed");
    }

    function test_supply_dustSharesWithAssetResidue_failsClosed() public {
        // The upward lever: split exact-share withdrawals burn shares toward dust while
        // supplier-favorable rounding leaves asset residue, jerking the ratio upward with
        // no interest accrued. Assets sit above the floor; shares sit below it.
        morpho.setMarket(
            MARKET_ID,
            Market({
                totalSupplyAssets: 5e6, // 5 USDC residue — above minAssets
                totalSupplyShares: uint128(MIN_SHARES - 1), // dust — below minShares
                totalBorrowAssets: 0,
                totalBorrowShares: 0,
                lastUpdate: uint128(block.timestamp),
                fee: 0
            })
        );
        (uint256 index, bool isValid) = supplyOracle.getCumulativeIndex();
        assertEq(index, 0);
        assertFalse(isValid, "dust-share ratio inflation must not be reported as growth");
    }

    function test_borrow_belowMinAssets_failsClosed() public {
        morpho.setMarket(
            MARKET_ID,
            Market({
                totalSupplyAssets: 1_000_000e6,
                totalSupplyShares: 1_000_000e12,
                totalBorrowAssets: uint128(MIN_ASSETS - 1),
                totalBorrowShares: uint128(MIN_SHARES),
                lastUpdate: uint128(block.timestamp),
                fee: 0
            })
        );
        (uint256 index, bool isValid) = borrowOracle.getCumulativeIndex();
        assertEq(index, 0);
        assertFalse(isValid, "below-minAssets borrow side must fail closed");
    }

    function test_exactlyAtFloors_isValid() public {
        morpho.setMarket(
            MARKET_ID,
            Market({
                totalSupplyAssets: uint128(MIN_ASSETS),
                totalSupplyShares: uint128(MIN_SHARES),
                totalBorrowAssets: uint128(MIN_ASSETS),
                totalBorrowShares: uint128(MIN_SHARES),
                lastUpdate: uint128(block.timestamp),
                fee: 0
            })
        );
        (uint256 bIdx, bool bOk) = borrowOracle.getCumulativeIndex();
        (uint256 sIdx, bool sOk) = supplyOracle.getCumulativeIndex();
        assertTrue(bOk && sOk, "floors are inclusive - at-floor sides are valid");
        assertGt(bIdx, 0);
        assertGt(sIdx, 0);
    }

    function test_constructor_rejectsDegenerateFloors() public {
        vm.expectRevert(bytes("Invalid minAssets"));
        new CumulativeIndexBorrowMorpho(address(morpho), MARKET_ID, 0, MIN_SHARES, "no assets floor");

        // Below VIRTUAL_SHARES (1e6) the virtual offset dominates the denominator and the
        // floor cannot bound dust sensitivity.
        vm.expectRevert(bytes("Invalid minShares"));
        new CumulativeIndexSupplyMorpho(address(morpho), MARKET_ID, MIN_ASSETS, 1e6 - 1, "weak shares floor");
    }

    // ── End-to-end: through SwapCore, a below-floor source is an epoch boundary (E606) ──

    function test_updateMarketRateIndex_revertsE606_afterFullUnwind() public {
        (bytes32 fixedId, ) = swapCore.createMarket(
            address(borrowOracle),
            address(baseSwapRateOracle),
            address(floatingBaseSwapRateOracle),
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
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );

        // Live source: updates succeed and record real data.
        swapCore.updateMarketRateIndex(fixedId);

        // Borrow side fully unwinds. The next update must revert E606 — the baseline reset
        // is never spliced into the recorded history and the old high-water is never
        // silently reused against post-reset exposure (fail-closed epoch boundary).
        morpho.setMarket(
            MARKET_ID,
            Market({
                totalSupplyAssets: 1_000_000e6,
                totalSupplyShares: 1_000_000e12,
                totalBorrowAssets: 0,
                totalBorrowShares: 0,
                lastUpdate: uint128(block.timestamp),
                fee: 0
            })
        );
        vm.expectRevert(Errors.E606.selector);
        swapCore.updateMarketRateIndex(fixedId);
    }
}
