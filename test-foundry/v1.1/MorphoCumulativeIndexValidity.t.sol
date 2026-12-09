// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../../contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexBorrowMorpho.sol";
import "../../contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexSupplyMorpho.sol";
import { Market, MarketParams } from "../../contracts/v1.1/oracles/cumulativeIndex/AbstractCumulativeIndexMorpho.sol";
import "../../contracts/lib/RateIndexLib.sol";
import "../../contracts/interfaces/Types.sol";

/// @notice Test IRM that reverts on every borrowRateView call.
contract RevertingIrm {
    function borrowRateView(MarketParams memory, Market memory) external pure returns (uint256) {
        revert("IRM down");
    }
}

/// @notice Local Morpho mock — typed against the adapter's own struct definitions, since the
///         existing MockMorpho in contracts/mocks/ uses its own (compatible but distinct) types.
contract LocalMockMorpho {
    mapping(bytes32 => Market) public markets;
    mapping(bytes32 => MarketParams) public marketParamsMap;
    bool public reverts;

    function setMarket(bytes32 marketId, Market memory m) external {
        markets[marketId] = m;
    }

    function setMarketParams(bytes32 marketId, MarketParams memory p) external {
        marketParamsMap[marketId] = p;
    }

    function setReverts(bool _reverts) external {
        reverts = _reverts;
    }

    function market(bytes32 id) external view returns (Market memory) {
        require(!reverts, "morpho down");
        return markets[id];
    }

    function idToMarketParams(bytes32 id) external view returns (MarketParams memory) {
        require(!reverts, "morpho down");
        return marketParamsMap[id];
    }
}

contract WorkingIrm {
    function borrowRateView(MarketParams memory, Market memory) external pure returns (uint256) {
        return 1e16; // ~31.5% APR in WAD per second? Just a non-zero value for testing.
    }
}

/// @notice Thin harness that owns RateIndexLib storage, for end-to-end update() liveness tests.
contract MorphoRateIndexHarness {
    using RateIndexLib for RateIndexLib.RateIndex;

    RateIndexLib.RateIndex internal rateIndex;

    function initialize(address oracle, Types.RateConvention convention) external {
        rateIndex.initialize(oracle, convention);
    }

    function update(address oracle) external returns (uint256) {
        return rateIndex.update(oracle);
    }

    function getIndex(address oracle) external view returns (uint256) {
        return rateIndex.getIndex(oracle);
    }
}

