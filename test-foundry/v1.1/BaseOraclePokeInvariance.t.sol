// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import { IndexBaseRateV1, RawIndexBaseRateV1 } from "../../contracts/oracles/BaseRateAverageIndex/IndexBaseRateV1.sol";
import { IBaseRateMinimum } from "../../contracts/oracles/BaseRateAverageIndex/IBaseRateMinimum.sol";
import { MorphoBaseRateV1, IMorphoBlue, IAdaptiveCurveIrm } from "../../contracts/v1.1/oracles/BaseRateAverageIndex/MorphoBaseRateV1.sol";
import { RawMorphoBaseRateV1 } from "../../contracts/v1.1/oracles/BaseRateAverageIndex/RawMorphoBaseRateV1.sol";
import { MockMorpho as MorphoBlueMock, MockAdaptiveCurveIrm } from "./MorphoBaseRateV1.t.sol";
import { MockCumulativeOnlyOracle } from "../mocks/MockCumulativeOnlyOracle.sol";
import { ICumulativeRateOracle, ITenorRateOracle, IPokeable } from "../../contracts/interfaces/External.sol";
import "../../contracts/v1.1/adapters/KairosBuyerAdapter.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../mocks/v1.1/MockVaultV2.sol";

interface IRingCount {
    function count() external view returns (uint8);
}

