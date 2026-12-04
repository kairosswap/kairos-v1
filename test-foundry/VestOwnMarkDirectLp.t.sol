// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { Errors } from "../contracts/lib/Errors.sol";
import { Utils } from "../contracts/lib/Utils.sol";

/// @title VestOwnMarkDirectLp
/// @notice The liquidation vest fallback's own mark can reserve less than the step in the vault
///         adapter's netted price (VestOwnMarkCrossCapped): when a co-member's loss runs past its own
///         backing, bucket netting absorbs it into the departing swap's gain. Direct LPs do not
///         trade on the netted price. They mint at the bracket's accrued upper bound and burn at its
///         lower bound less the reserve, and both bound the per-swap-clamped sum, which moves by
///         exactly the swap's own mark when it leaves. So the burn price just after a fallback
///         liquidation cannot exceed the mint price just before it: even an instantaneous round
///         trip loses, and one spread over the E415 freeze earns only ordinary P&L.
///
///         Fixture (BUY_FIXED, Cumulative, no fees): a dust swap A left matured and unsettled in a
///         recycled slot (the fallback trigger), then C and W in the same slot with a reference
///         index spike between their entries. C's buyer is owed far past C's backing (pool-side
///         liquidatable); W's buyer owes past W's collateral (buyer-side liquidatable).
///         Pins, at one instant:
///           (positive control) the vault's Conservative price steps up across W's fallback
///               liquidation, so the netted gap is really there;
///           (property) burn price after the liquidation (A then settled) <= mint price before it
///               (A settled first).
contract VestOwnMarkDirectLp is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    bytes32 internal mkt; // BUY_FIXED

    uint32 internal constant TERM = 180 days;
    uint32 internal constant INTERVAL = 30 days; // E729: INTERVAL * MAX_ACTIVE_WINDOWS >= TERM
    uint8 internal constant NBUCKETS = 7; // ring 210d > TERM: a recycled slot holds an expired member
    int256 internal constant RATE = 0.05e18;
    uint256 internal constant LP_AMT = 20_000_000e6;
    uint256 internal constant DUST = 1_000e6;

    uint256 internal constant BASE = 1_000 * uint256(INTERVAL);
    uint256 internal constant CYCLE = uint256(NBUCKETS) * uint256(INTERVAL);

    struct Book {
        bytes32 a;
        bytes32 c;
        bytes32 w;
    }

    function _market(uint64 lev) internal returns (bytes32 m) {
        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        refO.setValue(RATE);
        baseO.setValue(RATE);
        baseO.setCompoundedQuote(true);
        floatBaseO.setValue(RATE);
        (m, ) = swapCore.createMarket(
            address(refO),
            address(baseO),
            address(floatBaseO),
            address(token),
            lev,
            TERM,
            0,
            0.7e18,
            0,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            NBUCKETS,
            INTERVAL,
            address(0),
            address(0),
            false,
            1,
            Types.RateConvention.Cumulative,
            0,
            false,
            address(0),
            0,
            type(uint256).max
        );
    }

    function _bucketOf(bytes32 id) internal view returns (uint256) {
        (, , , , , , int256 baseRate, , uint256 entryTs, , , , , ) = swapCore.swapPositions(id);
        return Utils.getBucketId(entryTs, baseRate, INTERVAL, NBUCKETS, Types.RateConvention.Cumulative);
    }

    function _entryIdx(bytes32 id) internal view returns (uint256 idx) {
        (, , , , , , , , , idx, , , , ) = swapCore.swapPositions(id);
    }

    function _settle(bytes32 id) internal {
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = id;
        swapCore.makePayment(ids);
    }

    function _setIndex(uint256 idx) internal {
        refO.setCumulativeIndex(idx);
        swapCore.updateMarketRateIndex(mkt);
    }

    /// @dev A at BASE (matures at BASE + TERM, left unsettled). One ring cycle later C enters, the
    ///      reference index jumps by `spikeBps`, W enters `wDelay` later into the same slot, and the
    ///      index then stays nearly flat for `liqAfter`, so W's fixed leg runs past its collateral.
    function _arm(uint256 cNotional, uint256 wNotional, uint256 spikeBps, uint256 liqAfter)
        internal
        returns (Book memory k)
    {
        vm.warp(BASE);
        swapCore.updateMarketRateIndex(mkt);
        _supplyCollateral(lp1, mkt, LP_AMT);
        k.a = _buySwap(buyer1, mkt, DUST);

        vm.warp(BASE + CYCLE);
        (uint256 idxNow, ) = refO.getCumulativeIndex();
        _setIndex(idxNow);
        k.c = _buySwap(buyer2, mkt, cNotional);

        vm.warp(BASE + CYCLE + 10 days);
        _setIndex(_entryIdx(k.c) * (10_000 + spikeBps) / 10_000);
        k.w = _buySwap(buyer3, mkt, wNotional);
        assertEq(_bucketOf(k.c), _bucketOf(k.a), "C must recycle into A's slot");
        assertEq(_bucketOf(k.w), _bucketOf(k.a), "W must recycle into A's slot");

        vm.warp(BASE + CYCLE + 10 days + liqAfter);
        _setIndex(_entryIdx(k.w) * 10_015 / 10_000);
    }

    function _liquidate(bytes32 id) internal {
        vm.prank(liquidator);
        swapCore.liquidateSwap(id);
    }

    struct Measured {
        uint256 consBefore;
        uint256 consAfter;
        uint256 reserveFallback;
        uint256 burnAfterFallback;
        uint256 mintBefore;
        uint256 reserveExact;
        uint256 burnAfterExact;
    }

    /// Returns false when the fixture did not reach a buyer-side-liquidatable W.
    function _measure(Book memory k) internal returns (bool ok, Measured memory r) {
        uint256 fork = vm.snapshotState();

        // Reference arm: settle A, read the pre-liquidation mint price, then liquidate on the exact path.
        _settle(k.a);
        (r.mintBefore, ) = swapCore.getPoolMintAndBurnPrice(mkt);
        vm.prank(liquidator);
        try swapCore.liquidateSwap(k.w) {
            ok = true;
        } catch {
            return (false, r);
        }
        r.reserveExact = swapCore.vestingOutstanding(mkt);
        (, r.burnAfterExact) = swapCore.getPoolMintAndBurnPrice(mkt);
        vm.revertToState(fork);

        // Fallback arm: A matured and unsettled at the queue head, so direct LP entry is refused and
        // the liquidation marks W on its own.
        _mintAndApprove(lp2, 1_000e6);
        vm.prank(lp2);
        vm.expectRevert(Errors.E415.selector);
        swapCore.supplyCollateral(mkt, 1_000e6, lp2, 0);

        r.consBefore = swapCore.getVirtualSharePrice(mkt, Types.PriceMode.Conservative);
        _liquidate(k.w);
        r.reserveFallback = swapCore.vestingOutstanding(mkt);
        r.consAfter = swapCore.getVirtualSharePrice(mkt, Types.PriceMode.Conservative);
        _settle(k.a);
        (, r.burnAfterFallback) = swapCore.getPoolMintAndBurnPrice(mkt);
        vm.revertToState(fork);
    }

    function test_crossCappedFallback_directRoundTripCannotGain() public {
        mkt = _market(3e18);
        Book memory k = _arm(1_000_000e6, 10_000_000e6, 3_000, 140 days);
        (bool ok, Measured memory r) = _measure(k);
        assertTrue(ok, "fixture must make W buyer-side liquidatable");

        emit log_named_uint("reserve, fallback (own mark)", r.reserveFallback);
        emit log_named_uint("reserve, exact path (A settled first)", r.reserveExact);
        emit log_named_uint("vault Conservative price before", r.consBefore);
        emit log_named_uint("vault Conservative price after", r.consAfter);
        emit log_named_uint("direct mint price before (A settled)", r.mintBefore);
        emit log_named_uint("direct burn price after, fallback", r.burnAfterFallback);
        emit log_named_uint("direct burn price after, exact path", r.burnAfterExact);

        // Positive control: the netted gap the own mark misses is present in this book.
        assertGt(r.reserveExact, r.reserveFallback, "exact path must withhold more than the own mark");
        assertGt(r.consAfter, r.consBefore, "vault Conservative price must step up (the netted gap)");
        // Property: no direct-LP round trip across the fallback liquidation gains.
        assertLe(r.burnAfterFallback, r.mintBefore, "direct burn after must not exceed direct mint before");
    }

    /// The direct-LP property across leverage, sizes, spike and liquidation time. Runs where W never
    /// becomes buyer-side liquidatable are rejected, so every counted run liquidates on the fallback.
    function testFuzz_fallback_directRoundTripCannotGain(
        uint256 levSeed,
        uint256 cSeed,
        uint256 wSeed,
        uint256 spikeSeed,
        uint256 liqSeed
    ) public {
        mkt = _market(uint64(bound(levSeed, 2, 8)) * 1e18);
        Book memory k = _arm(
            bound(cSeed, 10_000e6, 5_000_000e6),
            bound(wSeed, 100_000e6, 20_000_000e6),
            bound(spikeSeed, 500, 6_000),
            bound(liqSeed, 60, 165) * 1 days
        );
        (bool ok, Measured memory r) = _measure(k);
        vm.assume(ok);
        assertLe(r.burnAfterFallback, r.mintBefore, "direct burn after must not exceed direct mint before");
    }
}
