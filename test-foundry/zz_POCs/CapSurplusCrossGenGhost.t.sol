// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import { Utils } from "../../contracts/lib/Utils.sol";
import { SwapFormulas } from "../../contracts/lib/SwapFormulas.sol";

/// @notice Cross-generation coverage for the cap-surplus axis, on the rollover staging the fee
///         axis pins in FeeGhostPremiumSwing_Resolved: a first-generation member with ~ZERO cap
///         surplus (its pair's quotes were symmetric at entry) expires unsettled and sits until
///         the bucket ring wraps a full cycle; a second-generation cohort sized off a much larger
///         twin quote (big surplus) then joins the SAME still-occupied bucket, and only then does
///         the ghost settle out. Removal through settleSwap must certify minCapSurplus up from
///         the ghost's ~0 to the survivors' surplus — a stale-low min understates every
///         reconstructed buyer cap, and at the measured checkpoint (accrued LP claim between the
///         cohort's local-basis and pair-basis caps) that understatement is exactly the false
///         cap-bind / bracket-floor shape. Clean control: the ghost settles alone (bucket empties
///         and resets) before the cohort enters.
contract CapSurplusCrossGenGhost is BaseTest {
    uint256 internal constant GHOST_NOTIONAL = 1e6; // $1
    uint256 internal constant SURVIVOR_NOTIONAL = 300_000_000e6;
    uint256 internal constant LP_SEED = 8_000_000e6;
    uint32 internal constant TERM = 90 days;
    uint32 internal constant NB = 25;
    uint32 internal constant BI = (TERM + 5) / 6;
    uint64 internal constant LEV = 3e18;
    int256 internal constant RATE = 0.065e18; // one base rate everywhere — only the twin quote moves
    int256 internal constant TWIN_RATE = 0.22e18; // gen-2 sizing basis: surplus ~= 0.155e18
    int256 internal constant PREM = 0.03e18; // uniform premium — the fee axis stays homogeneous

    struct Env {
        bytes32 marketId;
        MockOracle refO;
        MockOracle baseO;
        MockOracle floatO;
        MockOracle riskO;
    }

    function _newEnv() internal returns (Env memory e) {
        e.refO = new MockOracle();
        e.baseO = new MockOracle();
        e.floatO = new MockOracle();
        e.riskO = new MockOracle();
        e.refO.setValue(DEFAULT_REF_RATE);
        e.baseO.setValue(RATE);
        e.baseO.setCompoundedQuote(true);
        e.floatO.setValue(RATE); // symmetric at gen-1: the ghost's surplus is ~quantization slack
        e.riskO.setValue(PREM);
        (e.marketId,) = swapCore.createMarket(
            address(e.refO),
            address(e.baseO),
            address(e.floatO),
            address(token),
            LEV,
            TERM,
            0, // utilFeeSlopeWad 0 — feeSum is the (uniform) risk premium alone
            DEFAULT_KINK_UTIL,
            0,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            NB,
            BI,
            address(e.riskO),
            address(e.riskO),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );
        _supplyCollateral(lp1, e.marketId, LP_SEED);
    }

    /// The pre-fix single-member reconstruction basis: calculateBuyerCollateral at the swap's OWN
    /// stored rate + feeSum — what a stale-zero minCapSurplus degrades the cap to.
    function _localBasisCap(bytes32 swapId) internal view returns (uint256) {
        (,,,,, uint256 notional, int256 baseRate,,,,, uint256 utilFee, uint256 riskPremium,) =
            swapCore.swapPositions(swapId);
        return SwapFormulas.calculateBuyerCollateral(notional, baseRate, utilFee + riskPremium, 0, TERM, LEV);
    }

    function test_crossGenerationSurplusGhost_settlementPath_certifiesMinUp() public {
        Env memory stale = _newEnv();
        Env memory clean = _newEnv();

        bytes32 gS = _buySwap(buyer1, stale.marketId, GHOST_NOTIONAL);
        bytes32 gC = _buySwap(buyer1, clean.marketId, GHOST_NOTIONAL);
        uint256 oldBucket = Utils.getBucketId(block.timestamp, RATE, BI, NB, Types.RateConvention.Cumulative);

        _advanceTime(uint256(NB) * uint256(BI)); // full ring cycle: the window is reused

        // Gen-2 sizing basis: the twin quote is now far above the (unchanged) own quote, so the
        // cohort posts collateral off TWIN_RATE — same rate band, same window, same bucket.
        stale.floatO.setValue(TWIN_RATE);
        clean.floatO.setValue(TWIN_RATE);

        // Stale arm: the cohort joins the still-occupied bucket BEFORE the expired ghost settles
        // out. Clean control: the ghost settles alone (bucket empties and resets) first.
        bytes32 survivorS = _buySwap(buyer2, stale.marketId, SURVIVOR_NOTIONAL);
        _buySwap(buyer3, stale.marketId, SURVIVOR_NOTIONAL);
        uint256 newBucket = Utils.getBucketId(block.timestamp, RATE, BI, NB, Types.RateConvention.Cumulative);
        assertEq(newBucket, oldBucket, "ring rollover must reuse the bucket");
        _settleSwap(gS);
        _settleSwap(gC);
        bytes32 survivorC = _buySwap(buyer2, clean.marketId, SURVIVOR_NOTIONAL);
        _buySwap(buyer3, clean.marketId, SURVIVOR_NOTIONAL);

        // The certifier must raise the surplus min from the ghost's ~0 to the survivors' pair
        // basis (~0.155e18) through the production settlement removal.
        Types.Bucket memory staleBucket = _bucketAt(stale.marketId, newBucket);
        assertEq(uint256(staleBucket.memberCount), 2, "two survivors remain");
        assertGt(
            uint256(staleBucket.minCapSurplus), 0.1e18, "cross-generation zero-surplus ghost must be certified away"
        );

        // Checkpoint at 5 days remaining: the accrued LP claim (fixed 6.5% + premium 3% paid,
        // floating 5% received, ~85 days elapsed) sits ABOVE the cohort's local-basis cap and
        // BELOW its posted pair-basis cap — the exact window a stale-low surplus min would
        // false-fire in.
        _advanceTime(uint256(TERM) - 5 days);
        swapCore.updateMarketRateIndex(stale.marketId);
        swapCore.updateMarketRateIndex(clean.marketId);
        vm.roll(block.number + 1);

        (,,,, uint256 colS,,,,,,,,,) = swapCore.swapPositions(survivorS);
        {
            (uint256 net, uint8 recipient) = swapCore.getSwapNetAmount(survivorS);
            assertEq(recipient, 0, "LP is owed the accrued payment");
            assertGt(net, _localBasisCap(survivorS), "claim must exceed the local basis (false-fire window)");
            assertLt(net, colS, "claim stays below the posted pair-basis cap");
        }

        vm.expectRevert(Errors.E507.selector);
        swapCore.liquidateSwap(survivorS);
        assertFalse(swapCore.anyBucketCapBinds(stale.marketId), "recycled bucket must not phantom-bind");

        // Price parity with the clean control (and the exact accrued mark) at the checkpoint.
        (uint256 staleMint, uint256 staleBurn) = swapCore.getPoolMintAndBurnPrice(stale.marketId);
        (uint256 cleanMint, uint256 cleanBurn) = swapCore.getPoolMintAndBurnPrice(clean.marketId);
        assertApproxEqRel(staleBurn, cleanBurn, 1e13, "burn price must match the clean control");
        assertApproxEqRel(staleMint, cleanMint, 1e13, "mint price must match the clean control");
        // Netted pricing, not the bracket: a false cap-bind on this book (600M bucket collateral
        // against 8M NAV) would floor the burn hundreds of bps below the accrued mark; the
        // permitted band covers only the burn floor's deferred-income deduction on the cohort's
        // large fee legs (~1.3bp here).
        uint256 exactAccrued = swapCore.getVirtualSharePrice(stale.marketId, Types.PriceMode.AccruedOnly);
        assertApproxEqRel(staleBurn, exactAccrued, 1e15, "burn must sit at the netted accrued mark");
        assertLe(staleBurn, exactAccrued, "burn floor cannot exceed the accrued mark");

        // Symmetry witness: the clean-control survivor sits in the same window (the parity above
        // is a live comparison, not two trivially-netted books).
        (uint256 netC,) = swapCore.getSwapNetAmount(survivorC);
        assertGt(netC, _localBasisCap(survivorC), "control cohort sits in the same window");
    }
}