/// @title BaseOraclePokeInvariance
/// @notice Conformance test for IPokeable's read-invariance contract (interfaces/External.sol)
///         on the base-rate slot: a poke must not change the value of a valid read nor
///         invalidate one. The NAV views (and the vault adapters' `realAssets()` on top of them)
///         cannot poke while updateMarketRateIndex is permissionless, so a base feed whose quote
///         stepped at poke would let anyone mark against the un-poked quote and settle against
///         the post-poke one. Every first-party ring oracle passes because the ring holds only
///         history and the current value is read live from the source; the bracket scan keeps the
///         oldest stored observation after the target as the right anchor, so an observation a
///         poke writes now only becomes the anchor when none existed, where the read already used
///         the identical live fallback.
///
///         Pins the PRECONDITION in SwapCore.createMarket and the admission WARNING on
///         KairosBuyerAdapter and KairosMarketAdapter. Any new base feed must pass this suite
///         before it is admitted to an adapter-backed market.
///
///         Positive controls in every test: the underlying move changes the quote (and, at the
///         adapter level, NAV) with no poke, and the poke actually advances the ring. `_quote`
///         asserts the validity flag on every read, so a flag flip across a poke fails the same
///         way a value step does.
contract BaseOraclePokeInvarianceTest is BaseTest {
    uint256 internal constant SETUP_TIME = 1_700_000_000;
    uint256 internal constant Y = 365 days;
    uint256 internal constant W = 24 hours;      // TWAR window
    uint256 internal constant SPACING = 4 hours; // 7 * spacing must span W
    uint256 internal constant RAY = 1e27;
    uint256 internal constant TENOR = 1 days;
    uint256 internal constant NOTIONAL = 100_000e6;
    bytes32 internal constant MORPHO_ID = bytes32(uint256(0x9103));

    // Aave-style ring over a live projecting source (the production base-rate topology).
    MockCumulativeOnlyOracle internal src;
    IndexBaseRateV1 internal fixedBase;
    RawIndexBaseRateV1 internal floatBase;

    // Morpho ring: live projecting source plus the IRM target projected to the current block.
    MockCumulativeOnlyOracle internal msrc;
    MorphoBlueMock internal morpho;
    MockAdaptiveCurveIrm internal irm;
    MorphoBaseRateV1 internal morphoBase;
    RawMorphoBaseRateV1 internal morphoRaw;

    MockOracle internal ref;
    MockOracle internal rp;
    bytes32 internal mkt;

    MockVaultV2 internal vault;
    KairosBuyerAdapter internal buyerAdapter;
    KairosMarketAdapter internal lpAdapter;
    address internal vaultOwner;
    address internal allocator;
    address internal stranger;

    function setUp() public override {
        vm.warp(SETUP_TIME);
        super.setUp();

        vaultOwner = makeAddr("pokeVaultOwner");
        allocator = makeAddr("pokeAllocator");
        stranger = makeAddr("pokeStranger");

        // Seed both rings so the trailing-window realized rate reads ~5% from block 0.
        uint192 seed = uint192(RAY - (RAY * 5 * W) / (100 * Y));

        src = new MockCumulativeOnlyOracle(); // RAY now, 5%/yr projection
        fixedBase = new IndexBaseRateV1(
            ICumulativeRateOracle(address(src)),
            IBaseRateMinimum(address(0)),
            W,
            SPACING,
            uint64(SETUP_TIME - W),
            seed,
            "index"
        );
        floatBase = new RawIndexBaseRateV1(fixedBase);

        msrc = new MockCumulativeOnlyOracle();
        msrc.setMarketId(MORPHO_ID);
        irm = new MockAdaptiveCurveIrm();
        irm.setRate(MORPHO_ID, int256(5e16) / int256(Y));
        morpho = new MorphoBlueMock();
        morpho.setDefaultIrm(address(irm));
        IMorphoBlue.Market memory m;
        m.totalSupplyAssets = 1_000_000e18;
        m.totalBorrowAssets = 900_000e18; // at target utilization: projection is an identity
        m.lastUpdate = uint128(SETUP_TIME);
        morpho.setMarket(MORPHO_ID, m);
        morphoBase = new MorphoBaseRateV1(
            ICumulativeRateOracle(address(msrc)),
            address(morpho),
            IAdaptiveCurveIrm(address(irm)),
            MORPHO_ID,
            W,
            SPACING,
            uint64(SETUP_TIME - W),
            seed,
            "morpho"
        );
        morphoRaw = new RawMorphoBaseRateV1(morphoBase);

        // Early-exit market on the Aave-style pair, so the buyer closeout leg reads the base slot.
        ref = new MockOracle();
        ref.setValue(0.05e18);
        rp = new MockOracle();
        rp.setValue(0.001e18);
        (mkt,) = swapCore.createMarket(
            address(ref),
            address(fixedBase),
            address(floatBase),
            address(token),
            2e18,
            uint32(TENOR),
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            0.01e18,
            0.02e18,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(rp),
            address(rp),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );
        _supplyCollateral(lp1, mkt, 5_000_000e6);
        // Season the seed so the buy prices at the seasoned utilization fee; unseasoned, the max
        // kink fee makes the entry closeout consume all collateral and NAV pins at the bounty.
        _advanceTime(1 hours + 1);
        vm.roll(vm.getBlockNumber() + 1);

        vault = new MockVaultV2(vaultOwner, address(token));
        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vault.setTrackAllocations(true);
        vm.stopPrank();
        buyerAdapter = new KairosBuyerAdapter(address(vault), address(swapCore), address(token), 50, mkt);
        lpAdapter = new KairosMarketAdapter(address(vault), address(swapCore), address(token), mkt);
        vm.startPrank(vaultOwner);
        vault.addAdapter(address(buyerAdapter));
        vault.addAdapter(address(lpAdapter));
        vm.stopPrank();
        token.mint(address(vault), 2_000_000e6);

        vm.startPrank(allocator);
        vault.allocate(address(lpAdapter), abi.encode(mkt, uint256(0)), 100_000e6);
        vault.buySwap(address(buyerAdapter), mkt, NOTIONAL, NOTIONAL / 5);
        vm.stopPrank();
    }

    // ── Helpers ──────────────────────────────────────────────────────────────

    /// @dev Within the ring's liveness window every read, before and after a poke, must report
    ///      valid: a poke may restore an invalid read but never invalidate a valid one.
    function _quote(ITenorRateOracle o) internal view returns (int256 r) {
        bool ok;
        (r, ok) = o.getRateByTenor(TENOR);
        assertTrue(ok, "quote valid");
    }

    function _live(MockCumulativeOnlyOracle s) internal view returns (uint256 idx) {
        (idx,) = s.getCumulativeIndex();
    }

    /// @dev Jumps the source index by `bps` at the current block and asserts the quote moved
    ///      with no poke.
    function _jumpSource(MockCumulativeOnlyOracle s, ITenorRateOracle o, uint256 bps) internal {
        int256 q0 = _quote(o);
        s.setCumulativeIndex((_live(s) * (10_000 + bps)) / 10_000);
        assertTrue(_quote(o) != q0, "control: the moved source changes the quote with no poke");
    }

    /// @dev The conformance check for a compounded/raw pair sharing one ring: read both, poke once
    ///      through `pokeTarget` (parent or forwarding twin), assert the ring advanced, read both.
    function _assertPairPokeInvariant(ITenorRateOracle a, ITenorRateOracle b, address pokeTarget, address ring)
        internal
    {
        int256 preA = _quote(a);
        int256 preB = _quote(b);
        uint8 c = IRingCount(ring).count();
        vm.prank(stranger);
        IPokeable(pokeTarget).poke();
        assertEq(uint256(IRingCount(ring).count()), uint256(c) + 1, "control: poke advanced the ring");
        assertEq(_quote(a), preA, "compounded quote unchanged by the poke");
        assertEq(_quote(b), preB, "raw quote unchanged by the poke");
    }

    // ── Aave-style ring (IndexBaseRateV1 + RawIndexBaseRateV1) ──────────────

    /// @notice Stored right anchor: at +6h the read target (SETUP-18h) sits between the seed and
    ///         the deploy observation, so the poke's new observation is not part of the bracket.
    function test_indexRing_readInvariantUnderPoke_storedRightAnchor() public {
        vm.warp(SETUP_TIME + 6 hours);
        _jumpSource(src, fixedBase, 5);
        _assertPairPokeInvariant(fixedBase, floatBase, address(fixedBase), address(fixedBase));
    }

    /// @notice Live fallback anchor: at +30h nothing stored sits after the target (SETUP+6h), so the
    ///         read used the live index as its right anchor and the poke stores that same value.
    ///         Poked through the raw twin to cover its forwarding.
    function test_indexRing_readInvariantUnderPoke_liveFallbackAnchor() public {
        vm.warp(SETUP_TIME + 30 hours);
        _jumpSource(src, fixedBase, 5);
        _assertPairPokeInvariant(fixedBase, floatBase, address(floatBase), address(fixedBase));
    }

    // ── Morpho ring (MorphoBaseRateV1 + RawMorphoBaseRateV1) ─────────────────

    /// @dev Moves everything the Morpho quote depends on: source index, IRM target, and the market
    ///      state that drives the target's forward projection.
    function _moveMorphoUnderlying() internal {
        int256 q0 = _quote(morphoBase);
        msrc.setCumulativeIndex((_live(msrc) * 10_005) / 10_000);
        irm.setRate(MORPHO_ID, int256(75e15) / int256(Y));
        IMorphoBlue.Market memory m;
        m.totalSupplyAssets = 1_000_000e18;
        m.totalBorrowAssets = 950_000e18; // above target: projection is active over the stale span
        m.lastUpdate = uint128(SETUP_TIME);
        morpho.setMarket(MORPHO_ID, m);
        assertTrue(_quote(morphoBase) != q0, "control: the moved underlying changes the quote with no poke");
    }

    function test_morphoRing_readInvariantUnderPoke_storedRightAnchor() public {
        vm.warp(SETUP_TIME + 6 hours);
        _moveMorphoUnderlying();
        _assertPairPokeInvariant(morphoBase, morphoRaw, address(morphoBase), address(morphoBase));
    }

    function test_morphoRing_readInvariantUnderPoke_liveFallbackAnchor() public {
        vm.warp(SETUP_TIME + 30 hours);
        _moveMorphoUnderlying();
        _assertPairPokeInvariant(morphoBase, morphoRaw, address(morphoRaw), address(morphoBase));
    }

    // ── Adapters: realAssets() around the market poke and a direct poke ──────

    /// @notice Buyer-favorable base move (projected floating jumps above the fixed leg): both
    ///         adapters' NAV move with no poke, and neither moves when updateMarketRateIndex pokes.
    ///         The LP mark depends on the base quote here because the book now projects an LP loss,
    ///         so the conservative price is the fair (projected) one.
    function test_adapters_realAssetsInvariantUnderMarketPoke_favorableMove() public {
        vm.warp(SETUP_TIME + 5 hours); // past the oracle spacing and Admin.pokeMinSpacingSec
        uint256 buyerNav0 = buyerAdapter.realAssets();
        uint256 lpNav0 = lpAdapter.realAssets();
        _jumpSource(src, fixedBase, 5);
        uint256 buyerPre = buyerAdapter.realAssets();
        uint256 lpPre = lpAdapter.realAssets();
        assertTrue(buyerPre != buyerNav0, "control: buyer NAV moved with no poke");
        assertTrue(lpPre != lpNav0, "control: LP NAV moved with no poke");
        int256 quotePre = _quote(fixedBase);

        uint8 c = fixedBase.count();
        swapCore.updateMarketRateIndex(mkt); // permissionless: pokes the base slot
        assertEq(uint256(fixedBase.count()), uint256(c) + 1, "control: market poke advanced the ring");

        assertEq(_quote(fixedBase), quotePre, "base quote unchanged by the poke");
        assertEq(buyerAdapter.realAssets(), buyerPre, "buyer realAssets unchanged by the poke");
        assertEq(lpAdapter.realAssets(), lpPre, "LP realAssets unchanged by the poke");
    }

    /// @notice Adverse base move (underlying stops accruing, realized rate decays as the flat stretch
    ///         enters the window): buyer NAV marks down with no poke, and a direct permissionless
    ///         poke, then the market poke, leave quote and both NAVs unchanged. The LP mark is the
    ///         accrued-only price in this regime (book projects an LP gain), so only its invariance
    ///         is asserted, not a move.
    function test_adapters_realAssetsInvariantUnderDirectPoke_adverseMove() public {
        uint256 buyerNav0 = buyerAdapter.realAssets();
        src.setProjectionRate(0);
        vm.warp(SETUP_TIME + 14 hours);
        uint256 buyerPre = buyerAdapter.realAssets();
        uint256 lpPre = lpAdapter.realAssets();
        assertLt(buyerPre, buyerNav0, "control: adverse base move marks buyer NAV down with no poke");
        int256 quotePre = _quote(fixedBase);

        uint8 c = fixedBase.count();
        vm.prank(stranger);
        fixedBase.poke();
        assertEq(uint256(fixedBase.count()), uint256(c) + 1, "control: poke advanced the ring");
        assertEq(_quote(fixedBase), quotePre, "base quote unchanged by the poke");
        assertEq(buyerAdapter.realAssets(), buyerPre, "buyer realAssets unchanged by the poke");
        assertEq(lpAdapter.realAssets(), lpPre, "LP realAssets unchanged by the poke");

        swapCore.updateMarketRateIndex(mkt);
        assertEq(buyerAdapter.realAssets(), buyerPre, "buyer realAssets unchanged by updateMarketRateIndex");
        assertEq(lpAdapter.realAssets(), lpPre, "LP realAssets unchanged by updateMarketRateIndex");
    }
}
