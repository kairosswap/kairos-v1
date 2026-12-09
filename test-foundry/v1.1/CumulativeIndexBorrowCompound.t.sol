// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

import "forge-std/Test.sol";
import {
    CumulativeIndexBorrowCompound,
    TotalsBasic
} from "../../contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexBorrowCompound.sol";
import { IPokeable, ICumulativeRateOracle } from "../../contracts/interfaces/External.sol";
import { Types } from "../../contracts/interfaces/Types.sol";
import { MockOracle } from "../mocks/MockOracle.sol";
import { RateIndexPokeHarness, PokeMarketFixture } from "../PokeOnRateIndexUpdate.t.sol";

/// @notice Minimal mock Comet that lets us drive `totalsBasic`, `getUtilization`,
///         and `getBorrowRate`. Reverts are toggleable per method. `accrueAccount` commits
///         the borrow index with Comet's accruedInterestIndices formula.
contract MockComet {
    TotalsBasic internal _totals;
    uint256 public utilization;
    uint256 public borrowRate;
    uint256 public accrueCalls;

    bool public totalsReverts;
    bool public utilReverts;
    bool public rateReverts;
    bool public accrueReverts;

    function setTotals(TotalsBasic memory t) external { _totals = t; }
    function setUtilization(uint256 u) external { utilization = u; }
    function setBorrowRate(uint256 r) external { borrowRate = r; }
    function setTotalsReverts(bool v) external { totalsReverts = v; }
    function setUtilReverts(bool v) external { utilReverts = v; }
    function setRateReverts(bool v) external { rateReverts = v; }
    function setAccrueReverts(bool v) external { accrueReverts = v; }

    function accrueAccount(address) external {
        if (accrueReverts) revert("accrue revert");
        uint256 elapsed = block.timestamp - uint256(_totals.lastAccrualTime);
        if (elapsed > 0) {
            uint256 idx = uint256(_totals.baseBorrowIndex);
            _totals.baseBorrowIndex = uint64(idx + idx * borrowRate * elapsed / 1e18);
            _totals.lastAccrualTime = uint40(block.timestamp);
        }
        accrueCalls++;
    }

    function totalsBasic() external view returns (TotalsBasic memory) {
        if (totalsReverts) revert("totals revert");
        return _totals;
    }
    function getUtilization() external view returns (uint256) {
        if (utilReverts) revert("util revert");
        return utilization;
    }
    function getBorrowRate(uint256) external view returns (uint256) {
        if (rateReverts) revert("rate revert");
        return borrowRate;
    }
}

/**
 * @title CumulativeIndexBorrowCompoundTest
 * @notice Pins the Compound V3 borrow-index adapter:
 *           - Returns the stored `baseBorrowIndex` scaled BASE_INDEX_SCALE (1e15) → RAY (1e27)
 *           - Projects forward when `elapsed > 0` using `getUtilization` + `getBorrowRate`
 *           - Reports `(0, false)` when the Comet getters revert and projection is unknowable
 *           - Returns `(0, false)` if the stored index is zero (uninitialized market)
 *           - Surfaces `(0, false)` if `totalsBasic` itself reverts
 */
