// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { CumulativeIndexSupplyMorpho } from "../../contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexSupplyMorpho.sol";
import { Market, MarketParams } from "../../contracts/v1.1/oracles/cumulativeIndex/AbstractCumulativeIndexMorpho.sol";
import { ICumulativeRateOracle, IPokeable } from "../../contracts/interfaces/External.sol";
import { IndexBaseRateV1 } from "../../contracts/oracles/BaseRateAverageIndex/IndexBaseRateV1.sol";
import { IBaseRateMinimum } from "../../contracts/oracles/BaseRateAverageIndex/IBaseRateMinimum.sol";
import { RateIndexLib } from "../../contracts/lib/RateIndexLib.sol";
import { Types } from "../../contracts/interfaces/Types.sol";
import { PokeMarketFixture, MockPokeableOracle } from "../PokeOnRateIndexUpdate.t.sol";

contract MorphoRateIndexHarness {
    using RateIndexLib for RateIndexLib.RateIndex;
    RateIndexLib.RateIndex internal rateIndex;
    function initialize(address o, Types.RateConvention c) external { rateIndex.initialize(o, c); }
    function update(address o) external returns (uint256) { return rateIndex.update(o); }
}

/// @notice Morpho mock typed against the adapter's own structs.
contract RatchetMockMorpho {
    mapping(bytes32 => Market) internal _markets;
    mapping(bytes32 => MarketParams) internal _params;
    bool public reverts;

    function setMarket(bytes32 id, Market memory m) external {
        _markets[id] = m;
    }

    function setMarketParams(bytes32 id, MarketParams memory p) external {
        _params[id] = p;
    }

    function setReverts(bool v) external {
        reverts = v;
    }

    function market(bytes32 id) external view returns (Market memory) {
        require(!reverts, "morpho down");
        return _markets[id];
    }

    function idToMarketParams(bytes32 id) external view returns (MarketParams memory) {
        require(!reverts, "morpho down");
        return _params[id];
    }
}

contract RevertingIrm {
    function borrowRateView(MarketParams memory, Market memory) external pure returns (uint256) {
        revert("IRM down");
    }
}

