// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "../../LiquidationVesting.t.sol";
import "../../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../mocks/v1.1/MockVaultV2.sol";
import "../../../contracts/oracles/wrappers/UpgradableTenorRateOracle.sol";

/// @notice Resolved-H-04 regression. When the remaining-tenor base quote is unavailable during a
/// buyer-side liquidation, `tryBaseRateOracle` no longer feeds the stale entry rate into the vesting
/// mark. The hook fails closed on gain recognition and books the full positive realized NAV change into
/// the reserve, so the seized buyer collateral is withheld from share NAV and streamed back over the
/// canceled term — just as it is when the quote is healthy. A depositor who enters the parent vault just
/// before the (predictable) outage therefore captures the same negligible amount it would have with a
/// live quote, instead of the ~9x windfall the disclosure PoC extracted pre-fix.
///
/// Structure mirrors the disclosure PoC: it measures the late entrant's claim on both the healthy-quote
/// control and the dead-quote path, and asserts the dead-quote path is no more profitable than the
/// control (the entire outage-only capture the PoC quantified is gone).
contract LiquidationBaseOracleFailClosedResolved is LiquidationVestingTest {
    uint256 internal constant HIGH_LEVERAGE_NOTIONAL = 900_000_000e6;
    int256 internal constant GRAZING_REFERENCE_RATE = 0.055e18;

    function test_deadBaseQuoteYieldsNoMoreThanHealthyQuote() public {
        MockOracle ref = new MockOracle();
        MockOracle fixedBase = new MockOracle();
        MockOracle floatingBase = new MockOracle();
        ref.setValue(START_RATE);
        fixedBase.setValue(START_RATE);
        fixedBase.setCompoundedQuote(true);
        floatingBase.setValue(START_RATE);

        UpgradableTenorRateOracle fixedWrapper = new UpgradableTenorRateOracle(
            TERM, Types.RateConvention.Cumulative, address(fixedBase), address(this)
        );
        UpgradableTenorRateOracle floatingWrapper = new UpgradableTenorRateOracle(
            TERM, Types.RateConvention.Cumulative, address(floatingBase), address(this)
        );

        (, bytes32 market) = swapCore.createMarket(
            address(ref),
            address(fixedWrapper),
            address(floatingWrapper),
            address(token),
            12e18,
            TERM,
            0,
            0.7e18,
            0,
            true,
            0,
            DEFAULT_LIQ_INCENTIVE,
            11,
            15 days,
            address(0),
            address(0),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );

        address vaultOwner = makeAddr("failclosed-vault-owner");
        address allocator = makeAddr("failclosed-allocator");
        address victim = makeAddr("failclosed-victim");
        address entrant = makeAddr("failclosed-entrant");
        MockVaultV2 vault = new MockVaultV2(vaultOwner, address(token));
        KairosMarketAdapter adapter =
            new KairosMarketAdapter(address(vault), address(swapCore), address(token), market);

        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vault.addAdapter(address(adapter));
        vault.setNavInclusive(true);
        vm.stopPrank();

        token.mint(victim, LP_AMT);
        vm.startPrank(victim);
        token.approve(address(vault), type(uint256).max);
        vault.deposit(LP_AMT, victim);
        vm.stopPrank();
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(market, uint256(0)), LP_AMT);

        uint256 entryTs = block.timestamp;
        bytes32 swapId = _buySwap(buyer1, market, HIGH_LEVERAGE_NOTIONAL);

        // Reference rises to the buyer-collateral boundary; the live remaining-tenor base quote falls
        // from 5% to 0.1%, opening the gap the stale-entry-rate fallback used to leave unreserved.
        ref.setValue(GRAZING_REFERENCE_RATE);
        fixedBase.setValue(LOW_BASE);
        floatingBase.setValue(LOW_BASE);

        uint256 liquidationTs;
        for (uint256 steps; steps < 240; ++steps) {
            liquidationTs = entryTs + 30 days + steps * 6 hours;
            vm.warp(liquidationTs);
            swapCore.updateMarketRateIndex(market);

            uint256 probe = vm.snapshotState();
            vm.prank(liquidator);
            bool ready;
            try swapCore.liquidateSwap(swapId) {
                ready = true;
            } catch {}
            require(vm.revertToState(probe), "liquidation probe restore failed");
            if (ready) break;
            if (steps == 239) revert("swap never became liquidatable");
        }

        // Late entrant prices in against the depressed fair adapter NAV while the swap is still active
        // and the 0.1% quote is still valid.
        uint256 entrantIn = vault.totalAssets();
        token.mint(entrant, entrantIn);
        vm.startPrank(entrant);
        token.approve(address(vault), type(uint256).max);
        uint256 entrantShares = vault.deposit(entrantIn, entrant);
        vm.stopPrank();
        uint256 afterEntrant = vm.snapshotState();

        // Control: liquidate with the healthy live 0.1% quote. The hook books the fair-to-realized jump.
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);
        vm.warp(liquidationTs + admin.lpProfitVestSeconds() + 1);
        uint256 healthyEntrantClaim = vault.convertToAssets(entrantShares);
        require(vm.revertToState(afterEntrant), "post-entrant restore failed");

        // Fixed path: base quote goes dead, liquidation still fires. The hook must fail closed and book a
        // reserve rather than mark the jump off the stale 5% entry rate.
        floatingWrapper.engageEmergencyCutoff();
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);

        // A reserve IS booked even with the quote dead: reported share price is below the pool's raw
        // (totalCollateral / shares) price. Pre-fix these were equal (no reserve).
        (uint256 poolShares, uint256 poolCollateral,) = swapCore.getPoolMetrics(market);
        uint256 rawPrice = poolCollateral * WAD / poolShares;
        assertLt(
            swapCore.getPoolSharePrice(market),
            rawPrice,
            "dead base quote must still book a vesting reserve (fail closed)"
        );

        vm.warp(liquidationTs + admin.lpProfitVestSeconds() + 1);
        uint256 deadEntrantClaim = vault.convertToAssets(entrantShares);

        emit log_named_uint("late entrant input", entrantIn);
        emit log_named_uint("healthy-quote entrant claim", healthyEntrantClaim);
        emit log_named_uint("dead-quote entrant claim (fixed)", deadEntrantClaim);

        // THE FIX: the dead-quote path is no more profitable to the late entrant than the healthy-quote
        // control. Pre-fix the dead path paid the entrant 1,018,702 USDC vs the control's 142,945 — an
        // outage-only transfer of ~875k. Post-fix the dead path books at least as much reserve as the
        // control (it books the full realizedNavChange, the control books realizedNavChange - fairPnL),
        // so the entrant can never come out ahead of the control. Small tolerance for rounding/drip.
        assertLe(
            deadEntrantClaim,
            healthyEntrantClaim + 1e6,
            "outage must not pay the late entrant more than a healthy quote would"
        );
    }
}
