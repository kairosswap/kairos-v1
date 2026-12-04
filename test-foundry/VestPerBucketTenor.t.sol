// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/interfaces/Types.sol";
import { ITenorRateOracle } from "../contracts/interfaces/External.sol";
import { Utils } from "../contracts/lib/Utils.sol";
import { Errors } from "../contracts/lib/Errors.sol";

/// @dev Forwards every read to an inner MockOracle. Once armed, the batch getRates reverts while the
///      single-tenor read keeps working — so the exiting swap's own quote (getBaseRateOracle /
///      tryBaseRateOracle) stays live and only the vest's per-bucket batch read fails.
contract BatchRevertingOracle {
    MockOracle public immutable inner;
    bool public armed;

    constructor(MockOracle inner_) {
        inner = inner_;
    }

    function arm() external {
        armed = true;
    }

    function getRates(uint256[] calldata tenors) external view returns (int256[] memory, bool) {
        require(!armed, "batch dead");
        return inner.getRates(tenors);
    }

    fallback(bytes calldata data) external returns (bytes memory) {
        (bool ok, bytes memory ret) = address(inner).staticcall(data);
        require(ok, "inner");
        return ret;
    }
}

/// @notice The forced-exit vest quotes each reconstructed bucket at its own average remaining tenor
///         (PoolInternalsLib._bucketTenorRates), so the fair share price is continuous across an early
///         exit on a SLOPED base curve. The other vest suites run flat curves, where every tenor quotes
///         the same rate and this is indistinguishable from quoting both buckets at the exiter's tenor.
contract VestPerBucketTenorTest is BaseTest {
    MockOracle internal refO;
    MockOracle internal rpO;
    address internal survivorOwner = makeAddr("survivor");
    address internal exitOwner = makeAddr("exiter");
    address internal jit = makeAddr("jit depositor");
    uint32 internal constant TERM = 90 days;
    uint32 internal constant INTERVAL = 15 days;
    uint32 internal constant NB = 11;
    uint256 internal constant POOL = 50_000_000e6;
    uint256 internal constant SURVIVOR_N = 100_000_000e6;
    uint256 internal constant EXITER_N = 10_000_000e6;
    bytes32 internal constant EXIT_VEST = keccak256("EarlyExitValueVested(bytes32,bytes32,uint256,uint64)");
    bytes32 internal constant LIQ_VEST = keccak256("LiquidationValueVested(bytes32,bytes32,uint256,uint64)");

    struct Snap {
        uint256 fairBefore;
        uint256 fairAfter;
        uint256 burnBefore;
        uint256 burnAfter;
        uint256 booked;
    }

    function setUp() public override {
        super.setUp();
        refO = new MockOracle();
        refO.setValue(0.05e18);
        rpO = new MockOracle();
        rpO.setValue(0.02e18);
    }

    // ── Curves ──────────────────────────────────────────────────────────────
    // Morpho-shaped raw quote ccBlend(T) = w(T)·spot + (1 − w(T))·target, w(T) = (1 − e^{−λT})/(λT),
    // λ = 50/yr. Steepest at short remaining tenor, which is where the two-member exit below sits.

    /// @dev spot 5% / target 10%, quoted at `dec` decimals (18 → WAD; 8 → ÷1e10; 27 → ×1e9).
    function _risingCurve(MockOracle c, uint8 dec) internal {
        c.setDecimals(dec);
        c.setTenorRate(1 days, _scaled(53273492419212736, dec));
        c.setTenorRate(5 days, _scaled(63801107296428936, dec));
        c.setTenorRate(10 days, _scaled(72776174645501888, dec));
        c.setTenorRate(15 days, _scaled(78784232862370128, dec));
        c.setTenorRate(30 days, _scaled(88033043312468816, dec));
        c.setTenorRate(60 days, _scaled(93918305738273504, dec));
        c.setTenorRate(90 days, _scaled(95944462380825616, dec));
    }

    /// @dev spot 10% / target 5%, WAD.
    function _fallingCurve(MockOracle c) internal {
        c.setTenorRate(1 days, 96726507580787280);
        c.setTenorRate(5 days, 86198892703571072);
        c.setTenorRate(10 days, 77223825354498128);
        c.setTenorRate(15 days, 71215767137629896);
        c.setTenorRate(30 days, 61966956687531200);
        c.setTenorRate(60 days, 56081694261726504);
        c.setTenorRate(90 days, 54055537619174384);
    }

    /// @dev Negative below ~6d remaining, positive above: the survivor's 5d quote is negative while
    ///      the exiter's own 15d quote and the full-term entry quote are not.
    function _dipsNegativeNearMaturity(MockOracle c) internal {
        c.setTenorRate(1 days, -0.05e18);
        c.setTenorRate(5 days, -0.01e18);
        c.setTenorRate(10 days, 0.05e18);
        c.setTenorRate(15 days, 0.08e18);
        c.setTenorRate(90 days, 0.1e18);
    }

    function _scaled(int256 wad, uint8 dec) internal pure returns (int256) {
        return dec >= 18 ? wad * int256(10 ** (dec - 18)) : wad / int256(10 ** (18 - dec));
    }

    // ── Helpers ─────────────────────────────────────────────────────────────

    function _createPair(address fixedO, address floatO) internal returns (bytes32 fixedMkt, bytes32 floatMkt) {
        (fixedMkt, floatMkt) = swapCore.createMarket(
            address(refO),
            fixedO,
            floatO,
            address(token),
            1e18,
            TERM,
            0,
            0.7e18,
            0,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            NB,
            INTERVAL,
            address(rpO),
            address(rpO),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );
    }

    /// @dev A BUY_FLOATING market whose floating-side quote is `floatO`, with a flat compounded fixed side.
    function _floatingMarket(address floatO) internal returns (bytes32 mkt) {
        MockOracle fixedO = new MockOracle();
        fixedO.setCompoundedQuote(true);
        fixedO.setValue(0.1e18);
        (, mkt) = _createPair(address(fixedO), floatO);
        _supplyCollateral(lp1, mkt, POOL);
    }

    /// @dev A BUY_FIXED market whose fixed-side (compounded) quote is `fixedO`, with a flat floating side.
    function _fixedMarket(MockOracle fixedO) internal returns (bytes32 mkt) {
        fixedO.setCompoundedQuote(true);
        MockOracle floatO = new MockOracle();
        floatO.setValue(0.05e18);
        (mkt, ) = _createPair(address(fixedO), address(floatO));
        _supplyCollateral(lp1, mkt, POOL);
    }

    function _buy(bytes32 mkt, address owner, uint256 notional) internal returns (bytes32 id) {
        token.mint(owner, notional);
        vm.startPrank(owner);
        token.approve(address(swapCore), type(uint256).max);
        id = swapCore.buySwap(mkt, notional, owner, type(int256).max, 0, type(uint256).max);
        vm.stopPrank();
    }

    /// @dev Two members 10d apart in one bucket, then time set to 5d-vs-15d remaining.
    function _openTwoMembers(bytes32 mkt) internal returns (bytes32 survivor, bytes32 exiter) {
        uint256 bucketStart = ((block.timestamp / INTERVAL) + 1) * INTERVAL;
        vm.warp(bucketStart + 1);
        survivor = _buy(mkt, survivorOwner, SURVIVOR_N);
        vm.warp(bucketStart + 10 days + 1);
        exiter = _buy(mkt, exitOwner, EXITER_N);
        vm.warp(bucketStart + 85 days + 1);
    }

    function _exitRequest(bytes32 id) internal pure returns (Types.ExitRequest[] memory requests) {
        requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({ swapId: id, minExitAmount: 0 });
    }

    function _vestBooked(Vm.Log[] memory logs, bytes32 sig) internal view returns (uint256 booked) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(swapCore) && logs[i].topics.length > 0 && logs[i].topics[0] == sig) {
                (booked, ) = abi.decode(logs[i].data, (uint256, uint64));
            }
        }
    }

    function _exitAndReadVest(bytes32 id, address owner) internal returns (uint256) {
        vm.recordLogs();
        vm.prank(owner);
        swapCore.exitSwapEarly(_exitRequest(id), owner);
        return _vestBooked(vm.getRecordedLogs(), EXIT_VEST);
    }

    function _liquidateAndReadVest(bytes32 id) internal returns (uint256) {
        vm.recordLogs();
        vm.prank(liquidator);
        swapCore.liquidateSwap(id);
        return _vestBooked(vm.getRecordedLogs(), LIQ_VEST);
    }

    function _entry(bytes32 id) internal view returns (uint256 notional, int256 baseRate, uint256 entryTs) {
        (, , , , , notional, baseRate, , entryTs, , , , , ) = swapCore.swapPositions(id);
    }

    function _settled(bytes32 id) internal view returns (bool settled) {
        (, , settled, , , , , , , , , , , ) = swapCore.swapPositions(id);
    }

    /// @dev Positive control: both swaps share one sub-bucket and both are live in it.
    function _assertCoBucketed(bytes32 mkt, bytes32 a, bytes32 b) internal view returns (uint256 id) {
        (, int256 aRate, uint256 aEntry) = _entry(a);
        (, int256 bRate, uint256 bEntry) = _entry(b);
        id = Utils.getBucketId(aEntry, aRate, INTERVAL, NB, Types.RateConvention.Cumulative);
        assertEq(Utils.getBucketId(bEntry, bRate, INTERVAL, NB, Types.RateConvention.Cumulative), id, "control: co-bucketed");
        assertEq(_bucketAt(mkt, id).memberCount, 2, "control: two live members");
    }

    /// @dev The two tenors the vest batches: the reconstructed with-bucket's and the survivor's, in
    ///      that order (PoolInternalsLib._bucketTenorRates).
    function _vestTenors(bytes32 survivor, bytes32 exiter) internal view returns (uint256[] memory tenors) {
        (uint256 sN, , uint256 sEntry) = _entry(survivor);
        (uint256 xN, , uint256 xEntry) = _entry(exiter);
        uint256 avgEntry = (sEntry * sN + xEntry * xN) / (sN + xN);
        tenors = new uint256[](2);
        tenors[0] = TERM - (block.timestamp - avgEntry);
        tenors[1] = TERM - (block.timestamp - sEntry);
    }

    /// @dev Positive control: the survivor, the with-bucket and the exiter quote three different rates,
    ///      with a material spread — otherwise a continuous fair price proves nothing.
    function _assertSlopedAcrossTenors(address oracle, bytes32 survivor, bytes32 exiter) internal view {
        (, , uint256 xEntry) = _entry(exiter);
        uint256[] memory tenors = _vestTenors(survivor, exiter);
        (int256 qWith, ) = ITenorRateOracle(oracle).getRateByTenor(tenors[0]);
        (int256 qSurvivor, ) = ITenorRateOracle(oracle).getRateByTenor(tenors[1]);
        (int256 qExiter, ) = ITenorRateOracle(oracle).getRateByTenor(TERM - (block.timestamp - xEntry));
        assertTrue(qSurvivor != qWith && qWith != qExiter, "control: three distinct tenor quotes");
        int256 spread = qExiter > qSurvivor ? qExiter - qSurvivor : qSurvivor - qExiter;
        assertGt(uint256(_toWad(spread, ITenorRateOracle(oracle).decimals())), 0.005e18, "control: material tenor spread");
    }

    function _toWad(int256 raw, uint8 dec) internal pure returns (int256) {
        return dec >= 18 ? raw / int256(10 ** (dec - 18)) : raw * int256(10 ** (18 - dec));
    }

    /// @dev Full two-member early exit with every positive control asserted.
    function _twoMemberExit(bytes32 mkt, address baseOracle) internal returns (Snap memory s) {
        (bytes32 survivor, bytes32 exiter) = _openTwoMembers(mkt);
        uint256 bucketId = _assertCoBucketed(mkt, survivor, exiter);
        _assertSlopedAcrossTenors(baseOracle, survivor, exiter);

        s.fairBefore = swapCore.getPoolSharePrice(mkt);
        s.burnBefore = swapCore.getPoolBurnPrice(mkt);
        s.booked = _exitAndReadVest(exiter, exitOwner);
        s.fairAfter = swapCore.getPoolSharePrice(mkt);
        s.burnAfter = swapCore.getPoolBurnPrice(mkt);

        assertTrue(_settled(exiter) && !_settled(survivor), "control: only the exiter settled");
        assertEq(_bucketAt(mkt, bucketId).memberCount, 1, "control: survivor still live");
        assertGt(s.booked, 0, "control: exact-branch vest booked");
    }

    function _assertContinuous(Snap memory s) internal pure {
        // Fair basis is the transactable one here (single netted survivor): the tenor quote reaches
        // the burn price, so continuity of the fair price is what keeps the burn price continuous.
        assertEq(s.burnAfter, s.fairAfter, "control: burn transacts on the fair basis after the exit");
        assertApproxEqAbs(s.fairAfter, s.fairBefore, 1, "fair share price continuous across the exit");
    }

    // ── Early exit: fair price continuous on a sloped curve, both market sides ──

    function test_earlyExit_buyFloating_risingCurve_fairPriceContinuous() public {
        MockOracle floatO = new MockOracle();
        _risingCurve(floatO, 18);
        bytes32 mkt = _floatingMarket(address(floatO));
        _assertContinuous(_twoMemberExit(mkt, address(floatO)));
    }

    function test_earlyExit_buyFixed_fallingCurve_fairPriceContinuous() public {
        MockOracle fixedO = new MockOracle();
        _fallingCurve(fixedO);
        bytes32 mkt = _fixedMarket(fixedO);
        _assertContinuous(_twoMemberExit(mkt, address(fixedO)));
    }

    // Same property through the normalizer's two scaling branches (decimals < 18 and > 18).

    function test_earlyExit_8DecimalOracle_fairPriceContinuous() public {
        MockOracle floatO = new MockOracle();
        _risingCurve(floatO, 8);
        bytes32 mkt = _floatingMarket(address(floatO));
        _assertContinuous(_twoMemberExit(mkt, address(floatO)));
    }

    function test_earlyExit_27DecimalOracle_fairPriceContinuous() public {
        MockOracle floatO = new MockOracle();
        _risingCurve(floatO, 27);
        bytes32 mkt = _floatingMarket(address(floatO));
        _assertContinuous(_twoMemberExit(mkt, address(floatO)));
    }

    // ── Early exit: the batch read is required with survivors, skipped without ──

    function test_earlyExit_batchQuoteDead_withSurvivors_reverts() public {
        MockOracle inner = new MockOracle();
        _risingCurve(inner, 18);
        BatchRevertingOracle floatO = new BatchRevertingOracle(inner);
        bytes32 mkt = _floatingMarket(address(floatO));
        (bytes32 survivor, bytes32 exiter) = _openTwoMembers(mkt);
        _assertCoBucketed(mkt, survivor, exiter);

        floatO.arm();
        vm.expectRevert(Errors.E611.selector);
        vm.prank(exitOwner);
        swapCore.exitSwapEarly(_exitRequest(exiter), exitOwner);
    }

    function test_earlyExit_batchQuoteDead_soleMember_succeedsWithoutBatchRead() public {
        MockOracle inner = new MockOracle();
        _risingCurve(inner, 18);
        BatchRevertingOracle floatO = new BatchRevertingOracle(inner);
        bytes32 mkt = _floatingMarket(address(floatO));
        uint256 bucketStart = ((block.timestamp / INTERVAL) + 1) * INTERVAL;
        vm.warp(bucketStart + 1);
        bytes32 exiter = _buy(mkt, exitOwner, EXITER_N);
        vm.warp(bucketStart + 75 days + 1);

        // With the batch dead this exit can only succeed if the sole-member shortcut skips the read.
        floatO.arm();
        uint256 booked = _exitAndReadVest(exiter, exitOwner);
        assertTrue(_settled(exiter), "sole-member exit settled with the batch quote dead");
        assertGt(booked, 0, "control: exact-branch vest booked");
    }

    function test_earlyExit_negativeCumulativeBucketQuote_reverts() public {
        MockOracle floatO = new MockOracle();
        _dipsNegativeNearMaturity(floatO);
        bytes32 mkt = _floatingMarket(address(floatO));
        (bytes32 survivor, bytes32 exiter) = _openTwoMembers(mkt);
        _assertCoBucketed(mkt, survivor, exiter);
        // Positive control: the survivor's quote is the negative one; the exiter's own is not.
        uint256[] memory tenors = _vestTenors(survivor, exiter);
        (int256 qSurvivor, ) = floatO.getRateByTenor(tenors[1]);
        (int256 qExiter, ) = floatO.getRateByTenor(15 days);
        assertLt(qSurvivor, 0, "control: survivor bucket quote negative");
        assertGt(qExiter, 0, "control: exiter quote positive");

        vm.expectRevert(Errors.E611.selector);
        vm.prank(exitOwner);
        swapCore.exitSwapEarly(_exitRequest(exiter), exitOwner);
    }

    // ── The finding's threat model, on a sloped curve ──────────────────────

    /// @notice A share minted one block before the exit cannot burn above its mint price after it. The
    ///         mint price is the accrued-only upper bound (tenor-free) and the post-exit burn price is
    ///         at most the pre-exit accrued mark, so the tenor quote cannot open a JIT window.
    function test_jitMintBeforeExit_cannotBurnAboveMint_slopedCurve() public {
        MockOracle floatO = new MockOracle();
        _risingCurve(floatO, 18);
        bytes32 mkt = _floatingMarket(address(floatO));
        (bytes32 survivor, bytes32 exiter) = _openTwoMembers(mkt);
        _assertCoBucketed(mkt, survivor, exiter);
        _assertSlopedAcrossTenors(address(floatO), survivor, exiter);

        uint256 stake = 10_000_000e6;
        _supplyCollateral(jit, mkt, stake);
        uint256 minted = swapCore.getLpShares(mkt, jit);
        // shares = floor(stake·WAD / mintPrice), so this recovers the mint price (rounded up by dust).
        uint256 mintPrice = (stake * 1e18) / minted;
        vm.roll(block.number + 1);

        uint256 booked = _exitAndReadVest(exiter, exitOwner);
        assertGt(booked, 0, "control: exact-branch vest booked");
        assertLe(swapCore.getPoolBurnPrice(mkt), mintPrice, "post-exit burn price above the pre-exit mint price");
    }

    // ── Breadth: never an upward step, across geometry, curve direction and market side ──

    /// @notice With per-bucket tenor quotes the fair step at a forced exit is exactly zero when the fair
    ///         marginal binds and a documented dip when the accrued one does — never up. Sizes stay
    ///         well inside the pool so the vesting clamp (the one path that can leave value in NAV)
    ///         cannot bind.
    function testFuzz_earlyExit_fairPriceNeverStepsUp(
        uint256 survN,
        uint256 exitN,
        uint256 gapDays,
        uint256 exitDay,
        bool rising,
        bool fixedSide
    ) public {
        survN = bound(survN, 1_000_000e6, 150_000_000e6);
        exitN = bound(exitN, 1_000_000e6, 150_000_000e6);
        gapDays = bound(gapDays, 0, 14); // both entries inside one 15d window
        exitDay = bound(exitDay, gapDays + 1, 89); // exiter open at least a day; survivor unmatured

        MockOracle curveO = new MockOracle();
        if (rising) _risingCurve(curveO, 18);
        else _fallingCurve(curveO);
        bytes32 mkt = fixedSide ? _fixedMarket(curveO) : _floatingMarket(address(curveO));

        uint256 bucketStart = ((block.timestamp / INTERVAL) + 1) * INTERVAL;
        vm.warp(bucketStart + 1);
        bytes32 survivor = _buy(mkt, survivorOwner, survN);
        vm.warp(bucketStart + gapDays * 1 days + 1);
        bytes32 exiter = _buy(mkt, exitOwner, exitN);
        vm.warp(bucketStart + exitDay * 1 days + 1);
        _assertCoBucketed(mkt, survivor, exiter);

        uint256 fairBefore = swapCore.getPoolSharePrice(mkt);
        _exitAndReadVest(exiter, exitOwner);
        assertLe(swapCore.getPoolSharePrice(mkt), fairBefore + 1, "fair share price stepped up at a forced exit");
    }

    // ── Liquidation: the batch read happens, and its failure floors instead of bricking ──

    function test_liquidation_batchQuoteDead_floorsAndStaysLive() public {
        MockOracle inner = new MockOracle();
        _risingCurve(inner, 18);
        BatchRevertingOracle floatO = new BatchRevertingOracle(inner);
        bytes32 mkt = _floatingMarket(address(floatO));

        uint256 bucketStart = ((block.timestamp / INTERVAL) + 1) * INTERVAL;
        vm.warp(bucketStart + 1);
        bytes32 survivor = _buy(mkt, survivorOwner, SURVIVOR_N);
        vm.warp(bucketStart + 10 days + 1);
        bytes32 exiter = _buy(mkt, exitOwner, EXITER_N);
        // A BUY_FLOATING buyer pays floating: a reference spike exhausts its collateral pre-maturity.
        refO.setValue(3e18);
        vm.warp(bucketStart + 30 days + 1);
        swapCore.updateMarketRateIndex(mkt);
        _assertCoBucketed(mkt, survivor, exiter);

        // Batch dead, single-tenor alive: liquidation settles off the conservative floor.
        uint256 snap = vm.snapshotState();
        floatO.arm();
        uint256 bookedFloor = _liquidateAndReadVest(exiter);
        assertTrue(_settled(exiter), "liquidation stayed live with the batch quote dead");
        vm.revertToState(snap);

        // Healthy: the vest batches exactly the with-bucket and survivor tenors, once.
        vm.expectCall(address(floatO), abi.encodeCall(ITenorRateOracle.getRates, (_vestTenors(survivor, exiter))), 1);
        uint256 bookedExact = _liquidateAndReadVest(exiter);
        assertTrue(_settled(exiter), "liquidation settled");
        // The fallback marks the swap on its own; a buyer-liquidated swap is already marked at its
        // collateral, so it books what the exact marginal books rather than a worst-case reserve.
        assertEq(bookedFloor, bookedExact, "own-mark fallback diverged from the exact marginal");
    }
}
