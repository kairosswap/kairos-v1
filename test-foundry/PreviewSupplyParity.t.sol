// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/ViewsParityBase.sol";

/// @title PreviewSupplyParityTest
/// @notice Pins Views.previewSupply to what SwapCore.supplyCollateral actually does: minted-share
///         and mint-price equality is exact (assertEq) in the same block, and every amount-math
///         guard reverts with the same error on both paths (E300/E400/E415/E728).
///
///         E414 (underwater floor with active swaps) is deliberately not exercised: the preview
///         replicates the guard predicate verbatim (burnPrice == MIN_SHARE_PRICE with
///         lockedCollateral > 0, read off the same getPoolMintAndBurnPrice the live path prices
///         with), but the state itself is not organically constructible in this harness — pool
///         losses clamp at lockedCollateral, so NAV cannot reach the floor while fees keep
///         accruing. No test in the suite constructs E414 today for the same reason.
contract PreviewSupplyParityTest is ViewsParityBase {
    // ── Success parity ──────────────────────────────────────────────────

    /// @notice Empty pool: shares == amount, price == WAD, and the preview says so up front.
    function test_parity_emptyPool() public {
        (uint256 s, uint256 p) = views.previewSupply(fixedMarketId, 123_457e6);
        assertEq(s, 123_457e6, "empty pool mints 1:1");
        assertEq(p, WAD, "empty pool price is WAD");
        _assertSupplyParity(fixedMarketId, lp1, 123_457e6, "empty pool");
    }

    /// @notice Idle pool (no open swaps): oracle-free book-value pricing.
    function test_parity_idlePool() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        vm.roll(block.number + 1);
        _assertSupplyParity(fixedMarketId, lp2, 333_333_333_333, "idle pool, odd amount");
    }

    /// @notice Active pool with the mark moved off WAD — pins the floor rounding on shares.
    function test_parity_activePool() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        _buySwap(buyer1, fixedMarketId, 100_000e6);
        _setOracleRate(referenceRateOracle, 0.02e18); // floating below fixed: LP-favorable drift
        _advanceTime(1 hours);
        vm.roll(block.number + 1);

        (uint256 mintP, ) = swapCore.getPoolMintAndBurnPrice(fixedMarketId);
        assertTrue(mintP != WAD, "positive control: mint price must have moved off WAD");
        _assertSupplyParity(fixedMarketId, lp2, 777_777_777, "active pool, odd amount");
    }

    /// @notice Mid-drip deposit: mint price is undeducted for the vesting reserve; preview exact.
    function test_parity_duringVestingDrip() public {
        bytes32 s = _armForfeit();
        _exitEarly(s, buyer1);
        assertGt(swapCore.vestingOutstanding(mkt), 0, "positive control: reserve must be booked");
        vm.roll(block.number + 1);
        _assertSupplyParity(mkt, lp2, 555_555_555_555, "mid-drip supply");
    }

    /// @notice Dispersed multi-bucket book (staggered entries, moved rates) — the O(occupied)
    ///         bounds scan feeding the mint price is exercised across buckets and rate bands.
    function test_parity_dispersedBook() public {
        _supplyCollateral(lp1, mkt, LP_AMT);
        _seasonSeed();
        _buySwap(buyer1, mkt, 500_000e6);
        _advanceTime(20 days);
        baseO.setValue(0.08e18);
        refO.setValue(0.07e18);
        _buySwap(buyer2, mkt, 400_000e6);
        _advanceTime(10 days);
        refO.setValue(0.03e18);
        _advanceTime(1 days);
        vm.roll(block.number + 1);
        _assertSupplyParity(mkt, lp2, 999_999_999_999, "dispersed multi-bucket book");
    }

    // ── Revert parity ───────────────────────────────────────────────────

    function test_revertParity_unknownMarket_E300() public {
        _assertSupplyRevertParity(bytes32(uint256(0xdead)), lp1, 1_000e6, Errors.E300.selector);
    }

    function test_revertParity_zeroAmount_E400() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        vm.roll(block.number + 1);
        _assertSupplyRevertParity(fixedMarketId, lp2, 0, Errors.E400.selector);
    }

    /// @notice Dust deposit that floors to zero shares once the mint price exceeds WAD.
    function test_revertParity_dustDeposit_E400() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        _buySwap(buyer1, fixedMarketId, 100_000e6);
        _setOracleRate(referenceRateOracle, 0.001e18); // strong LP-favorable accrual
        _advanceTime(2 hours);
        vm.roll(block.number + 1);

        (uint256 mintP, ) = swapCore.getPoolMintAndBurnPrice(fixedMarketId);
        assertGt(mintP, WAD, "positive control: mint price must exceed WAD");
        _assertSupplyRevertParity(fixedMarketId, lp2, 1, Errors.E400.selector);
    }

    function test_revertParity_expiredUnsettled_E415() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        _buySwap(buyer1, fixedMarketId, 100_000e6);
        _advanceTime(uint256(DEFAULT_SWAP_TERM) + 1); // expiry passes, nobody settles
        _assertSupplyRevertParity(fixedMarketId, lp2, 1_000e6, Errors.E415.selector);
    }

    /// @notice SpotRate market whose negative spot rate drags the derived index to the floor:
    ///         the live deposit's post-update E728 gate and the preview's getFreshIndex gate see
    ///         the same clamped value.
    function test_revertParity_indexAtFloor_E728() public {
        MockOracle spotRef = new MockOracle();
        MockOracle spotBase = new MockOracle();
        MockOracle spotFloatBase = new MockOracle();
        MockOracle spotRP = new MockOracle();
        spotRef.setValue(START_RATE);
        // Spot conventions forbid a compounded fixed-side quote (E613); leave it raw.
        spotBase.setValue(START_RATE);
        spotFloatBase.setValue(START_RATE);
        spotRP.setValue(0);
        (bytes32 smkt, ) = swapCore.createMarket(
            address(spotRef),
            address(spotBase),
            address(spotFloatBase),
            address(token),
            LEV,
            TERM,
            0.01e18,
            0.7e18,
            0.05e18,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            11,
            15 days,
            address(spotRP),
            address(spotRP),
            false,
            1,
            Types.RateConvention.SpotRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );

        spotRef.setValue(-1e18); // -100%/yr spot
        _advanceTime(730 days); // CRT ~ -2 years: index = INITIAL * (1 + crt/YEAR) clamps to floor
        _assertSupplyRevertParity(smkt, lp1, 1_000e6, Errors.E728.selector);
    }

    // ── Fuzz ────────────────────────────────────────────────────────────

    /// @notice Parity for any deposit size over an active, rate-moved pool.
    function testFuzz_parity(uint256 amount) public {
        _supplyCollateral(lp1, mkt, LP_AMT);
        _seasonSeed();
        _buySwap(buyer1, mkt, NOTIONAL);
        _advanceTime(10 days);
        refO.setValue(0.06e18);
        _advanceTime(1 days);
        vm.roll(block.number + 1);

        amount = bound(amount, 1e6, 10_000_000e6);
        _assertSupplyParity(mkt, lp2, amount, "fuzz supply");
    }
}