contract CumulativeIndexBorrowCompoundTest is Test {
    uint256 constant BASE_INDEX_SCALE = 1e15;
    uint256 constant SCALE_FACTOR     = 1e12;   // BASE_INDEX_SCALE → RAY
    uint256 constant FACTOR_SCALE     = 1e18;
    uint256 constant RAY              = 1e27;
    uint256 constant SETUP_TIME       = 1_700_000_000;

    MockComet comet;
    CumulativeIndexBorrowCompound adapter;

    function setUp() public {
        vm.warp(SETUP_TIME);
        comet = new MockComet();
        adapter = new CumulativeIndexBorrowCompound(address(comet), "Compound V3 Borrow (mock)");
    }

    function _setIdx(uint64 borrowIdx, uint40 lastAccrualTime) internal {
        comet.setTotals(TotalsBasic({
            baseSupplyIndex:        0,
            baseBorrowIndex:        borrowIdx,
            trackingSupplyIndex:    0,
            trackingBorrowIndex:    0,
            totalSupplyBase:        0,
            totalBorrowBase:        0,
            lastAccrualTime:        lastAccrualTime,
            pauseFlags:             0
        }));
    }

    function test_returns_scaled_index_when_no_elapsed() public {
        uint64 idx = uint64(BASE_INDEX_SCALE);
        _setIdx(idx, uint40(SETUP_TIME));

        (uint256 result, bool ok) = adapter.getCumulativeIndex();
        assertTrue(ok, "valid");
        assertEq(result, uint256(idx) * SCALE_FACTOR, "scaled to RAY");
        assertEq(result, RAY, "1.0 borrow index equals RAY");
    }

    function test_projects_forward_when_elapsed_gt_zero() public {
        uint64 idx = uint64(BASE_INDEX_SCALE);
        _setIdx(idx, uint40(SETUP_TIME));

        // 5% borrow APR (FACTOR_SCALE-scaled, per-second rate)
        uint256 perSecondRate = 1.585e9;
        comet.setUtilization(0.5e18);
        comet.setBorrowRate(perSecondRate);

        uint256 elapsed = 1 hours;
        vm.warp(SETUP_TIME + elapsed);

        (uint256 result, bool ok) = adapter.getCumulativeIndex();
        assertTrue(ok, "valid");

        uint256 expected = (uint256(idx) + uint256(idx) * perSecondRate * elapsed / FACTOR_SCALE) * SCALE_FACTOR;
        assertEq(result, expected, "projection matches Comet formula");
        assertGt(result, RAY, "projected value above 1.0");
    }

    function test_invalid_when_getUtilization_reverts() public {
        // Stale Compound state + reverting getUtilization → projection unknowable.
        // Adapter must report (0, false) rather than the stored borrow-era share ratio.
        uint64 idx = uint64(BASE_INDEX_SCALE);
        _setIdx(idx, uint40(SETUP_TIME));

        vm.warp(SETUP_TIME + 1 hours);
        comet.setUtilReverts(true);

        (uint256 result, bool ok) = adapter.getCumulativeIndex();
        assertFalse(ok, "must report invalid when projection fails");
        assertEq(result, 0, "result zero on projection failure");
    }

    function test_invalid_when_getBorrowRate_reverts() public {
        // Stale Compound state + reverting getBorrowRate → projection unknowable.
        // Adapter must report (0, false) rather than the stored share ratio.
        uint64 idx = uint64(BASE_INDEX_SCALE);
        _setIdx(idx, uint40(SETUP_TIME));

        vm.warp(SETUP_TIME + 1 hours);
        comet.setUtilization(0.5e18);
        comet.setRateReverts(true);

        (uint256 result, bool ok) = adapter.getCumulativeIndex();
        assertFalse(ok, "must report invalid when projection fails");
        assertEq(result, 0, "result zero on projection failure");
    }

    function test_valid_when_getters_revert_but_no_elapsed() public {
        // No staleness → projection branch is skipped → reverting getters are irrelevant.
        uint64 idx = uint64(BASE_INDEX_SCALE);
        _setIdx(idx, uint40(SETUP_TIME));

        comet.setUtilReverts(true);
        comet.setRateReverts(true);

        (uint256 result, bool ok) = adapter.getCumulativeIndex();
        assertTrue(ok, "valid when no projection is required");
        assertEq(result, uint256(idx) * SCALE_FACTOR, "stored value returned as-is");
    }

    function test_invalid_when_index_is_zero() public {
        _setIdx(0, uint40(SETUP_TIME));
        (uint256 result, bool ok) = adapter.getCumulativeIndex();
        assertFalse(ok, "invalid on zero index");
        assertEq(result, 0, "result zero");
    }

    function test_invalid_when_totalsBasic_reverts() public {
        comet.setTotalsReverts(true);
        (uint256 result, bool ok) = adapter.getCumulativeIndex();
        assertFalse(ok, "invalid when Comet itself reverts");
        assertEq(result, 0, "result zero");
    }

    function test_invalid_when_projection_exceeds_uint64_max() public {
        // L-31: a near-uint64-max base index with a high rate over a short window projects past
        // the uint64 cap that Comet itself enforces via safe64 in accruedInterestIndices. The
        // adapter must fail closed rather than snapshot an index Comet could never store.
        // Before the fix this returned a large projected value with isValid=true.
        uint64 nearMaxIdx = type(uint64).max - 100;
        _setIdx(nearMaxIdx, uint40(SETUP_TIME));

        comet.setUtilization(1e18);
        comet.setBorrowRate(1e16); // unrealistically high per-second rate, drives projection over the cap

        uint256 elapsed = 1 hours;
        vm.warp(SETUP_TIME + elapsed);

        // Sanity: the projection (in Comet's uint64 base scale) indeed exceeds the cap.
        uint256 projected = uint256(nearMaxIdx) + uint256(nearMaxIdx) * 1e16 * elapsed / FACTOR_SCALE;
        assertGt(projected, type(uint64).max, "test setup must overflow the uint64 cap");

        (uint256 result, bool ok) = adapter.getCumulativeIndex();
        assertFalse(ok, "must report invalid when projection exceeds uint64 max");
        assertEq(result, 0, "result zero when projection exceeds uint64 max");
    }

    function test_valid_when_projection_within_uint64_max() public {
        // A near-uint64-max base index whose projection still fits uint64 stays valid — the
        // safe64 guard must not over-trigger on representable values.
        uint64 nearMaxIdx = type(uint64).max - 1e9;
        _setIdx(nearMaxIdx, uint40(SETUP_TIME));

        comet.setUtilization(0.5e18);
        comet.setBorrowRate(1); // negligible per-second rate

        uint256 elapsed = 1;
        vm.warp(SETUP_TIME + elapsed);

        uint256 projected = uint256(nearMaxIdx) + uint256(nearMaxIdx) * 1 * elapsed / FACTOR_SCALE;
        assertLe(projected, type(uint64).max, "test setup must stay within the uint64 cap");

        (uint256 result, bool ok) = adapter.getCumulativeIndex();
        assertTrue(ok, "valid when projection stays within uint64 max");
        assertEq(result, projected * SCALE_FACTOR, "guard does not over-trigger");
    }

    // ── poke (Comet checkpoint) ─────────────────────────────────────

    function _stale(uint256 elapsed) internal returns (uint64 idx, uint256 perSecondRate) {
        idx = uint64(BASE_INDEX_SCALE);
        perSecondRate = 1.585e9; // ~5% APR
        _setIdx(idx, uint40(SETUP_TIME));
        comet.setUtilization(0.5e18);
        comet.setBorrowRate(perSecondRate);
        vm.warp(SETUP_TIME + elapsed);
    }

    function test_supportsInterface_advertisesPokeable() public view {
        assertTrue(adapter.supportsInterface(type(IPokeable).interfaceId), "IPokeable");
        assertTrue(adapter.supportsInterface(type(ICumulativeRateOracle).interfaceId), "still a cumulative oracle");
    }

    function test_poke_checkpointsComet_readInvariant() public {
        _stale(30 days);
        (uint256 before, bool okBefore) = adapter.getCumulativeIndex();

        adapter.poke();

        (uint256 afterIdx, bool okAfter) = adapter.getCumulativeIndex();
        assertTrue(okBefore && okAfter, "valid on both sides of the poke");
        assertEq(afterIdx, before, "poke must not move a same-block read");
        assertEq(comet.accrueCalls(), 1, "Comet accrued");
        assertEq(comet.totalsBasic().lastAccrualTime, uint40(SETUP_TIME + 30 days), "checkpoint stamped now");
    }

    function test_poke_compoundsAcrossCheckpoints() public {
        // Same rate, same span: a mid-span checkpoint re-anchors the projection, so the end index
        // carries interest on interest that a single straight-line projection omits.
        _stale(15 days);
        adapter.poke();
        vm.warp(SETUP_TIME + 30 days);
        (uint256 checkpointed, ) = adapter.getCumulativeIndex();

        uint256 idx = BASE_INDEX_SCALE;
        uint256 straightLine = (idx + idx * 1.585e9 * 30 days / FACTOR_SCALE) * SCALE_FACTOR;
        assertGt(checkpointed, straightLine, "checkpointed growth compounds");
    }

    function test_poke_swallowsAccrualRevert() public {
        _stale(1 days);
        (uint256 before, ) = adapter.getCumulativeIndex();
        comet.setAccrueReverts(true);

        adapter.poke(); // must not revert

        (uint256 afterIdx, bool ok) = adapter.getCumulativeIndex();
        assertTrue(ok, "read stays valid");
        assertEq(afterIdx, before, "read unchanged");
        assertEq(comet.totalsBasic().lastAccrualTime, uint40(SETUP_TIME), "no checkpoint recorded");
    }

    function test_oraclePokeLib_detectsAndCheckpoints() public {
        // The protocol path: updateMarketRateIndex -> OraclePokeLib probes IPokeable live and pokes
        // the reference before reading it, once per pokeMinSpacingSec.
        RateIndexPokeHarness harness = new RateIndexPokeHarness();
        assertTrue(harness.supportsPoke(address(adapter)), "probe sees the adapter as pokeable");

        _stale(6 hours);
        harness.poke(address(adapter));
        assertEq(comet.accrueCalls(), 1, "first poke checkpoints Comet");
        assertEq(harness.lastPoke(address(adapter)), SETUP_TIME + 6 hours, "window recorded");

        vm.warp(SETUP_TIME + 6 hours + 30 minutes);
        harness.poke(address(adapter));
        assertEq(comet.accrueCalls(), 1, "inside the spacing window: no second checkpoint");

        vm.warp(SETUP_TIME + 7 hours);
        harness.poke(address(adapter));
        assertEq(comet.accrueCalls(), 2, "next window checkpoints again");
    }

    function test_decimals_returns_27() public view {
        assertEq(adapter.decimals(), 27, "RAY scale");
    }

    function test_constructor_rejects_zero_comet() public {
        vm.expectRevert(bytes("Invalid comet"));
        new CumulativeIndexBorrowCompound(address(0), "x");
    }
}