/// @notice Ratchet semantics and the `IPokeable` read-invariance contract.
/// @dev The read-invariance tests are the load-bearing ones: SwapCore reads oracles from
///      views that cannot poke and pokes from permissionless paths, so any value step at
///      poke would let someone mark against the un-poked quote and settle against the
///      post-poke one. Equality must be strict — "within a wei" is not the contract.
contract MorphoSupplyRatchetTest is Test {
    RatchetMockMorpho internal morpho;
    CumulativeIndexSupplyMorpho internal oracle;

    bytes32 internal constant MARKET_ID = bytes32(uint256(1));
    uint256 internal constant MIN_ASSETS = 1;
    uint256 internal constant MIN_SHARES = 1e6;

    // A market with no IRM never projects, so the share ratio is exactly what we write.
    uint128 internal constant SUPPLY_ASSETS = 1_000_000e6;
    uint128 internal constant SUPPLY_SHARES = 1_000_000e12;

    /// @dev Fixed anchor so the multi-warp tests below are reproducible and the base-rate
    ///      ring can be seeded at `block.timestamp - twarWindowSec` without underflowing.
    uint256 internal constant SETUP_TIME = 1_700_000_000;

    function setUp() public {
        vm.warp(SETUP_TIME);
        morpho = new RatchetMockMorpho();
        _setSupply(SUPPLY_ASSETS, SUPPLY_SHARES);
        oracle = new CumulativeIndexSupplyMorpho(address(morpho), MARKET_ID, MIN_ASSETS, MIN_SHARES, "supply");
    }

    function _setSupply(uint128 assets, uint128 shares) internal {
        morpho.setMarket(MARKET_ID, Market({
            totalSupplyAssets: assets,
            totalSupplyShares: shares,
            totalBorrowAssets: 0, // no borrows → projection branch never runs
            totalBorrowShares: 0,
            lastUpdate: uint128(block.timestamp),
            fee: 0
        }));
        morpho.setMarketParams(MARKET_ID, MarketParams({
            loanToken: address(0xCAFE),
            collateralToken: address(0xBEEF),
            oracle: address(0xFADE),
            irm: address(0),
            lltv: 0.8e18
        }));
    }

    /// @dev Grows the supply side by `bps` basis points — interest accruing to suppliers.
    function _accrue(uint256 bps) internal {
        (uint256 assets, uint128 shares) = _supplySide();
        _setSupply(uint128(assets + (assets * bps) / 10_000), shares);
    }

    /// @dev Parts-per-million accrual, for the base-rate windows below: at a realistic ~4.2%
    ///      supply APR one hour is ~4.8 ppm, which basis points cannot express. Rate level
    ///      matters there because `getRateByTenor` applies a convex tenor bump — at the
    ///      absurd APRs a bps-per-hour accrual implies, that bump distorts any comparison
    ///      between two quoted rates.
    function _accruePpm(uint256 ppm) internal {
        (uint256 assets, uint128 shares) = _supplySide();
        _setSupply(uint128(assets + (assets * ppm) / 1_000_000), shares);
    }

    /// @dev Socializes a loss: supply assets fall, shares stay outstanding.
    function _writeDown(uint256 bps) internal {
        (uint256 assets, uint128 shares) = _supplySide();
        _setSupply(uint128(assets - (assets * bps) / 10_000), shares);
    }

    function _supplySide() internal view returns (uint256 assets, uint128 shares) {
        Market memory m = morpho.market(MARKET_ID);
        return (uint256(m.totalSupplyAssets), m.totalSupplyShares);
    }

    function _read() internal view returns (uint256 index, bool ok) {
        return oracle.getCumulativeIndex();
    }

    /// @dev The whole invariant in one helper: a poke must not move the reported reading.
    function _assertPokeIsValueNeutral(string memory label) internal {
        (uint256 before_, bool okBefore) = _read();
        oracle.poke();
        (uint256 after_, bool okAfter) = _read();
        assertEq(after_, before_, string.concat(label, ": poke moved the index"));
        assertEq(okAfter, okBefore, string.concat(label, ": poke moved isValid"));
    }

    // ============ IPokeable advertisement ============

    function test_advertisesPokeable() public view {
        assertTrue(oracle.supportsInterface(type(IPokeable).interfaceId), "must advertise IPokeable");
    }

    /// @dev `tasks/deployIndexBaseRateV1.ts` hardcodes this id as IPOKEABLE_INTERFACE_ID to
    ///      reject a reused pre-ratchet adapter. Adding a method to IPokeable would shift it and
    ///      make the deploy task silently reject every adapter, so pin it on this side.
    function test_pokeableInterfaceIdMatchesDeployTaskConstant() public pure {
        assertEq(bytes4(type(IPokeable).interfaceId), bytes4(0x18178358), "IPokeable id drifted");
    }

    // ============ Read-invariance ============

    function test_readInvariance_unseededSeedingPoke() public {
        assertEq(oracle.refRatio(), 0, "starts unseeded");
        _assertPokeIsValueNeutral("seeding poke");
        assertGt(oracle.refRatio(), 0, "seeded after poke");
    }

    function test_readInvariance_growth() public {
        oracle.poke();
        _accrue(37);
        _assertPokeIsValueNeutral("growth poke");
    }

    function test_readInvariance_materialDrawdown() public {
        oracle.poke();
        _accrue(10);
        _writeDown(200);
        _assertPokeIsValueNeutral("drawdown poke");
    }

    function test_readInvariance_subToleranceDip() public {
        oracle.poke();
        // One raw asset unit below the anchor — far under REBASE_TOLERANCE_WAD.
        (uint256 assets, uint128 shares) = _supplySide();
        _setSupply(uint128(assets - 1), shares);
        _assertPokeIsValueNeutral("sub-tolerance poke");
    }

    function test_readInvariance_flat() public {
        oracle.poke();
        _assertPokeIsValueNeutral("no-op poke");
    }

    function test_readInvariance_invalidRead() public {
        oracle.poke();
        morpho.setReverts(true);
        (uint256 index, bool ok) = _read();
        assertEq(index, 0);
        assertFalse(ok);
        _assertPokeIsValueNeutral("invalid read poke");
    }

    /// @dev Fuzzes the three state dimensions the invariant spans: where the anchor sits,
    ///      how much has accrued since, and which branch the live ratio lands in.
    function testFuzz_readInvariance(uint128 seedAssets, uint128 delta, bool grow) public {
        seedAssets = uint128(bound(seedAssets, 1e6, type(uint96).max));
        _setSupply(seedAssets, SUPPLY_SHARES);
        oracle.poke();

        uint256 moved = grow
            ? uint256(seedAssets) + bound(delta, 0, type(uint96).max)
            : uint256(seedAssets) - bound(delta, 0, seedAssets - 1);
        _setSupply(uint128(moved), SUPPLY_SHARES);

        _assertPokeIsValueNeutral("fuzz");
    }

    /// @dev A poke landing between two reads in the SAME transaction is the exact shape of
    ///      the mark-then-settle straddle the invariant exists to prevent.
    function testFuzz_readInvariance_intraTransaction(uint128 moveTo) public {
        oracle.poke();
        moveTo = uint128(bound(moveTo, 1e6, type(uint96).max));

        (uint256 first, bool okFirst) = _read();
        _setSupply(moveTo, SUPPLY_SHARES);
        (uint256 preMark, bool okPre) = _read();
        oracle.poke();
        (uint256 postMark, bool okPost) = _read();

        assertEq(postMark, preMark, "settle value must equal mark value across the poke");
        assertEq(okPost, okPre, "validity must not step at the poke");
        assertTrue(first > 0 && okFirst, "sanity: pre-move read was live");
    }

    // ============ Ratchet semantics ============

    function test_badDebt_indexHoldsOnceThenResumes() public {
        oracle.poke();
        (uint256 start, ) = _read();

        _accrue(10); // interest
        oracle.poke();
        (uint256 grown, ) = _read();
        assertGt(grown, start, "interest recorded before the loss");

        _writeDown(200); // 2% socialized loss
        oracle.poke();
        (uint256 afterLoss, ) = _read();
        assertEq(afterLoss, grown, "loss must not move the index down");

        _accrue(10); // interest resumes on the post-loss base
        (uint256 resumed, ) = _read();
        assertGt(resumed, grown, "accrual resumes immediately, not after recovering the peak");
    }

    /// @dev Without the ratchet a 2% write-down freezes the reading until the raw ratio
    ///      climbs back past its old peak. Positive control: the raw ratio is still below
    ///      where it was, so the index is genuinely running off a re-anchored base rather
    ///      than off a recovered ratio.
    function test_badDebt_resumesWhileRawRatioStillBelowPeak() public {
        oracle.poke();
        _accrue(10);
        oracle.poke();
        (uint256 peakIndex, ) = _read();
        (uint256 peakRatio, ) = oracle.liveShareRatio();

        _writeDown(200);
        oracle.poke();
        _accrue(10);

        (uint256 ratioNow, ) = oracle.liveShareRatio();
        (uint256 indexNow, ) = _read();

        assertLt(ratioNow, peakRatio, "control: raw ratio has NOT recovered its peak");
        assertGt(indexNow, peakIndex, "index nevertheless advanced past the pre-loss level");
    }

    function test_badDebt_lossIsExcludedNotDeferred() public {
        oracle.poke();
        (uint256 start, ) = _read();
        (uint256 startRatio, ) = oracle.liveShareRatio();

        _writeDown(200);
        oracle.poke();
        _setSupply(SUPPLY_ASSETS, SUPPLY_SHARES); // restore the raw ratio exactly

        (uint256 ratio, ) = oracle.liveShareRatio();
        (uint256 index, ) = _read();

        assertEq(ratio, startRatio, "control: raw ratio is exactly back where it started");
        assertGt(index, start, "the recovery is recorded as growth, not as repaying the loss");
    }

    function test_subToleranceDip_doesNotMoveAnchor() public {
        oracle.poke();
        uint256 anchor = oracle.refRatio();

        for (uint256 i; i < 5; ++i) {
            (uint256 assets, uint128 shares) = _supplySide();
            _setSupply(uint128(assets - 1), shares);
            oracle.poke();
        }

        assertEq(oracle.refRatio(), anchor, "rounding-scale dips must not walk the anchor down");
    }

    function test_materialDrop_movesAnchor() public {
        oracle.poke();
        uint256 anchor = oracle.refRatio();
        _writeDown(200);
        oracle.poke();
        assertLt(oracle.refRatio(), anchor, "material loss re-anchors");
    }

    function test_unpoked_holdsFlatNeverBelowCheckpoint() public {
        oracle.poke();
        _accrue(10);
        oracle.poke();
        (uint256 committed, ) = _read();

        _writeDown(500); // large loss, no poke
        (uint256 index, bool ok) = _read();

        assertTrue(ok, "still a live reading");
        assertEq(index, committed, "un-poked read holds the checkpoint: flat, never below");
    }

    function test_monotone_acrossMixedSequence() public {
        oracle.poke();
        (uint256 prev, ) = _read();

        uint256[10] memory moves = [uint256(30), 200, 10, 400, 5, 50, 900, 20, 15, 120];
        for (uint256 i; i < moves.length; ++i) {
            if (i % 3 == 1) _writeDown(moves[i]);
            else _accrue(moves[i]);
            oracle.poke();
            (uint256 index, bool ok) = _read();
            assertTrue(ok, "reading stays valid");
            assertGe(index, prev, "index must never decrease");
            prev = index;
        }
    }

    // ============ Fail-closed paths are unchanged ============

    function test_belowExposureFloor_failsClosedAndLeavesStateUntouched() public {
        oracle.poke();
        uint256 committed = oracle.committedIndex();
        uint256 anchor = oracle.refRatio();

        _setSupply(0, SUPPLY_SHARES); // assets < minAssets
        (uint256 index, bool ok) = _read();
        assertEq(index, 0);
        assertFalse(ok, "below-floor side is an epoch boundary, not data");

        oracle.poke();
        assertEq(oracle.committedIndex(), committed, "checkpoint untouched");
        assertEq(oracle.refRatio(), anchor, "anchor untouched");
    }

    function test_failedProjection_failsClosedAndLeavesStateUntouched() public {
        oracle.poke();
        uint256 committed = oracle.committedIndex();
        uint256 anchor = oracle.refRatio();

        RevertingIrm irm = new RevertingIrm();
        morpho.setMarket(MARKET_ID, Market({
            totalSupplyAssets: SUPPLY_ASSETS,
            totalSupplyShares: SUPPLY_SHARES,
            totalBorrowAssets: 500_000e6,
            totalBorrowShares: 500_000e12,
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
        vm.warp(vm.getBlockTimestamp() + 1 hours);

        (uint256 index, bool ok) = _read();
        assertEq(index, 0);
        assertFalse(ok, "unknowable projection must not report a stale ratio");

        oracle.poke();
        assertEq(oracle.committedIndex(), committed, "checkpoint untouched");
        assertEq(oracle.refRatio(), anchor, "anchor untouched");
    }

    function test_poke_neverReverts() public {
        morpho.setReverts(true);
        oracle.poke(); // unreadable market
        morpho.setReverts(false);

        _setSupply(0, SUPPLY_SHARES);
        oracle.poke(); // below floor

        morpho.setMarket(MARKET_ID, Market(0, 0, 0, 0, 0, 0));
        oracle.poke(); // non-existent market
    }

    // ============ Base-rate leg (IndexBaseRateV1 over the same adapter) ============
    //
    // A Morpho supply stack points BOTH legs at this adapter: the reference (settlement)
    // slot reads it directly, and the base-rate slot reads it through IndexBaseRateV1's
    // TWAR. That oracle carries its own rollback guard — a live index more than
    // ROLLBACK_TOLERANCE_WAD below its running high-water invalidates the quote, and with a
    // 1e-6 tolerance a 2% write-down keeps the fixed leg dark until the raw ratio recovers.
    // The ratchet removes the decrease the guard fires on, so both legs stay live.

    uint256 internal constant W = 12 hours;

    function _deployBaseRate(CumulativeIndexSupplyMorpho src) internal returns (IndexBaseRateV1) {
        (uint256 idx, bool ok) = src.getCumulativeIndex();
        assertTrue(ok, "source must be readable to seed the ring");
        return new IndexBaseRateV1(
            ICumulativeRateOracle(address(src)),
            IBaseRateMinimum(address(0)),
            W,
            W,
            uint64(block.timestamp - W),
            uint192(idx),
            "morpho supply twar"
        );
    }

    /// @dev One full TWAR window: accrue `bps`, ratchet the adapter, advance the ring.
    ///      `IndexBaseRateV1.poke()` reverts TooEarly inside `minSpacingSec`, so the ring is
    ///      advanced exactly once per window; uniform window length keeps the quoted rates
    ///      comparable across windows.
    function _window(IndexBaseRateV1 baseRate, uint256 ppm, bool pokeSource) internal {
        vm.warp(vm.getBlockTimestamp() + W);
        _accruePpm(ppm);
        if (pokeSource) oracle.poke();
        baseRate.poke();
    }

    function test_baseRate_keepsQuotingThroughWriteDown() public {
        oracle.poke(); // seed, as createMarket would
        IndexBaseRateV1 baseRate = _deployBaseRate(oracle);
        _window(baseRate, 58, true);

        (int256 preRate, bool preOk) = baseRate.getRateByTenor(30 days);
        assertTrue(preOk, "control: base rate quoting before the loss");
        assertGt(preRate, int256(0), "control: positive pre-loss rate");

        // 2% socialized loss mid-window. The read path re-checks the live index against the
        // ring high-water on every call, so no ring advance is needed to expose the guard.
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _writeDown(200);
        oracle.poke(); // adapter absorbs the loss

        (, bool ok) = baseRate.getRateByTenor(30 days);
        assertTrue(ok, "base rate must keep quoting through a write-down");
    }

    /// @dev Positive control for the test above: the same write-down against an UNRATCHETED
    ///      source (never poked, so it reports the raw share ratio) trips the rollback guard
    ///      and takes the fixed leg dark. Without this, the assertion above could pass for the
    ///      wrong reason — e.g. because the guard never engages in this harness at all.
    function test_baseRate_unratchetedSourceGoesDarkOnWriteDown() public {
        IndexBaseRateV1 baseRate = _deployBaseRate(oracle); // oracle deliberately never poked
        _window(baseRate, 58, false);

        (, bool preOk) = baseRate.getRateByTenor(30 days);
        assertTrue(preOk, "control: quoting before the loss");

        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _writeDown(200);

        (, bool ok) = baseRate.getRateByTenor(30 days);
        assertFalse(ok, "control: raw share ratio trips the rollback guard and stops quoting");
        assertEq(oracle.refRatio(), 0, "control: source really was unratcheted");
    }

    /// @dev One TWAR window at production poke cadence: the adapter is ratcheted every hour
    ///      (`Admin.pokeMinSpacingSec` defaults to 3600s, and every buy/supply/settle pokes),
    ///      while the ring advances once per window. `lossAtHour == type(uint256).max` means
    ///      a clean window.
    function _windowHourly(
        IndexBaseRateV1 baseRate,
        uint256 ppmPerHour,
        uint256 lossAtHour,
        uint256 lossBps
    ) internal {
        // `vm.getBlockTimestamp()`, not `block.timestamp + delta`: the opcode read is
        // loop-invariant to the optimizer and hoists, so every warp would land on the same
        // second. An external cheatcode call is never CSE'd.
        for (uint256 h; h < W / 1 hours; ++h) {
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            _accruePpm(ppmPerHour);
            if (h == lossAtHour) _writeDown(lossBps);
            oracle.poke();
        }
        baseRate.poke();
    }

    /// @dev The ratchet's cost to the fixed leg is the interest inside the ONE poke interval
    ///      that contains the write-down. At hourly cadence against a 12h window that is
    ///      ~1/12 of the window, so the quoted rate dips ~8% for a single window and then
    ///      recovers — versus going dark for months without the ratchet.
    function test_baseRate_productionCadence_dipIsBoundedByPokeInterval() public {
        oracle.poke();
        IndexBaseRateV1 baseRate = _deployBaseRate(oracle);

        _windowHourly(baseRate, 5, type(uint256).max, 0);
        (int256 healthy, bool okHealthy) = baseRate.getRateByTenor(30 days);
        assertTrue(okHealthy && healthy > 0, "control: healthy window quotes a positive rate");

        _windowHourly(baseRate, 5, 6, 200); // 2% loss in hour 6 of 12
        (int256 dipped, bool okDipped) = baseRate.getRateByTenor(30 days);
        assertTrue(okDipped, "still quoting during the loss window");
        assertLt(dipped, healthy, "the absorbed interval is missing from the window");
        // Exactly one of the window's twelve hourly intervals was absorbed, so the quoted
        // rate reads 11/12 of healthy — measured 4.388% -> 4.022%, a ~37bp one-window dip.
        assertApproxEqRel(dipped, (healthy * 11) / 12, 0.01e18, "exactly one interval lost, no more");

        _windowHourly(baseRate, 5, type(uint256).max, 0);
        (int256 recovered, bool okRecovered) = baseRate.getRateByTenor(30 days);
        assertTrue(okRecovered, "quoting through the whole sequence");
        assertApproxEqRel(recovered, healthy, 0.05e18, "rate returns to its pre-loss level");
    }

    /// @dev Worst case for cadence: if the adapter is only poked once per TWAR window, the
    ///      whole window's growth nets against the loss and that window quotes 0%. This pins
    ///      the relationship the operator is choosing when setting `pokeMinSpacingSec` —
    ///      the dip scales with poke interval / TWAR window, so the two must not converge.
    function test_baseRate_coarseCadence_zeroesTheWholeWindow() public {
        oracle.poke();
        IndexBaseRateV1 baseRate = _deployBaseRate(oracle);

        _window(baseRate, 58, true);
        (int256 healthy, ) = baseRate.getRateByTenor(30 days);
        assertGt(healthy, int256(0), "control: healthy window is positive");

        vm.warp(vm.getBlockTimestamp() + W);
        _accruePpm(58);
        _writeDown(200);
        oracle.poke(); // single poke for the whole window
        baseRate.poke();

        (int256 dipped, bool ok) = baseRate.getRateByTenor(30 days);
        assertTrue(ok, "still quoting: the leg never goes dark");
        assertEq(dipped, int256(0), "a window with one poke loses all of its growth");

        _window(baseRate, 58, true);
        (int256 recovered, ) = baseRate.getRateByTenor(30 days);
        assertApproxEqRel(recovered, healthy, 0.05e18, "still a one-window effect");
    }

    /// @dev A collapsed ratio must never become the anchor: dividing by it on the next
    ///      growth read would revert, bricking every settlement-critical path.
    function test_zeroRatio_neverBecomesAnchor() public {
        oracle.poke();
        uint256 anchor = oracle.refRatio();

        // Above the exposure floor, but assets are dust against the share count, so the
        // quotient truncates to zero.
        _setSupply(1, type(uint128).max);
        (uint256 ratio, bool ratioOk) = oracle.liveShareRatio();
        assertEq(ratio, 0, "control: raw ratio truncates to zero");
        assertTrue(ratioOk, "control: still an above-floor live reading");

        oracle.poke();
        assertEq(oracle.refRatio(), anchor, "zero ratio must not be adopted as the anchor");

        // And the adapter still reads, rather than reverting on a zero divisor.
        (uint256 index, bool ok) = _read();
        assertTrue(ok);
        assertEq(index, oracle.committedIndex());
    }
    // ============ Review: uncommitted growth discarded by a later write-down ============

    /// @dev P2 repro. Between source pokes the adapter reports growth it has NOT committed.
    ///      A write-down nets that uncommitted growth away, so the reported index falls back
    ///      to the checkpoint — a real decrease, visible to any consumer that recorded the
    ///      higher live value without checkpointing the source first.
    function test_review_uncommittedGrowthIsDiscardedByWriteDown() public {
        oracle.poke();
        (uint256 committed, ) = _read();

        // Interest accrues; NO source poke. The read moves, the checkpoint does not.
        _accruePpm(5);
        (uint256 live, ) = _read();
        assertGt(live, committed, "live read shows uncommitted growth");

        // Write-down nets the uncommitted growth away.
        _writeDown(200);
        oracle.poke();
        (uint256 after_, ) = _read();

        assertEq(after_, committed, "reported index falls back to the checkpoint");
        assertLt(after_, live, "so the adapter's output DID decrease vs the earlier live read");
    }

    /// @dev The same sequence through RateIndexLib: if update() records the uncommitted value
    ///      before the source is checkpointed, the high-water clamp still engages.
    function test_review_rateIndexClampStillReachable() public {
        oracle.poke();
        MorphoRateIndexHarness harness = new MorphoRateIndexHarness();
        harness.initialize(address(oracle), Types.RateConvention.Cumulative);

        _accruePpm(5);
        uint256 recorded = harness.update(address(oracle)); // records uncommitted growth

        _writeDown(200);
        oracle.poke();

        vm.warp(vm.getBlockTimestamp() + 1 minutes);
        uint256 afterLoss = harness.update(address(oracle));
        assertEq(afterLoss, recorded, "clamped to the recorded high-water, not free of the clamp");
    }

    /// @dev P1 repro. Once the adapter absorbs a loss its index is permanently offset from
    ///      the raw share ratio by the cumulative loss factor. A ring seeded from a RAW
    ///      historical reconstruction against a REUSED adapter therefore starts on the wrong
    ///      scale, and the gap reads as growth inside the new TWAR window.
    function test_review_ratchetedScaleDivergesFromRawAfterLoss() public {
        oracle.poke();
        _writeDown(200);
        oracle.poke(); // loss absorbed, adapter re-anchored

        (uint256 index, ) = _read();
        (uint256 raw, ) = oracle.liveShareRatio();

        assertGt(index, raw, "ratcheted index sits permanently above the raw ratio");
        // ~2% of invented growth if a raw value is used to seed a ring against this adapter.
        assertApproxEqRel(index, (raw * 10_000) / 9_800, 0.001e18, "offset is the loss factor");
    }
}

/// @notice SwapCore-level: every path that records the reference index must checkpoint this
///         source first. Otherwise a write-down after the record leaves the shared index
///         clamped above the source's ratchet, freezing floating accrual for every market on it.
contract MorphoSupplyRecordingPathTest is PokeMarketFixture {
    bytes32 internal constant MARKET_ID = bytes32(uint256(1));
    uint128 internal constant SUPPLY_SHARES = 1_000_000e12;

    RatchetMockMorpho internal morpho;
    CumulativeIndexSupplyMorpho internal source;
    bytes32 internal fId;

    function setUp() public override {
        super.setUp();
        morpho = new RatchetMockMorpho();
        morpho.setMarketParams(MARKET_ID, MarketParams({
            loanToken: address(0xCAFE),
            collateralToken: address(0xBEEF),
            oracle: address(0xFADE),
            irm: address(0),
            lltv: 0.8e18
        }));
        _setSupplyAssets(1_000_000e6);
        source = new CumulativeIndexSupplyMorpho(address(morpho), MARKET_ID, 1, 1e6, "supply");

        MockPokeableOracle base = new MockPokeableOracle();
        base.setValue(DEFAULT_BASE_RATE);
        (fId,) = _createMarket(address(source), address(base), address(riskPremiumOracle), Types.RateConvention.Cumulative);
    }

    /// @dev No borrows and no IRM, so the share ratio is exactly what we write.
    function _setSupplyAssets(uint256 assets) internal {
        morpho.setMarket(MARKET_ID, Market({
            totalSupplyAssets: uint128(assets),
            totalSupplyShares: SUPPLY_SHARES,
            totalBorrowAssets: 0,
            totalBorrowShares: 0,
            lastUpdate: uint128(block.timestamp),
            fee: 0
        }));
    }

    function _supplyAssets() internal view returns (uint256) {
        return morpho.market(MARKET_ID).totalSupplyAssets;
    }

    function test_getFreshSwapNetAmount_checkpointsSourceBeforeRecording() public {
        _supplyCollateral(lp1, fId, 100_000e6);
        bytes32 swapId = _buySwap(buyer1, fId, 10_000e6);

        // Past the poke spacing, with interest the source has not committed.
        vm.warp(block.timestamp + 2 hours);
        _setSupplyAssets((_supplyAssets() * 1_000_100) / 1_000_000);
        (uint256 live, ) = source.getCumulativeIndex();
        assertGt(live, source.committedIndex(), "live read carries uncommitted growth");

        swapCore.getFreshSwapNetAmount(swapId);
        (uint256 recorded, , , ) = swapCore.getOracleIndexData(address(source));
        assertEq(recorded, live, "records the live value");
        assertEq(source.committedIndex(), recorded, "and the source committed it first");

        // Inside the spacing window, so this update records without a poke.
        _setSupplyAssets((_supplyAssets() * 98) / 100);
        vm.warp(block.timestamp + 1 minutes);
        swapCore.updateMarketRateIndex(fId);
        (uint256 refAfter, , , ) = swapCore.getOracleIndexData(address(source));
        (uint256 srcAfter, ) = source.getCumulativeIndex();
        assertEq(refAfter, srcAfter, "reference index follows the source ratchet, not a stale high-water");
    }
}