contract MorphoCumulativeIndexValidityTest is Test {
    LocalMockMorpho public morpho;
    bytes32 public constant MARKET_ID = bytes32(uint256(1));

    function setUp() public {
        morpho = new LocalMockMorpho();
    }

    function _setMarket(uint128 lastUpdate, address irm) internal {
        morpho.setMarket(MARKET_ID, Market({
            totalSupplyAssets: 1_000_000e18,
            totalSupplyShares: 1_000_000e24, // VIRTUAL_SHARES factor → starts ~1e6 per asset
            totalBorrowAssets: 500_000e18,
            totalBorrowShares: 500_000e24,
            lastUpdate: lastUpdate,
            fee: 0
        }));
        morpho.setMarketParams(MARKET_ID, MarketParams({
            loanToken: address(0xCAFE),
            collateralToken: address(0xBEEF),
            oracle: address(0xFADE),
            irm: irm,
            lltv: 0.8e18
        }));
    }

    // ============ Borrow Adapter ============

    function test_borrow_currentBlock_returnsValid() public {
        // No staleness: lastUpdate == block.timestamp → projection skipped → valid
        WorkingIrm irm = new WorkingIrm();
        _setMarket(uint128(block.timestamp), address(irm));

        CumulativeIndexBorrowMorpho oracle = new CumulativeIndexBorrowMorpho(address(morpho), MARKET_ID, 1, 1e6, "borrow");
        (uint256 index, bool isValid) = oracle.getCumulativeIndex();

        assertTrue(isValid, "current-block read must be valid");
        assertGt(index, 0, "index must be non-zero");
    }

    function test_borrow_staleWithWorkingIrm_returnsValid() public {
        // Staleness + working IRM → projection succeeds → valid
        WorkingIrm irm = new WorkingIrm();
        _setMarket(uint128(block.timestamp), address(irm));
        vm.warp(block.timestamp + 1 hours);

        CumulativeIndexBorrowMorpho oracle = new CumulativeIndexBorrowMorpho(address(morpho), MARKET_ID, 1, 1e6, "borrow");
        (uint256 index, bool isValid) = oracle.getCumulativeIndex();

        assertTrue(isValid, "projection must succeed with working IRM");
        assertGt(index, 0, "projected index must be non-zero");
    }

    function test_borrow_staleWithRevertingIrm_returnsInvalid() public {
        // Staleness + reverting IRM → projection unknowable → must report isValid=false
        RevertingIrm irm = new RevertingIrm();
        _setMarket(uint128(block.timestamp), address(irm));
        vm.warp(block.timestamp + 1 hours);

        CumulativeIndexBorrowMorpho oracle = new CumulativeIndexBorrowMorpho(address(morpho), MARKET_ID, 1, 1e6, "borrow");
        (uint256 index, bool isValid) = oracle.getCumulativeIndex();

        assertEq(index, 0, "index must be 0 on projection failure");
        assertFalse(isValid, "must report isValid=false rather than stale share ratio");
    }

    function test_borrow_zeroIrm_returnsValid() public {
        // params.irm == address(0) means market has no accrual; stale read is still accurate.
        _setMarket(uint128(block.timestamp), address(0));
        vm.warp(block.timestamp + 1 hours);

        CumulativeIndexBorrowMorpho oracle = new CumulativeIndexBorrowMorpho(address(morpho), MARKET_ID, 1, 1e6, "borrow");
        (uint256 index, bool isValid) = oracle.getCumulativeIndex();

        assertTrue(isValid, "no-IRM market is valid even when stale (no accrual to compute)");
        assertGt(index, 0);
    }

    function test_borrow_morphoReverts_returnsInvalid() public {
        WorkingIrm irm = new WorkingIrm();
        _setMarket(uint128(block.timestamp), address(irm));
        morpho.setReverts(true);

        CumulativeIndexBorrowMorpho oracle = new CumulativeIndexBorrowMorpho(address(morpho), MARKET_ID, 1, 1e6, "borrow");
        (uint256 index, bool isValid) = oracle.getCumulativeIndex();

        assertEq(index, 0);
        assertFalse(isValid, "morpho.market() revert must surface as isValid=false");
    }

    // ============ Supply Adapter ============

    function test_supply_currentBlock_returnsValid() public {
        WorkingIrm irm = new WorkingIrm();
        _setMarket(uint128(block.timestamp), address(irm));

        CumulativeIndexSupplyMorpho oracle = new CumulativeIndexSupplyMorpho(address(morpho), MARKET_ID, 1, 1e6, "supply");
        (uint256 index, bool isValid) = oracle.getCumulativeIndex();

        assertTrue(isValid);
        assertGt(index, 0);
    }

    function test_supply_staleWithWorkingIrm_returnsValid() public {
        WorkingIrm irm = new WorkingIrm();
        _setMarket(uint128(block.timestamp), address(irm));
        vm.warp(block.timestamp + 1 hours);

        CumulativeIndexSupplyMorpho oracle = new CumulativeIndexSupplyMorpho(address(morpho), MARKET_ID, 1, 1e6, "supply");
        (uint256 index, bool isValid) = oracle.getCumulativeIndex();

        assertTrue(isValid);
        assertGt(index, 0);
    }

    function test_supply_staleWithRevertingIrm_returnsInvalid() public {
        // The core fix: stale supply index + reverting IRM must NOT return the old
        // share ratio with isValid=true.
        RevertingIrm irm = new RevertingIrm();
        _setMarket(uint128(block.timestamp), address(irm));
        vm.warp(block.timestamp + 1 hours);

        CumulativeIndexSupplyMorpho oracle = new CumulativeIndexSupplyMorpho(address(morpho), MARKET_ID, 1, 1e6, "supply");
        (uint256 index, bool isValid) = oracle.getCumulativeIndex();

        assertEq(index, 0, "index must be 0 on projection failure");
        assertFalse(isValid, "must report isValid=false rather than stale share ratio");
    }

    function test_supply_zeroIrm_returnsValid() public {
        _setMarket(uint128(block.timestamp), address(0));
        vm.warp(block.timestamp + 1 hours);

        CumulativeIndexSupplyMorpho oracle = new CumulativeIndexSupplyMorpho(address(morpho), MARKET_ID, 1, 1e6, "supply");
        (uint256 index, bool isValid) = oracle.getCumulativeIndex();

        assertTrue(isValid, "no-IRM market is valid even when stale");
        assertGt(index, 0);
    }

    function test_supply_noBorrows_returnsValidWithoutProjection() public {
        // totalBorrowAssets == 0 → no interest accrues → projection branch skipped.
        // Even with a reverting IRM, the result must be valid (projection never runs).
        RevertingIrm irm = new RevertingIrm();
        morpho.setMarket(MARKET_ID, Market({
            totalSupplyAssets: 1_000_000e18,
            totalSupplyShares: 1_000_000e24,
            totalBorrowAssets: 0,
            totalBorrowShares: 0,
            lastUpdate: uint128(block.timestamp),
            fee: 0
        }));
        morpho.setMarketParams(MARKET_ID, MarketParams({
            loanToken: address(0xCAFE),
            collateralToken: address(0xBEEF),
            oracle: address(0xFADE),
            irm: address(irm),
            lltv: 0.8e18
        }));
        vm.warp(block.timestamp + 1 hours);

        CumulativeIndexSupplyMorpho oracle = new CumulativeIndexSupplyMorpho(address(morpho), MARKET_ID, 1, 1e6, "supply");
        (uint256 index, bool isValid) = oracle.getCumulativeIndex();

        assertTrue(isValid, "no-borrows path skips projection and is always valid");
        assertGt(index, 0);
    }

    // ============ Supply Zero-Quotient Truncation (M-79) ============

    event IndexClamped(address indexed oracle, uint256 reported, uint256 floor);

    /// @dev Post-bad-debt supply state: `assets` raw units stranded against `shares` supply
    ///      shares, borrow side fully written off, freshly accrued (no projection needed).
    function _setCollapsedSupplyMarket(uint128 assets, uint128 shares) internal {
        morpho.setMarket(MARKET_ID, Market({
            totalSupplyAssets: assets,
            totalSupplyShares: shares,
            totalBorrowAssets: 0,
            totalBorrowShares: 0,
            lastUpdate: uint128(block.timestamp),
            fee: 0
        }));
    }

    function test_supply_badDebtZeroQuotient_returnsMinimalValidIndex() public {
        // Severe bad-debt socialization: 1 raw asset unit against 3e27 shares. The ratio is
        // positive but (1+1)*1e27 / (3e27+1e6) truncates to zero — must report (1, true),
        // not (0, false), so RateIndexLib can clamp instead of E606-freezing settlement.
        _setCollapsedSupplyMarket(1, 3e27);

        CumulativeIndexSupplyMorpho oracle = new CumulativeIndexSupplyMorpho(address(morpho), MARKET_ID, 1, 1e6, "supply");
        (uint256 index, bool isValid) = oracle.getCumulativeIndex();

        assertEq(index, 1, "truncated-to-zero quotient must floor at 1");
        assertTrue(isValid, "live above-floor reading must stay valid");
    }

    function test_supply_truncationBoundary_controls() public {
        CumulativeIndexSupplyMorpho oracle = new CumulativeIndexSupplyMorpho(address(morpho), MARKET_ID, 1, 1e6, "supply");

        // Control just BELOW the boundary: quotient is exactly 1 without flooring.
        // numerator = (1+1)*1e27 = 2e27, denominator = (2e27-1e6)+1e6 = 2e27 → index 1.
        _setCollapsedSupplyMarket(1, 2e27 - 1e6);
        (uint256 index, bool isValid) = oracle.getCumulativeIndex();
        assertEq(index, 1, "exact-1 quotient unchanged");
        assertTrue(isValid);

        // Control just ABOVE the boundary: denominator = 2e27+2e6 → raw quotient 0 → floored to 1.
        _setCollapsedSupplyMarket(1, 2e27 + 1e6);
        (index, isValid) = oracle.getCumulativeIndex();
        assertEq(index, 1, "first truncating state floors to 1");
        assertTrue(isValid);

        // Healthy control well below the boundary: denominator = 1e27 → index 2.
        _setCollapsedSupplyMarket(1, 1e27 - 1e6);
        (index, isValid) = oracle.getCumulativeIndex();
        assertEq(index, 2, "non-truncating quotient reported as-is");
        assertTrue(isValid);
    }

    function test_supply_floorDoesNotValidateFailClosedPaths() public {
        CumulativeIndexSupplyMorpho oracle = new CumulativeIndexSupplyMorpho(address(morpho), MARKET_ID, 1, 1e6, "supply");

        // Below the exposure floor (assets < minAssets): still fails closed.
        _setCollapsedSupplyMarket(0, 3e27);
        (uint256 index, bool isValid) = oracle.getCumulativeIndex();
        assertEq(index, 0);
        assertFalse(isValid, "below-floor reading must stay invalid");

        // Collapsed state + stale + live borrows + reverting IRM: projection unknowable,
        // still fails closed — the floor only applies to a successfully computed quotient.
        RevertingIrm irm = new RevertingIrm();
        morpho.setMarket(MARKET_ID, Market({
            totalSupplyAssets: 1,
            totalSupplyShares: 3e27,
            totalBorrowAssets: 1,
            totalBorrowShares: 1e6,
            lastUpdate: uint128(block.timestamp),
            fee: 0
        }));
        morpho.setMarketParams(MARKET_ID, MarketParams({
            loanToken: address(0xCAFE),
            collateralToken: address(0xBEEF),
            oracle: address(0xFADE),
            irm: address(irm),
            lltv: 0.8e18
        }));
        vm.warp(block.timestamp + 1 hours);
        (index, isValid) = oracle.getCumulativeIndex();
        assertEq(index, 0);
        assertFalse(isValid, "failed projection must stay invalid");

        // Non-existent market: still fails closed.
        CumulativeIndexSupplyMorpho unknown = new CumulativeIndexSupplyMorpho(
            address(morpho), bytes32(uint256(999)), 1, 1e6, "supply"
        );
        (index, isValid) = unknown.getCumulativeIndex();
        assertEq(index, 0);
        assertFalse(isValid, "non-existent market must stay invalid");
    }

    function test_supply_badDebtCollapse_updateClampsInsteadOfE606() public {
        // End-to-end liveness: a healthy recorded index followed by the bad-debt collapse
        // must clamp to the high-water inside RateIndexLib.update() (emitting IndexClamped),
        // not revert E606 — the freeze mechanism M-79 describes.
        uint256 t0 = block.timestamp;
        _setMarket(uint128(t0), address(0)); // healthy market, no IRM (no projection)

        CumulativeIndexSupplyMorpho oracle = new CumulativeIndexSupplyMorpho(address(morpho), MARKET_ID, 1, 1e6, "supply");
        MorphoRateIndexHarness harness = new MorphoRateIndexHarness();
        harness.initialize(address(oracle), Types.RateConvention.Cumulative);
        uint256 healthy = harness.getIndex(address(oracle));
        assertGt(healthy, 1, "healthy index recorded at init");

        // Bad-debt socialization collapses the supply side; quotient truncates to zero.
        vm.warp(t0 + 1 days);
        morpho.setMarket(MARKET_ID, Market({
            totalSupplyAssets: 1,
            totalSupplyShares: 3e27,
            totalBorrowAssets: 0,
            totalBorrowShares: 0,
            lastUpdate: uint128(t0 + 1 days),
            fee: 0
        }));

        vm.expectEmit(true, true, true, true, address(harness));
        emit IndexClamped(address(oracle), 1, healthy);
        uint256 updated = harness.update(address(oracle));

        assertEq(updated, healthy, "update() must clamp to the prior high-water, not revert E606");
        assertEq(harness.getIndex(address(oracle)), healthy, "recorded index holds the high-water");
    }

    function test_supply_pokedRatchet_settlementNeverClampsAndKeepsAccruing() public {
        // The clamp above is the failure the ratchet removes. Once the adapter is poked (as
        // `createMarket` and every `updateMarketRateIndex` do), a write-down is absorbed by
        // the adapter, so RateIndexLib never sees a decrease to clamp, and the floating leg
        // keeps accruing instead of freezing at the pre-loss high-water.
        uint256 t0 = block.timestamp;
        _setMarket(uint128(t0), address(0)); // healthy market, no IRM (no projection)

        CumulativeIndexSupplyMorpho oracle = new CumulativeIndexSupplyMorpho(address(morpho), MARKET_ID, 1, 1e6, "supply");
        oracle.poke(); // seed, as market creation would

        MorphoRateIndexHarness harness = new MorphoRateIndexHarness();
        harness.initialize(address(oracle), Types.RateConvention.Cumulative);
        uint256 healthy = harness.getIndex(address(oracle));

        // 2% bad-debt socialization: supply assets fall, shares stay outstanding.
        vm.warp(t0 + 1 days);
        _setSupplySide(980_000e18, 1_000_000e24, uint128(t0 + 1 days));
        oracle.poke();

        uint256 afterLoss = harness.update(address(oracle));
        assertEq(afterLoss, healthy, "loss leaves the index flat rather than clamped down");

        // Interest resumes on the post-loss base, while the RAW ratio is still far below its
        // pre-loss peak — the settlement index is running off the re-anchored base, which is
        // exactly what the high-water clamp made impossible.
        vm.warp(t0 + 2 days);
        _setSupplySide(981_000e18, 1_000_000e24, uint128(t0 + 2 days));

        (uint256 rawRatio, ) = oracle.liveShareRatio();
        assertLt(rawRatio, healthy, "control: raw ratio has NOT recovered the pre-loss peak");

        uint256 resumed = harness.update(address(oracle));
        assertGt(resumed, healthy, "floating leg keeps accruing instead of freezing for months");
    }

    /// @dev Sets the supply side directly, holding the borrow side empty so no projection runs.
    function _setSupplySide(uint128 assets, uint128 shares, uint128 lastUpdate) internal {
        morpho.setMarket(MARKET_ID, Market({
            totalSupplyAssets: assets,
            totalSupplyShares: shares,
            totalBorrowAssets: 0,
            totalBorrowShares: 0,
            lastUpdate: lastUpdate,
            fee: 0
        }));
    }

    // ============ Decimals Metadata (I-22) ============

    function test_decimals_matchEncodingScale() public {
        // The index is assets-per-share scaled by exactly 1e27, so declared decimals must
        // be 27 — not 18, which would make decimals()-trusting consumers misread by 1e9.
        CumulativeIndexBorrowMorpho borrow = new CumulativeIndexBorrowMorpho(address(morpho), MARKET_ID, 1, 1e6, "borrow");
        CumulativeIndexSupplyMorpho supply = new CumulativeIndexSupplyMorpho(address(morpho), MARKET_ID, 1, 1e6, "supply");

        assertEq(borrow.decimals(), 27, "borrow adapter decimals");
        assertEq(supply.decimals(), 27, "supply adapter decimals");

        // Fresh above-floor market: one share is worth ~1/VIRTUAL_SHARES = 1e-6 assets,
        // which at the declared 27 decimals reads as ~1e21 — the virtual-share level
        // effect, not an encoding of 18 decimals. (A fully EMPTY market no longer
        // demonstrates this: since audit L-10 a below-floor side reads isValid=false.)
        morpho.setMarket(MARKET_ID, Market({
            totalSupplyAssets: 1e12,
            totalSupplyShares: 1e18,
            totalBorrowAssets: 1e12,
            totalBorrowShares: 1e18,
            lastUpdate: uint128(block.timestamp),
            fee: 0
        }));
        (uint256 supplyIdx, bool supplyOk) = supply.getCumulativeIndex();
        (uint256 borrowIdx, bool borrowOk) = borrow.getCumulativeIndex();
        assertTrue(supplyOk && borrowOk);
        assertApproxEqRel(supplyIdx, 1e27 / 1e6, 1e8, "fresh-market supply index is ~1e-6 at 27 decimals");
        assertApproxEqRel(borrowIdx, 1e27 / 1e6, 1e8, "fresh-market borrow index is ~1e-6 at 27 decimals");

        // Numerically equal asset and share totals read as exactly ~1 asset per share at
        // 27 decimals (up to the virtual offsets).
        morpho.setMarket(MARKET_ID, Market({
            totalSupplyAssets: 1_000_000e18,
            totalSupplyShares: 1_000_000e18,
            totalBorrowAssets: 500_000e18,
            totalBorrowShares: 500_000e18,
            lastUpdate: uint128(block.timestamp),
            fee: 0
        }));
        (supplyIdx, supplyOk) = supply.getCumulativeIndex();
        assertTrue(supplyOk);
        assertApproxEqRel(supplyIdx, 1e27, 1e12, "1:1 asset/share ratio reads as ~1e27");
    }
}
