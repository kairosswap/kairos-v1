// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/interfaces/Types.sol";
import "../contracts/lib/Errors.sol";
import "../contracts/lib/Views.sol";

/// @title LpProfitVestTest
/// @notice Comprehensive Foundry tests for the LP profit-vest cap mechanic.
///         Verifies:
///           1. supplyCollateral anchor + vestEndTimestamp updates across all branches
///           2. withdrawCollateral cap enforcement (idle + active, partial + full)
///           3. E417 last-LP cap-applied idle-pool revert
///           4. Defended attack scenarios (sandwich, ratchet, stale-anchor)
///           5. View consistency (getLpVestState, getLpValue)
///
///         Vest window is 12h (admin.lpProfitVestSeconds default). Default swap term
///         is 24h, so active swaps stay open across the entire vest window in these
///         tests.
contract LpProfitVestTest is BaseTest {
    // Hardcoded anchor time so multi-warp tests reason from a stable origin.
    // (Per project memory: don't rely on `uint256 t0 = block.timestamp` — Solidity
    // can inline the initial value, making later relative offsets surprising.)
    uint256 internal constant SETUP_TIME = 1_900_000_000;

    uint256 internal constant LP_AMOUNT = 1_000_000e6;
    uint256 internal constant NOTIONAL = 100_000e6;
    uint256 internal constant VEST = 12 hours;

    Views internal views_;

    function setUp() public override {
        vm.warp(SETUP_TIME);
        super.setUp();
        views_ = new Views(address(swapCore));
    }

    // ════════════════════════════════════════════════════════════════════════
    // 1. supplyCollateral: anchor + vestEndTimestamp updates
    // ════════════════════════════════════════════════════════════════════════

    /// @notice First-ever deposit anchors entryPrice at sharePrice and sets vest end.
    function test_supply_firstDeposit_setsAnchorAndVestEnd() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);

        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, lp1);
        // First deposit: pool starts with totalShares=0 so sharePrice defaults to WAD.
        assertEq(pos.entryPrice, WAD, "entryPrice should be WAD on first deposit");
        assertEq(pos.vestEndTimestamp, SETUP_TIME + VEST, "vestEnd = now + 12h");
        assertEq(pos.shares, LP_AMOUNT, "shares should equal collateral on first deposit");
    }

    /// @notice Top-up after vest expired refreshes the anchor to current sharePrice.
    function test_supply_topUpAfterVestExpired_anchorRefreshes() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);

        // Advance past vest expiry
        _advanceTime(VEST + 1);
        vm.roll(block.number + 1);

        // Top up — vest has expired, anchor should refresh to current sharePrice
        uint256 sharePriceBefore = swapCore.getPoolSharePrice(fixedMarketId);
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);

        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, lp1);
        assertEq(pos.entryPrice, sharePriceBefore, "anchor should refresh after vest expired");
        assertEq(pos.vestEndTimestamp, block.timestamp + VEST, "vestEnd reset");
    }

    /// @notice Top-up during active vest with shares outstanding: anchor held steady.
    function test_supply_topUpDuringVest_anchorUnchanged() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);

        Types.LpPosition memory posBefore = swapCore.getLpPosition(fixedMarketId, lp1);

        // Advance a few hours (still within vest)
        _advanceTime(2 hours);
        vm.roll(block.number + 1);

        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);

        Types.LpPosition memory posAfter = swapCore.getLpPosition(fixedMarketId, lp1);
        assertEq(posAfter.entryPrice, posBefore.entryPrice, "anchor must stay steady during vest");
        assertEq(posAfter.vestEndTimestamp, block.timestamp + VEST, "vestEnd should reset");
    }

    /// @notice Mid-vest top-up BELOW the anchor blends the anchor DOWN to the
    ///         share-weighted average (Finding M-07): fresh capital can no longer
    ///         inherit a stale-high anchor. The blended anchor stays strictly between
    ///         the dip price and the old anchor.
    function test_supply_topUpBelowAnchorDuringVest_blendsAnchorDown() public {
        // lp1 anchors at WAD; lp2 co-LP so lp1 isn't the last LP later.
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _supplyCollateral(lp2, fixedMarketId, LP_AMOUNT);

        // Push sharePrice BELOW the anchor (BUY_FIXED: raising the reference rate makes
        // the LP pay more floating than the fixed it receives -> sharePrice down).
        _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _setOracleRate(referenceRateOracle, 0.50e18);
        _advanceTime(1 hours);
        vm.roll(block.number + 1);

        // The anchor is seeded from the BURN price (poolBurnPrice), the price a later withdrawal
        // realizes — so the blend expectation reads that, not the informational netted-fair mark.
        uint256 dipPrice = swapCore.getPoolBurnPrice(fixedMarketId);
        assertLt(dipPrice, WAD, "burn price should be below the WAD anchor");

        Types.LpPosition memory before = swapCore.getLpPosition(fixedMarketId, lp1);
        uint256 s0 = before.shares;
        uint256 oldAnchor = before.entryPrice; // WAD

        // Large top-up (equal to the existing position) so the blend sits well below WAD.
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);

        Types.LpPosition memory afterPos = swapCore.getLpPosition(fixedMarketId, lp1);
        uint256 s1 = afterPos.shares - s0; // newly minted shares
        uint256 total = s0 + s1;
        uint256 expected = (s0 * oldAnchor + s1 * dipPrice) / total;

        // Anchor moved DOWN off the stale high (the fix) but never below the dip.
        assertLt(afterPos.entryPrice, oldAnchor, "anchor must blend down off the stale high");
        assertGt(afterPos.entryPrice, dipPrice, "anchor must stay above the dip price");
        // Allow a couple wei: contract sums two floored mulDivs; the check uses one division.
        assertApproxEqAbs(afterPos.entryPrice, expected, 2, "anchor == share-weighted average");
        assertEq(afterPos.vestEndTimestamp, block.timestamp + VEST, "vest resets");
    }

    /// @notice Top-up after full exit refreshes the anchor regardless of vest state.
    function test_supply_topUpAfterFullExit_anchorRefreshes() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);

        // Full exit on a new block (avoid E413 same-block guard).
        vm.roll(block.number + 1);
        vm.prank(lp1);
        swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp1, lp1, 0, 0);

        // Position now zero-shares but original entryPrice + vestEnd still in storage.
        Types.LpPosition memory posMid = swapCore.getLpPosition(fixedMarketId, lp1);
        assertEq(posMid.shares, 0, "shares should be 0 after full exit");

        // Redeposit while the original vest window is still notionally active.
        vm.roll(block.number + 1);
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);

        Types.LpPosition memory posAfter = swapCore.getLpPosition(fixedMarketId, lp1);
        // Anchor must refresh — stale anchor on a zero-share position is the Finding 2 bug.
        assertEq(posAfter.entryPrice, WAD, "anchor must refresh after full exit");
        assertEq(posAfter.vestEndTimestamp, block.timestamp + VEST, "vestEnd reset");
    }

    // ════════════════════════════════════════════════════════════════════════
    // 2. withdrawCollateral: cap enforcement
    // ════════════════════════════════════════════════════════════════════════

    /// @notice With sharePrice still at entry, no cap fires; payout = shares × sharePrice.
    function test_withdraw_noCapWhenSharePriceEqualsEntry() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);

        vm.roll(block.number + 1);
        uint256 balanceBefore = token.balanceOf(lp1);
        vm.prank(lp1);
        uint256 received = swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp1, lp1, 0, 0);

        assertEq(received, LP_AMOUNT, "first-deposit round trip should return principal");
        assertEq(token.balanceOf(lp1) - balanceBefore, LP_AMOUNT, "balance matches");
    }

    /// @notice Below-entry exits: no cap fires (cap is one-way), LP takes the loss.
    function test_withdraw_takesLossWhenSharePriceBelowEntry() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // BUY_FIXED: raising the reference rate pushes sharePrice DOWN (LP pays
        // more floating to buyer).
        _setOracleRate(referenceRateOracle, 0.50e18); // 5% -> 50%
        _advanceTime(1 hours);
        vm.roll(block.number + 1);

        uint256 sharePrice = swapCore.getPoolSharePrice(fixedMarketId);
        // We're in active swap territory so sharePrice will have moved; below entry
        // (WAD) means the LP has unrealized losses and the cap should NOT fire.
        assertLt(sharePrice, WAD, "sharePrice should be below entry after adverse oracle move");

        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, lp1);
        (, , bool capActive) = views_.getLpVestState(fixedMarketId, lp1);
        assertEq(capActive, false, "cap should not be active when sharePrice < entry");
        assertEq(pos.entryPrice, WAD, "entry remains WAD");
    }

    /// @notice Above-entry exit during vest: cap fires, payout floored at entry.
    function test_withdraw_capFiresWhenSharePriceAboveEntry() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // BUY_FIXED: lowering the reference rate pushes sharePrice UP (LP pays less
        // floating to buyer).
        _setOracleRate(referenceRateOracle, 0.001e18); // 5% -> 0.1%
        _advanceTime(1 hours);
        vm.roll(block.number + 1);

        uint256 sharePrice = swapCore.getPoolSharePrice(fixedMarketId);
        assertGt(sharePrice, WAD, "sharePrice should be above entry after favorable oracle move");

        (, , bool capActive) = views_.getLpVestState(fixedMarketId, lp1);
        assertEq(capActive, true, "cap should be active");

        // Now have lp2 absorb the swap-locked collateral so lp1 isn't the last LP
        // (E417 would otherwise revert; that path has its own dedicated test).
        _supplyCollateral(lp2, fixedMarketId, LP_AMOUNT);
        vm.roll(block.number + 1);

        // Partial exit by lp1 — pull less than the bucket-locked notional so the
        // available-collateral guard doesn't bite.
        uint256 partialAmount = 50_000e6;
        vm.prank(lp1);
        uint256 received = swapCore.withdrawCollateral(fixedMarketId, partialAmount, lp1, lp1, 0, 0);
        assertEq(received, partialAmount, "partial withdraw returns requested amount (capped or not)");

        // Surplus stays in pool — assert lp1's getLpValue post-exit + received <= 1M.
        // Without cap, lp1 would have received more than 1M total because sharePrice > 1.0.
        uint256 lpValue = swapCore.getLpValue(fixedMarketId, lp1);
        assertLe(received + lpValue, LP_AMOUNT + 1, "total realizable should not exceed principal under cap (allow 1 wei)");
    }

    /// @notice After vest expires, cap no longer fires; LP gets full sharePrice.
    function test_withdraw_noCapAfterVestExpired() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // Push sharePrice up
        _setOracleRate(referenceRateOracle, 0.001e18);

        // Advance past vest window
        _advanceTime(VEST + 1);
        vm.roll(block.number + 1);

        (, , bool capActive) = views_.getLpVestState(fixedMarketId, lp1);
        assertEq(capActive, false, "cap should be inactive after vest expiry");
    }

    /// @notice minCollateralOut slippage check fires when cap reduces payout.
    function test_withdraw_slippageCheckFiresWhenCapBindsBelowMin() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _supplyCollateral(lp2, fixedMarketId, LP_AMOUNT); // co-LP so lp1 isn't last
        _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _setOracleRate(referenceRateOracle, 0.001e18);
        _advanceTime(1 hours);
        vm.roll(block.number + 1);

        // Request payout of 50K with minCollateralOut just above what the cap allows.
        // Under cap, partial withdraw burns more shares per dollar, payout still equals
        // requested amount — so the slippage check should NOT fire on the partial path.
        // For a *full* withdraw, the cap can bind below the user's expected uncapped
        // value: set minCollateralOut to the uncapped value to trigger E412.
        uint256 sharePrice = swapCore.getPoolSharePrice(fixedMarketId);
        uint256 lpShares = swapCore.getLpShares(fixedMarketId, lp1);
        uint256 uncappedValue = (lpShares * sharePrice) / WAD;

        vm.prank(lp1);
        vm.expectRevert(Errors.E412.selector);
        swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp1, lp1, uncappedValue, 0);
    }

    /// @notice Same-block deposit + withdraw still reverts with E413 (1-block guard).
    function test_withdraw_sameBlockReverts() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        // No vm.roll — stay in same block.
        vm.prank(lp1);
        vm.expectRevert(Errors.E413.selector);
        swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp1, lp1, 0, 0);
    }

    // ════════════════════════════════════════════════════════════════════════
    // 3. E417: last-LP cap-applied idle-pool revert
    // ════════════════════════════════════════════════════════════════════════

    /// @notice Sole LP, cap active, idle pool, full exit → E417.
    /// @dev    Reaching this state organically requires:
    ///           (1) sole LP, vest still active (block.timestamp < vestEnd)
    ///           (2) pool idle (lockedCollateral == 0)
    ///           (3) sharePrice > entryPrice
    ///         Path used: buyer opens a swap, oracle moves favorably for LP,
    ///         buyer early-exits within vest → MtM realized into totalCollateral,
    ///         lockedCollateral returns to 0, sharePrice rises above entry.
    function test_e417_lastLpCapAppliedIdlePool_reverts() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        // Push sharePrice up via favorable oracle move
        _setOracleRate(referenceRateOracle, 0.001e18);
        _advanceTime(1 hours);
        vm.roll(block.number + 1);

        // Buyer early-exits — this realizes MtM into pool collateral AND clears
        // lockedCollateral. Now the pool is idle but holds the LP-favorable settlement.
        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });
        vm.prank(buyer1);
        swapCore.exitSwapEarly(requests, buyer1);

        // Confirm: idle, sole LP, vest still active, sharePrice > entry
        (, , uint256 lockedCollateral) = swapCore.getPoolMetrics(fixedMarketId);
        assertEq(lockedCollateral, 0, "pool should be idle after early exit");

        uint256 sharePrice = swapCore.getPoolSharePrice(fixedMarketId);
        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, lp1);
        assertGt(sharePrice, pos.entryPrice, "sharePrice should exceed entry (cap binds)");
        assertGt(pos.vestEndTimestamp, block.timestamp, "vest still active");

        // Full last-LP exit on an idle pool with the cap binding → E417
        vm.roll(block.number + 1);
        vm.prank(lp1);
        vm.expectRevert(Errors.E417.selector);
        swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp1, lp1, 0, 0);
    }

    /// @notice Same setup as above, but partial withdraw that leaves shares
    ///         outstanding succeeds (avoids the last-LP guard entirely).
    function test_e417_partialExitSucceeds() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _setOracleRate(referenceRateOracle, 0.001e18);
        _advanceTime(1 hours);
        vm.roll(block.number + 1);

        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });
        vm.prank(buyer1);
        swapCore.exitSwapEarly(requests, buyer1);

        vm.roll(block.number + 1);

        // Partial exit — leave a meaningful balance. Should succeed under cap.
        uint256 partialAmount = 100e6;
        vm.prank(lp1);
        uint256 received = swapCore.withdrawCollateral(fixedMarketId, partialAmount, lp1, lp1, 0, 0);
        assertEq(received, partialAmount, "partial exit returns requested amount under cap");
    }

    /// @notice Sole LP, no cap, idle pool, full exit → sweep totalCollateral.
    function test_lastLpIdleSweep_noCapPath() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);

        // Skip past the vest so cap is inactive
        _advanceTime(VEST + 1);
        vm.roll(block.number + 1);

        vm.prank(lp1);
        uint256 received = swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp1, lp1, 0, 0);
        assertEq(received, LP_AMOUNT, "no-cap idle-pool last-LP sweep returns full collateral");

        (uint256 totalShares, uint256 totalCollateral, ) = swapCore.getPoolMetrics(fixedMarketId);
        assertEq(totalShares, 0, "pool shares zeroed");
        assertEq(totalCollateral, 0, "pool collateral fully swept");
    }

    // ════════════════════════════════════════════════════════════════════════
    // 4. Attack scenarios
    // ════════════════════════════════════════════════════════════════════════

    /// @notice Sandwich attack: deposit → oracle update → withdraw → blocked.
    function test_attack_sandwich_blocked() public {
        // lp1 (honest, pre-existing) seeds the pool so the attacker isn't last-LP.
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _advanceTime(VEST + 1);
        // Use explicit absolute block numbers — `block.number` reads in the test
        // contract don't reflect prior `vm.roll` calls in the same test frame
        // (Foundry quirk), so relying on `block.number + N` chains incorrectly.
        vm.roll(100);

        // Attacker spots a pending oracle update. Front-runs with a deposit.
        address attacker = makeAddr("attacker");
        uint256 attackerDeposit = 100_000e6;
        _supplyCollateral(attacker, fixedMarketId, attackerDeposit);

        // Oracle update lands → sharePrice jumps up. Advance one block to clear
        // the same-block deposit guard (E413).
        _setOracleRate(referenceRateOracle, 0.001e18);
        _advanceTime(1);
        vm.roll(200);

        // Attacker withdraws. Cap should fire and floor at entry.
        vm.prank(attacker);
        uint256 received = swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, attacker, attacker, 0, 0);

        assertLe(received, attackerDeposit + 1, "sandwich profit must be zero (allow 1 wei rounding)");
    }

    /// @notice Stale-anchor-via-full-exit attack (Finding 2) is blocked: redeposit
    ///         refreshes the anchor even when the prior vest is still active.
    function test_attack_staleAnchorAfterFullExit_blocked() public {
        // Setup co-LP so we're not in the last-LP path.
        _supplyCollateral(lp2, fixedMarketId, LP_AMOUNT);
        // Attacker deposits.
        address attacker = makeAddr("attacker");
        uint256 attackerDeposit = 100_000e6;
        _supplyCollateral(attacker, fixedMarketId, attackerDeposit);

        Types.LpPosition memory pos1 = swapCore.getLpPosition(fixedMarketId, attacker);
        assertEq(pos1.entryPrice, WAD, "initial anchor at WAD");

        // Full exit by attacker (no profit possible at sharePrice == entry).
        vm.roll(block.number + 1);
        vm.prank(attacker);
        swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, attacker, attacker, 0, 0);

        // Stale (entry, vestEnd) remain in attacker's position with shares=0.
        Types.LpPosition memory posExited = swapCore.getLpPosition(fixedMarketId, attacker);
        assertEq(posExited.shares, 0, "exited fully");
        assertEq(posExited.entryPrice, WAD, "stale entry persists on zero-share position");
        assertTrue(posExited.vestEndTimestamp > block.timestamp, "stale vest still active");

        // Redeposit within the still-active stale vest window — Finding 2 fix says
        // anchor must refresh because shares == 0.
        vm.roll(block.number + 1);
        _supplyCollateral(attacker, fixedMarketId, attackerDeposit);

        Types.LpPosition memory posRe = swapCore.getLpPosition(fixedMarketId, attacker);
        assertEq(posRe.entryPrice, WAD, "anchor must refresh on zero-share redeposit");
        // (sharePrice was unchanged here so the refreshed value also equals WAD)
        assertEq(posRe.vestEndTimestamp, block.timestamp + VEST, "vest reset");
    }

    /// @notice Ratchet-up bypass blocked: mid-vest top-up at higher sharePrice
    ///         does not move the anchor.
    function test_attack_ratchetUp_blocked() public {
        _supplyCollateral(lp2, fixedMarketId, LP_AMOUNT);

        address attacker = makeAddr("attacker");
        _supplyCollateral(attacker, fixedMarketId, 100_000e6);

        Types.LpPosition memory pos1 = swapCore.getLpPosition(fixedMarketId, attacker);
        uint256 originalEntry = pos1.entryPrice;

        // Synthesize a price rise via an active swap + oracle move.
        _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _setOracleRate(referenceRateOracle, 0.001e18);
        _advanceTime(1 hours);
        vm.roll(block.number + 1);

        uint256 newSharePrice = swapCore.getPoolSharePrice(fixedMarketId);
        assertGt(newSharePrice, originalEntry, "sharePrice should now exceed original anchor");

        // Attacker dust top-up at the new higher price — anchor should NOT move.
        // Must be large enough that sharesToMint > 0 at the elevated sharePrice
        // (sharesToMint = mulDiv(amount, WAD, sharePrice) — sub-cent amounts round to 0).
        _supplyCollateral(attacker, fixedMarketId, 1_000); // 0.001 USDC

        Types.LpPosition memory pos2 = swapCore.getLpPosition(fixedMarketId, attacker);
        assertEq(pos2.entryPrice, originalEntry, "ratchet-up: anchor must remain at original entry");
    }

    /// @notice Below-anchor stale-anchor bypass blocked (Finding M-07). A mid-vest
    ///         top-up below the anchor blends the anchor down, so a recovery that
    ///         stays under the OLD anchor — which previously escaped the cap entirely —
    ///         now binds once it rises past the blended anchor.
    function test_attack_belowAnchorRecovery_nowCapped() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _supplyCollateral(lp2, fixedMarketId, LP_AMOUNT);
        _advanceTime(1 hours + 1); // season the seed past the util-fee EMA window
        vm.roll(block.number + 1);

        // Dip below the WAD anchor — kept shallow so the slow clawback below can cross the
        // blended anchor well inside the vest window.
        _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _setOracleRate(referenceRateOracle, 0.50e18);
        _advanceTime(30 minutes);
        vm.roll(block.number + 1);

        uint256 dipPrice = swapCore.getPoolSharePrice(fixedMarketId);
        assertLt(dipPrice, WAD, "dip below anchor");

        // Large top-up so the blended anchor sits well below WAD — leaving a wide band
        // for the recovery to land in (blendedAnchor, WAD).
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        uint256 blendedAnchor = swapCore.getLpPosition(fixedMarketId, lp1).entryPrice;
        assertLt(blendedAnchor, WAD, "anchor blended below WAD");

        // Partial recovery: drop the reference rate BELOW the 5% base so the LP is now
        // net-receiving and the accrued deficit claws back. Time it so sharePrice lands
        // ABOVE the blended anchor yet still BELOW the original WAD anchor (the band that
        // previously escaped the cap entirely). The price band is tiny but the *time*
        // window to be inside it is wide (~hours), since sharePrice moves slowly.
        _setOracleRate(referenceRateOracle, 0.001e18);
        _advanceTime(10 hours); // read at SETUP+~11.5h, still inside the SETUP+~13.5h vest window
        vm.roll(block.number + 1);

        uint256 recovered = swapCore.getPoolSharePrice(fixedMarketId);
        assertGt(recovered, blendedAnchor, "recovery rose above the blended anchor");
        assertLt(recovered, WAD, "recovery still below the OLD stale anchor (WAD)");

        // The crux: under the OLD code the anchor stayed WAD, so `recovered < WAD`
        // kept the cap dormant and the top-up shares could withdraw the recovery
        // uncapped. Under the fix the blended anchor binds.
        (, , bool capActive) = views_.getLpVestState(fixedMarketId, lp1);
        assertTrue(capActive, "below-anchor recovery must now be capped");

        // getLpValue reflects the cap: floored at the blended anchor, below raw MtM.
        uint256 shares = swapCore.getLpShares(fixedMarketId, lp1);
        uint256 uncapped = (shares * recovered) / WAD;
        uint256 capped = swapCore.getLpValue(fixedMarketId, lp1);
        assertLt(capped, uncapped, "value capped below raw MtM");
    }

    /// @notice The user's "30 days later" DCA scenario: 1M @ 1.0, hold past vest,
    ///         supply 100 more at 1.5, withdraw within new vest at 1.6 → capped at 1.5.
    function test_userScenario_dcaTopUpAfterVestExpiry() public {
        // Initial deposit at sharePrice 1.0 (first depositor → WAD).
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);

        // Advance past vest (in practice "30 days later" — for this test ≥12h is enough).
        _advanceTime(VEST + 1);
        vm.roll(block.number + 1);

        // Move sharePrice up via an active swap + oracle drop.
        _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _setOracleRate(referenceRateOracle, 0.001e18);
        _advanceTime(1 hours);
        vm.roll(block.number + 1);

        // The anchor refreshes to the BURN price (poolBurnPrice), the price a later withdrawal
        // realizes and the basis the vest cap compares against — not the informational netted-fair
        // mark. With a projected LP gain live, the burn (accrued lower bound) sits below netted
        // fair but is still above WAD here.
        uint256 burnAtTopUp = swapCore.getPoolBurnPrice(fixedMarketId);
        assertGt(burnAtTopUp, WAD, "burn price must be above WAD at top-up time");

        // Top-up — anchor should refresh because prior vest expired.
        uint256 topUp = 1_000e6;
        _supplyCollateral(lp1, fixedMarketId, topUp);

        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, lp1);
        assertEq(pos.entryPrice, burnAtTopUp, "anchor refreshes to current burn price on post-vest top-up");
        assertEq(pos.vestEndTimestamp, block.timestamp + VEST, "vest resets");
    }

    // ════════════════════════════════════════════════════════════════════════
    // 5. View functions
    // ════════════════════════════════════════════════════════════════════════

    /// @notice getLpVestState returns the stored fields and a correct capActive flag.
    function test_view_getLpVestState_initialState() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);

        (uint256 entry, uint64 vestEnd, bool capActive) = views_.getLpVestState(fixedMarketId, lp1);
        assertEq(entry, WAD, "entry");
        assertEq(vestEnd, block.timestamp + VEST, "vestEnd");
        // sharePrice == entry → capActive should be false (strict > check)
        assertEq(capActive, false, "cap inactive at sharePrice == entry");
    }

    /// @notice getLpVestState.capActive flips true when sharePrice rises above entry.
    function test_view_getLpVestState_capActiveWhenAboveEntry() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _setOracleRate(referenceRateOracle, 0.001e18);
        _advanceTime(1 hours);

        (, , bool capActive) = views_.getLpVestState(fixedMarketId, lp1);
        assertEq(capActive, true, "cap should activate above entry");
    }

    /// @notice getLpVestState.capActive returns false after vest expires.
    function test_view_getLpVestState_capInactiveAfterVest() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _setOracleRate(referenceRateOracle, 0.001e18);

        _advanceTime(VEST + 1);

        (, , bool capActive) = views_.getLpVestState(fixedMarketId, lp1);
        assertEq(capActive, false, "cap inactive after vest");
    }

    /// @notice After a full exit, stale (entryPrice, vestEndTimestamp) linger in storage.
    ///         The view must return a clean (0, 0, false) so a UI gating a re-deposit on
    ///         capActive doesn't false-positive — the next deposit will refresh the anchor
    ///         via the shares==0 branch in supplyCollateral, so there is nothing to warn
    ///         about.
    function test_view_getLpVestState_zeroSharesReturnsCleanState() public {
        // 1. Co-LP keeps pool liquidity available after lp1's full exit so the
        //    later buy/oracle move can run.
        _supplyCollateral(lp2, fixedMarketId, LP_AMOUNT);

        // 2. lp1 deposit — populates storage with non-zero entryPrice / vestEndTimestamp.
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);

        // 3. lp1 full exit at sharePrice == entry (no cap binds).
        vm.roll(block.number + 1);
        vm.prank(lp1);
        swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp1, lp1, 0, 0);

        // 4. Sanity: shares zeroed but stale (entry, vestEnd) linger.
        Types.LpPosition memory pos = swapCore.getLpPosition(fixedMarketId, lp1);
        assertEq(pos.shares, 0, "shares zeroed after full exit");
        assertGt(pos.vestEndTimestamp, block.timestamp, "stale vestEnd lingers in storage");
        assertEq(pos.entryPrice, WAD, "stale entryPrice lingers in storage");

        // 5. Push sharePrice above the stale entry. Without the shares==0 guard,
        //    capActive would naively read true here.
        _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _setOracleRate(referenceRateOracle, 0.001e18);
        _advanceTime(1 hours);
        assertGt(swapCore.getPoolSharePrice(fixedMarketId), WAD, "sharePrice now above stored entry");

        // 6. View must zero out — no withdrawable shares means no cap to warn about.
        (uint256 entry, uint64 vestEnd, bool capActive) = views_.getLpVestState(fixedMarketId, lp1);
        assertEq(entry, 0, "entry zeroed for shares==0");
        assertEq(vestEnd, 0, "vestEnd zeroed for shares==0");
        assertEq(capActive, false, "capActive false for shares==0");
    }

    /// @notice getLpValue applies the cap when active.
    function test_view_getLpValue_appliesCap() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _setOracleRate(referenceRateOracle, 0.001e18);
        _advanceTime(1 hours);

        uint256 sharePrice = swapCore.getPoolSharePrice(fixedMarketId);
        uint256 shares = swapCore.getLpShares(fixedMarketId, lp1);
        uint256 uncapped = (shares * sharePrice) / WAD;

        uint256 capped = swapCore.getLpValue(fixedMarketId, lp1);
        assertLt(capped, uncapped, "getLpValue should be below raw MtM under active cap");
        // Under cap, getLpValue floors at entryPrice (= WAD here), so value ≤ shares × WAD / WAD = shares.
        assertLe(capped, shares + 1, "capped value floored at shares * entryPrice");
    }

    /// @notice getLpValue returns the uncapped value after vest expires.
    function test_view_getLpValue_uncappedAfterVest() public {
        _supplyCollateral(lp1, fixedMarketId, LP_AMOUNT);
        _buySwap(buyer1, fixedMarketId, NOTIONAL);
        _setOracleRate(referenceRateOracle, 0.001e18);

        _advanceTime(VEST + 1);

        // After the vest window closes getLpValue drops the per-LP profit-vest cap and prices
        // at the pool burn mark (min(fair, accrued-only)) — the same basis a real withdrawal
        // burns at. Compare against that mark, not the fair getPoolSharePrice: the accrued-only
        // floor conservatively withholds the projected remaining-leg gain, so in a healthy
        // market the fair price can sit a few wei above the burn price.
        uint256 burnPrice = swapCore.getPoolBurnPrice(fixedMarketId);
        uint256 shares = swapCore.getLpShares(fixedMarketId, lp1);
        uint256 uncapped = (shares * burnPrice) / WAD;

        // INDEPENDENT anchor (the assertEq below is tautological: getLpValue IS shares × burnPrice, so
        // a burn-floor regression that withheld a material fraction would move both sides together and
        // stay green). getPoolSharePrice is the netted-fair mark — a different code path. In this
        // healthy, profitable market burn is at most a few wei below fair, so require burn within 0.1%
        // of fair: it fails loudly if the burn mark ever withholds a real slice of LP value here.
        uint256 fair = swapCore.getPoolSharePrice(fixedMarketId);
        assertLe(burnPrice, fair, "burn must not exceed fair");
        assertApproxEqRel(burnPrice, fair, 1e15, "burn withholds materially vs fair in a healthy market");

        uint256 fromView = swapCore.getLpValue(fixedMarketId, lp1);
        assertEq(fromView, uncapped, "getLpValue uncapped after vest");
    }

    // ════════════════════════════════════════════════════════════════════════
    // Helpers
    // ════════════════════════════════════════════════════════════════════════

    /// @notice Returns the first swap ID in a market's expiry queue.
    function _firstSwapIdInMarket(bytes32 marketId) internal view returns (bytes32) {
        return swapCore.getExpiryQueueEntry(marketId, 0);
    }
}
