// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {PairedLiquidationCollateralAsymmetryH06Test} from "../viper/PairedLiquidationCollateralAsymmetryH06.t.sol";
import {Types} from "../../contracts/interfaces/Types.sol";
import {Errors} from "../../contracts/lib/Errors.sol";
import {SwapFormulas} from "../../contracts/lib/SwapFormulas.sol";
import {Utils} from "../../contracts/lib/Utils.sol";

/// @notice RESOLVED regression for "Paired collateral omission underprices LP burns".
///
///         buySwap sizes buyer collateral off the larger-magnitude PAIRED base quote, but the
///         bucket buyer-cap reconstructions (SwapFormulas._dualBoxMinCaps / _foldOvershoot /
///         anyBucketCapBinds) rebuilt caps from this market's own rate box + fee box. On the
///         lower-quoted side the reconstructed cap understated the collateral every member
///         actually posted, so a still-solvent accrued obligation between the two bases fired a
///         false cap-bind: `anyBucketCapBinds` went true while `liquidateSwap` correctly reverted
///         E507, and the bracket-floor burn price taxed a withdrawing LP (measured pre-fix:
///         burn 1.16411 vs exact accrued 1.18630 — a 1,109,589 USDC transfer from the
///         withdrawing LP to the remaining LP on a 100M pool).
///
///         FIX: the per-bucket cap-surplus axis (Types.Bucket.minCapSurplus + moments,
///         PoolInternalsLib.capSurplusOf) restores the pair-level collateral basis at every
///         buyer-cap reconstruction. This test replays the original PoC scenario and asserts the
///         fixed behavior: no false cap-bind, burn price at the exact accrued mark, and an early
///         withdrawal that realizes the same value as holding to maturity.
contract PairedCollateralCapBasisResolved is PairedLiquidationCollateralAsymmetryH06Test {
    address internal remainingLp = makeAddr("remaining-lp");

    function test_pairedCollateralBasis_noFalseCapBind_noBurnHaircut() public {
        // Two identical canonical bumped/raw Cumulative pairs. Each floating pool starts with
        // 50m USDC from the withdrawing LP and 50m USDC from the LP that remains.
        Pair memory attack = _deployPair(90 days, 50_000_000e6);
        Pair memory control = _deployPair(90 days, 50_000_000e6);

        token.mint(remainingLp, 200_000_000e6);
        vm.startPrank(remainingLp);
        token.approve(address(core), type(uint256).max);
        core.supplyCollateral(attack.floatingId, 50_000_000e6, remainingLp, 0);
        core.supplyCollateral(control.floatingId, 50_000_000e6, remainingLp, 0);
        vm.stopPrank();

        uint256 notional = 60_000_000e6;
        vm.startPrank(trader);
        bytes32 attackSwap = core.buySwap(attack.floatingId, notional, trader, type(int256).max, 0, type(uint256).max);
        bytes32 controlSwap = core.buySwap(control.floatingId, notional, trader, type(int256).max, 0, type(uint256).max);
        vm.stopPrank();
        // Halfway through the term, accrued floating exceeds the raw fixed receipt enough to
        // cross a cap reconstructed from the raw quote alone, while remaining below the larger
        // paired collateral the buyer actually posted — the pre-fix false-cap window.
        vm.warp(1_903_801_600); // entry timestamp + 44 days
        _setRealizedIndex(attack, 4.3e18, 44 days);
        _setRealizedIndex(control, 4.3e18, 44 days);
        attack.fixedBaseOracle.poke();
        control.fixedBaseOracle.poke();
        vm.warp(1_903_888_000); // entry timestamp + 45 days
        _setRealizedIndex(attack, 4.3e18, 45 days);
        _setRealizedIndex(control, 4.3e18, 45 days);
        attack.fixedBaseOracle.poke();
        control.fixedBaseOracle.poke();
        vm.roll(block.number + 1);

        (uint256 buyerCollateral,,,) = _positionCaps(attackSwap);
        (uint256 netAmount, uint8 recipient) = core.getSwapNetAmount(attackSwap);
        assertEq(recipient, 0, "LP is owed the accrued payment");
        assertLt(netAmount, buyerCollateral, "buyer is not collateral-capped");

        // The production liquidation function agrees that neither side is liquidatable.
        vm.expectRevert(Errors.E507.selector);
        core.liquidateSwap(attackSwap);

        // FIXED: the cap-bind signal now agrees with the liquidation function — the cap is
        // reconstructed from the pair-level basis the collateral was actually sized off.
        assertFalse(core.anyBucketCapBinds(attack.floatingId), "cap-bind signal must agree with liquidateSwap");

        // FIXED: with no false cap-bind, the danger gate nets and the burn price sits at the
        // exact accrued mark (sub-dust bracket slack tolerated).
        uint256 exactAccrued = core.getVirtualSharePrice(attack.floatingId, Types.PriceMode.AccruedOnly);
        (, uint256 burnPrice) = core.getPoolMintAndBurnPrice(attack.floatingId);
        assertApproxEqAbs(burnPrice, exactAccrued, 1e6, "burn price must sit at the exact accrued mark");

        // The previously-taxed LP exits early in the attack branch only.
        vm.prank(lp);
        uint256 attackVictimOut = core.withdrawCollateral(attack.floatingId, type(uint256).max, lp, lp, 0, 0);

        // Both otherwise-identical positions settle from the same final cumulative return, chosen
        // so the maturity net obligation equals the 18.63m accrued obligation above — holding
        // longer adds no economic PnL, isolating any burn haircut.
        vm.warp(1_907_689_600); // entry timestamp + 89 days
        _setRealizedIndex(attack, 3.04075e18, 89 days);
        _setRealizedIndex(control, 3.04075e18, 89 days);
        attack.fixedBaseOracle.poke();
        control.fixedBaseOracle.poke();
        vm.warp(1_907_776_000); // entry timestamp + 90 days
        _setRealizedIndex(attack, 3.04075e18, 90 days);
        _setRealizedIndex(control, 3.04075e18, 90 days);
        attack.fixedBaseOracle.poke();
        control.fixedBaseOracle.poke();
        core.updateMarketRateIndex(attack.floatingId);
        core.updateMarketRateIndex(control.floatingId);
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = attackSwap;
        core.makePayment(ids);
        ids[0] = controlSwap;
        core.makePayment(ids);

        vm.prank(lp);
        uint256 controlVictimOut = core.withdrawCollateral(control.floatingId, type(uint256).max, lp, lp, 0, 0);
        vm.prank(remainingLp);
        uint256 attackRemainingOut =
            core.withdrawCollateral(attack.floatingId, type(uint256).max, remainingLp, remainingLp, 0, 0);
        vm.prank(remainingLp);
        uint256 controlRemainingOut =
            core.withdrawCollateral(control.floatingId, type(uint256).max, remainingLp, remainingLp, 0, 0);

        // Maturity control realizes the same obligation the interim exact mark priced.
        assertEq(
            controlVictimOut,
            50_000_000e6 + netAmount / 2,
            "maturity control realizes the obligation priced at the interim exact mark"
        );

        // FIXED: exiting through the interim mark loses (and transfers) nothing material —
        // pre-fix this gap was 1,109,589 USDC each way.
        assertApproxEqAbs(attackVictimOut, controlVictimOut, 5e6, "early exit must realize the held-to-maturity value");
        assertApproxEqAbs(
            attackRemainingOut, controlRemainingOut, 5e6, "remaining LP must not receive a transferred haircut"
        );
    }

    /// @dev The pre-fix per-bucket buyer cap for a single-member bucket: the box is the member's
    ///      point, so the reconstruction collapses to calculateBuyerCollateral at the swap's OWN
    ///      stored baseRate + feeSum — the local basis that omitted the paired sizing.
    function _localBasisCap(bytes32 swapId, uint32 term) internal view returns (uint256) {
        (,,,,, uint256 notional, int256 baseRate,,,,, uint256 utilFee, uint256 riskPremium,) =
            core.swapPositions(swapId);
        return SwapFormulas.calculateBuyerCollateral(
            notional, baseRate, utilFee + riskPremium, 0, term, LEVERAGE
        );
    }

    /// @notice Spot-convention pair with the larger-magnitude quote NEGATIVE on the twin — the
    ///         regime where a literal signed max would pick the wrong rate and where the base
    ///         fixture's collateral invariant relies on the abs() selection. The buyer's own
    ///         (BUY_FIXED) quote is +3%, the paired floating quote is -6%: collateral is sized
    ///         off the 6% magnitude, and a negative realized spot puts the accrued LP claim
    ///         between the local-basis cap and the posted pair-basis cap — the pre-fix
    ///         false-cap-bind window, now clean.
    function test_spotPair_negativeLargerTwin_noFalseCapBind() public {
        Pair memory p = _deploySpotPair(0.03e18, -0.06e18, 50_000_000e6);

        uint256 notional = 10_000_000e6;
        vm.prank(trader);
        bytes32 swapId = core.buySwap(p.fixedId, notional, trader, type(int256).max, 0, type(uint256).max);

        (uint256 buyerCollateral,,,) = _positionCaps(swapId);
        uint256 localCap = _localBasisCap(swapId, p.term);
        assertGt(buyerCollateral, localCap, "pair sizing must exceed the local basis (trap active)");

        // Realized spot goes NEGATIVE: the BUY_FIXED buyer pays ~3% + fees and receives a
        // negative floating leg, so the LP-owed obligation crosses the local-basis cap mid-term
        // while staying below the posted collateral.
        p.refOracle.setValue(-0.02e18);
        core.updateMarketRateIndex(p.fixedId);
        vm.warp(block.timestamp + p.term / 2);
        core.updateMarketRateIndex(p.fixedId);
        vm.roll(block.number + 1);

        (uint256 netAmount, uint8 recipient) = core.getSwapNetAmount(swapId);
        assertEq(recipient, 0, "LP is owed the accrued payment");
        assertGt(netAmount, localCap, "obligation must exceed the local-basis cap (pre-fix false-fire window)");
        assertLt(netAmount, buyerCollateral, "buyer stays solvent against the posted pair-basis cap");

        vm.expectRevert(Errors.E507.selector);
        core.liquidateSwap(swapId);

        assertFalse(core.anyBucketCapBinds(p.fixedId), "cap-bind signal must agree with liquidateSwap");

        uint256 exactAccrued = core.getVirtualSharePrice(p.fixedId, Types.PriceMode.AccruedOnly);
        (, uint256 burnPrice) = core.getPoolMintAndBurnPrice(p.fixedId);
        assertApproxEqAbs(burnPrice, exactAccrued, 1e6, "burn must sit at the exact accrued mark");
    }

    /// @notice Liquidation-path removal: two members share one bucket; realized rates rise until
    ///         the EARLIER entry (more elapsed accrual) genuinely exceeds its posted pair-basis
    ///         cap while the later one sits in the false-fire window (above its local basis,
    ///         below its posted cap). The gate must fire on the true bind, and — after
    ///         liquidateSwap removes the binding member through the production threading
    ///         (originalBuyerCollateral captured pre-zeroing, certifiedBoxTighten on the
    ///         survivor) — clear for the solvent survivor instead of phantom-binding on its
    ///         understated local basis.
    function test_liquidationRemoval_capBindFlipsWithTheBindingMember() public {
        // Absolute timestamps throughout (setUp anchors at 1_900_000_000): a block.timestamp-
        // derived anchor gets rematerialized per use under via-ir, compounding the warps.
        Pair memory p = _deployPair(90 days, 100_000_000e6);
        uint256 notional = 5_000_000e6;

        // A second LP, so the anti-conservative control below can full-exit half the pool.
        token.mint(remainingLp, 100_000_000e6);
        vm.startPrank(remainingLp);
        token.approve(address(core), type(uint256).max);
        core.supplyCollateral(p.floatingId, 100_000_000e6, remainingLp, 0);
        vm.stopPrank();

        vm.prank(trader);
        bytes32 swapA = core.buySwap(p.floatingId, notional, trader, type(int256).max, 0, type(uint256).max);

        // B enters 13 days later — same 15-day window, same (open) rate band — after a one-day
        // realized burst lifts the raw quote to ~300%: B receives a higher fixed leg and posts
        // collateral off a much larger bumped twin quote (bigger cap surplus), so under the same
        // later rate path the OLDER member A crosses its posted cap first.
        vm.warp(1_901_036_800); // entry + 12 days
        _setRealizedIndex(p, 2e18, 12 days);
        p.fixedBaseOracle.poke();
        vm.warp(1_901_123_200); // entry + 13 days
        _setRealizedIndex(p, 2.094e18, 13 days); // ~3% instantaneous over the last day
        p.fixedBaseOracle.poke();
        vm.prank(trader);
        bytes32 swapB = core.buySwap(p.floatingId, notional, trader, type(int256).max, 0, type(uint256).max);
        _assertSameBucket(swapA, swapB, p.term);

        // Realized surges: at day 45 A's floating obligation exceeds its posted cap (genuinely
        // liquidatable); B's sits between ITS local basis and posted cap.
        vm.warp(1_903_801_600); // entry + 44 days
        _setRealizedIndex(p, 6.5e18, 44 days);
        p.fixedBaseOracle.poke();
        vm.warp(1_903_888_000); // entry + 45 days
        _setRealizedIndex(p, 6.5e18, 45 days);
        p.fixedBaseOracle.poke();
        core.updateMarketRateIndex(p.floatingId);
        vm.roll(block.number + 1);

        // A genuinely binds: the gate's true positive is preserved.
        assertTrue(core.anyBucketCapBinds(p.floatingId), "a genuinely binding member must trip the gate");

        // ANTI-CONSERVATIVE CONTROL (the direction the surplus shift loosens by design): with A
        // genuinely over its posted cap, an exit priced at the interim burn may not realize more
        // than the liquidate-first truth — a reconstruction overstating caps past A's posted
        // collateral would price A's obligation as fully payable and hand the exiting LP the
        // unpayable difference at the remaining LP's expense.
        uint256 snap = vm.snapshotState();
        vm.prank(lp);
        uint256 outWhileBound = core.withdrawCollateral(p.floatingId, type(uint256).max, lp, lp, 0, 0);
        vm.revertToState(snap);

        core.liquidateSwap(swapA);

        // The survivor sits in the pre-fix false-fire window...
        (uint256 colB,,,) = _positionCaps(swapB);
        uint256 localCapB = _localBasisCap(swapB, p.term);
        (uint256 netB, uint8 recB) = core.getSwapNetAmount(swapB);
        assertEq(recB, 0, "LP is owed B's accrued payment");
        assertGt(netB, localCapB, "B must exceed its local basis (pre-fix false-fire window)");
        assertLt(netB, colB, "B stays solvent against its posted pair-basis cap");
        vm.expectRevert(Errors.E507.selector);
        core.liquidateSwap(swapB);

        // ...and the gate, reading the box certified through the liquidation removal, agrees.
        assertFalse(core.anyBucketCapBinds(p.floatingId), "gate must clear once the binding member is removed");

        // The liquidate-first truth: the pool has realized exactly what A's posted collateral
        // could pay. The same full exit must now realize at least the interim-priced proceeds.
        vm.prank(lp);
        uint256 outAfterTruth = core.withdrawCollateral(p.floatingId, type(uint256).max, lp, lp, 0, 0);
        assertLe(
            outWhileBound, outAfterTruth + 5e6, "interim exit while bound must discount at least the realized overshoot"
        );
    }

    /// @notice Generation reuse: a settled first-generation member's bucket id is re-occupied one
    ///         full ring cycle later (25 x 15-day windows = 375 days), and the second generation
    ///         is driven into the cap window (obligation between its local basis and posted
    ///         pair-basis cap). The recycled bucket must price on the fresh member's surplus —
    ///         no stale first-generation state may leak into the reconstruction (emptying reset +
    ///         opening re-seed through the production paths).
    function test_generationReuse_capWindowStaysClean() public {
        Pair memory p = _deployPair(90 days, 100_000_000e6);
        uint256 notional = 5_000_000e6;

        vm.prank(trader);
        bytes32 gen1 = core.buySwap(p.floatingId, notional, trader, type(int256).max, 0, type(uint256).max);

        // Benign first generation: realized matches the 200% fixed leg; settle at maturity.
        vm.warp(1_907_689_600); // entry + 89 days
        _setRealizedIndex(p, 2e18, 89 days);
        p.fixedBaseOracle.poke();
        vm.warp(1_907_776_000); // entry + 90 days
        _setRealizedIndex(p, 2e18, 90 days);
        p.fixedBaseOracle.poke();
        core.updateMarketRateIndex(p.floatingId);
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = gen1;
        core.makePayment(ids);

        // One full ring cycle after gen-1's entry the same bucket id comes back around. The
        // last-day realized is shaped so the raw quote at re-entry is ~200% again (the linear
        // index helper's instantaneous rate decays with elapsed, so the final point is lifted).
        vm.warp(1_932_313_600); // entry + 374 days
        _setRealizedIndex(p, 2e18, 374 days);
        p.fixedBaseOracle.poke();
        vm.warp(1_932_400_000); // entry + 375 days == + numBuckets * bucketInterval
        _setRealizedIndex(p, 2.0109e18, 375 days);
        p.fixedBaseOracle.poke();
        vm.prank(trader);
        bytes32 gen2 = core.buySwap(p.floatingId, notional, trader, type(int256).max, 0, type(uint256).max);
        _assertSameBucket(gen1, gen2, p.term);

        // Drive the recycled bucket into the cap window at gen-2 mid-term.
        vm.warp(1_936_201_600); // gen-2 entry + 44 days
        _setRealizedIndex(p, 3.184e18, 419 days);
        p.fixedBaseOracle.poke();
        vm.warp(1_936_288_000); // gen-2 entry + 45 days
        _setRealizedIndex(p, 3.208e18, 420 days);
        p.fixedBaseOracle.poke();
        core.updateMarketRateIndex(p.floatingId);
        vm.roll(block.number + 1);

        (uint256 col2,,,) = _positionCaps(gen2);
        uint256 localCap2 = _localBasisCap(gen2, p.term);
        (uint256 net2, uint8 rec2) = core.getSwapNetAmount(gen2);
        assertEq(rec2, 0, "LP is owed the accrued payment");
        assertGt(net2, localCap2, "gen-2 must exceed its local basis (pre-fix false-fire window)");
        assertLt(net2, col2, "gen-2 stays solvent against its posted pair-basis cap");

        vm.expectRevert(Errors.E507.selector);
        core.liquidateSwap(gen2);
        assertFalse(core.anyBucketCapBinds(p.floatingId), "recycled bucket must not phantom-bind");

        uint256 exactAccrued = core.getVirtualSharePrice(p.floatingId, Types.PriceMode.AccruedOnly);
        (, uint256 burnPrice) = core.getPoolMintAndBurnPrice(p.floatingId);
        assertApproxEqAbs(burnPrice, exactAccrued, 1e6, "burn must sit at the exact accrued mark");
    }

    function _assertSameBucket(bytes32 a, bytes32 b, uint32 term) internal view {
        uint32 bi = (term + 5) / 6; // matches _deployPair's layout
        (,,,,,, int256 rateA,, uint256 tsA,,,,,) = core.swapPositions(a);
        (,,,,,, int256 rateB,, uint256 tsB,,,,,) = core.swapPositions(b);
        assertEq(
            Utils.getBucketId(tsA, rateA, bi, 25, Types.RateConvention.Cumulative),
            Utils.getBucketId(tsB, rateB, bi, 25, Types.RateConvention.Cumulative),
            "members must share one bucket"
        );
    }
}