/// @notice The adapter as a live market's reference: SwapCore checkpoints Comet before every
///         index update (once per pokeMinSpacingSec) and records the same index it would have
///         recorded without the checkpoint, so pricing and settlement are unaffected.
contract CompoundBorrowReferencePokeTest is PokeMarketFixture {
    uint256 internal constant RATE_PER_SECOND = 1.585e9; // ~5% APR

    MockComet internal comet;
    CumulativeIndexBorrowCompound internal ref;

    function setUp() public override {
        super.setUp();
        vm.warp(IDX_SETUP_TIME);
        comet = new MockComet();
        comet.setTotals(TotalsBasic({
            baseSupplyIndex:     0,
            baseBorrowIndex:     uint64(1e15),
            trackingSupplyIndex: 0,
            trackingBorrowIndex: 0,
            totalSupplyBase:     0,
            totalBorrowBase:     0,
            lastAccrualTime:     uint40(IDX_SETUP_TIME),
            pauseFlags:          0
        }));
        comet.setUtilization(0.5e18);
        comet.setBorrowRate(RATE_PER_SECOND);
        ref = new CumulativeIndexBorrowCompound(address(comet), "Compound V3 Borrow (mock)");
    }

    function _market() internal returns (bytes32 fId) {
        MockOracle base = new MockOracle();
        base.setValue(DEFAULT_BASE_RATE);
        (fId, ) = _createMarket(address(ref), address(base), address(riskPremiumOracle), Types.RateConvention.Cumulative);
    }

    function test_updateMarketRateIndex_checkpointsCometAtThePreviewedIndex() public {
        bytes32 fId = _market();
        assertEq(comet.accrueCalls(), 1, "createMarket pokes the reference");

        vm.warp(IDX_SETUP_TIME + 6 hours);
        (uint256 previewed, ) = ref.getCumulativeIndex();
        uint256 recorded = swapCore.updateMarketRateIndex(fId);

        assertEq(comet.accrueCalls(), 2, "update checkpoints Comet");
        assertEq(comet.totalsBasic().lastAccrualTime, uint40(IDX_SETUP_TIME + 6 hours), "checkpoint stamped now");
        assertEq(recorded, previewed, "recorded index equals the un-poked projection");
    }

    function test_updateMarketRateIndex_respectsPokeSpacing() public {
        bytes32 fId = _market();
        uint256 spacing = admin.pokeMinSpacingSec();

        vm.warp(IDX_SETUP_TIME + spacing - 1);
        swapCore.updateMarketRateIndex(fId);
        assertEq(comet.accrueCalls(), 1, "inside the window: no checkpoint");

        vm.warp(IDX_SETUP_TIME + spacing);
        swapCore.updateMarketRateIndex(fId);
        assertEq(comet.accrueCalls(), 2, "window elapsed: checkpoint");
    }

    function test_updateMarketRateIndex_survivesFailingAccrual() public {
        bytes32 fId = _market();
        comet.setAccrueReverts(true);

        vm.warp(IDX_SETUP_TIME + 6 hours);
        (uint256 previewed, ) = ref.getCumulativeIndex();
        uint256 recorded = swapCore.updateMarketRateIndex(fId);

        assertEq(recorded, previewed, "index still updates off the projection");
        assertEq(comet.totalsBasic().lastAccrualTime, uint40(IDX_SETUP_TIME), "no checkpoint");
    }
}
