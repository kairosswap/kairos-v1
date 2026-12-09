// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/v1.1/adapters/KairosBuyerAdapter.sol";
import "../../contracts/v1.1/adapters/KairosBuyerAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

/// @notice Buyer-adapter NAV is continuous across maturity on an early-exit market. The live
///         closeout excludes the early-exit fee, which maturity settlement never charges, so NAV
///         does not step up at expiry by the fee on the position's net — a step a deposit placed
///         just before maturity could otherwise capture from existing shareholders.
contract BuyerAdapterExpiryNavContinuityTest is BaseTest {
    uint256 internal constant START = 2_000 * 30 days;
    uint32 internal constant TERM = 30 days;
    uint32 internal constant INTERVAL = 5 days;
    uint32 internal constant NUM_BUCKETS = 8;
    uint256 internal constant EARLY_EXIT_FEE = 0.25e18;
    uint256 internal constant LIQUIDATION_INCENTIVE = 0.02e18;

    uint256 internal constant LP_LIQUIDITY = 1_000_000_000e6;
    uint256 internal constant INCUMBENT_DEPOSIT = 200_000_000e6;
    uint256 internal constant NOTIONAL = 100_000_000e6;
    uint256 internal constant BUY_BUFFER = 100_000_000e6;
    uint256 internal constant ENTRANT_DEPOSIT = 200_000_000e6;

    MockOracle internal ref;
    MockOracle internal fixedBase;
    MockOracle internal floatingBase;
    MockOracle internal premium;
    bytes32 internal marketId;
    bytes32 internal floatMarketId;

    MockVaultV2 internal vault;
    KairosBuyerAdapter internal adapter;
    address internal vaultOwner;
    address internal allocator;
    address internal incumbent;
    address internal entrant;

    function setUp() public override {
        super.setUp();
        vm.warp(START);

        ref = new MockOracle();
        fixedBase = new MockOracle();
        floatingBase = new MockOracle();
        premium = new MockOracle();
        ref.setValue(0.05e18);
        fixedBase.setValue(0.05e18);
        fixedBase.setCompoundedQuote(true);
        floatingBase.setValue(0.05e18);
        premium.setValue(0.001e18);

        (marketId, floatMarketId) = swapCore.createMarket(
            address(ref),
            address(fixedBase),
            address(floatingBase),
            address(token),
            2e18,
            TERM,
            0.01e18,
            0.85e18,
            0.2e18,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            INTERVAL,
            address(premium),
            address(premium),
            false,
            5e6,
            Types.RateConvention.Cumulative,
            0,
            false,
            address(0),
            0,
            type(uint256).max
        );

        _supplyCollateral(lp1, marketId, LP_LIQUIDITY);
        _supplyCollateral(lp2, floatMarketId, LP_LIQUIDITY);

        vaultOwner = makeAddr("fee-boundary vault owner");
        allocator = makeAddr("fee-boundary allocator");
        incumbent = makeAddr("fee-boundary incumbent");
        entrant = makeAddr("fee-boundary entrant");

        MockVaultV2Factory vf = new MockVaultV2Factory();
        vault = MockVaultV2(vf.createVaultV2(vaultOwner, address(token), bytes32("fee-boundary")));
        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vault.setTrackAllocations(true);
        vault.setNavInclusive(true);
        vm.stopPrank();

        KairosBuyerAdapterFactory af = new KairosBuyerAdapterFactory(address(swapCore));
        vm.prank(vaultOwner);
        adapter = KairosBuyerAdapter(af.createAdapter(address(vault), address(token), 8, marketId));
        vm.prank(vaultOwner);
        vault.addAdapter(address(adapter));

        token.mint(incumbent, INCUMBENT_DEPOSIT);
        vm.startPrank(incumbent);
        token.approve(address(vault), type(uint256).max);
        vault.deposit(INCUMBENT_DEPOSIT, incumbent);
        vm.stopPrank();

        // Season pool liquidity so the entry fee is not distorted by a fresh EMA.
        vm.warp(block.timestamp + 1 hours + 1);
        vm.roll(block.number + 1);
    }

    function _buyTracked(int256 refRate) internal returns (bytes32 swapId, uint256 entryTimestamp) {
        vm.prank(allocator);
        vault.buySwap(address(adapter), marketId, NOTIONAL, BUY_BUFFER);
        bytes32[] memory ids = adapter.getSwapIds();
        swapId = ids[ids.length - 1];

        uint256 entryIndex;
        (,,,,,,,, entryTimestamp, entryIndex,,,,) = swapCore.swapPositions(swapId);

        // Re-anchor the continuously projecting mock at the position's entry index, then hold a
        // stable reference rate for the whole term (avoids the mock's retroactive setValue).
        ref.setCumulativeIndex(entryIndex);
        ref.setValue(refRate);
    }

    function _posted(bytes32 swapId) internal view returns (uint256) {
        (,,,, uint256 collateral,,,,,,,,, uint256 bounty) = swapCore.swapPositions(swapId);
        return collateral + bounty;
    }

    function _warpTo(uint256 t) internal {
        vm.warp(t);
        vm.roll(block.number + 1);
    }

    /// @notice Winning position: live NAV carries the whole accrued gain (no fee haircut), so the
    ///         value at maturity is one second of accrual away, and a deposit placed in the final
    ///         second gains nothing beyond that.
    function test_winningPosition_noStepAtExpiry_entrantCapturesNothing() public {
        (bytes32 swapId, uint256 entryTimestamp) = _buyTracked(0.07e18);
        _warpTo(entryTimestamp + TERM - 1);

        (uint256 accruedNet, uint8 recipient) = swapCore.getSwapNetAmount(swapId);
        (,,,,,,,,,, uint256 poolBacking,,,) = swapCore.swapPositions(swapId);
        assertEq(recipient, 1, "control: buyer in the money");
        assertGt(accruedNet, 100_000e6, "control: gain is material");
        assertLt(accruedNet, poolBacking - poolBacking * LIQUIDATION_INCENTIVE / 1e18, "control: not pool-liquidatable");

        uint256 liveValue = swapCore.getBuyerSettlementValue(swapId);
        assertEq(adapter.realAssets(), liveValue, "single tracked position is the adapter NAV");
        // Positive control: a fee-bearing mark would sit 25% of the gain (~39k) below this.
        assertApproxEqAbs(liveValue, _posted(swapId) + accruedNet, 1e6, "live NAV carries the gain fee-free");

        uint256 navBefore = vault.totalAssets();
        token.mint(entrant, ENTRANT_DEPOSIT);
        vm.startPrank(entrant);
        token.approve(address(vault), type(uint256).max);
        uint256 entrantShares = vault.deposit(ENTRANT_DEPOSIT, entrant);
        vm.stopPrank();

        _warpTo(entryTimestamp + TERM);
        uint256 expiredValue = swapCore.getBuyerSettlementValue(swapId);
        assertLt(expiredValue - liveValue, 1e6, "no step at expiry beyond one second of accrual");

        bytes32[] memory one = new bytes32[](1);
        one[0] = swapId;
        swapCore.makePayment(one);

        uint256 balBefore = token.balanceOf(entrant);
        vm.prank(entrant);
        vault.redeem(entrantShares, entrant, entrant);
        uint256 entrantGain = token.balanceOf(entrant) - balBefore - ENTRANT_DEPOSIT;
        assertLt(entrantGain, 1e6, "entrant captures at most its share of one second of accrual");
        assertGt(vault.totalAssets(), navBefore, "incumbent keeps the settled gain");
    }

    /// @notice Losing position: the fee on the loss is likewise excluded, so NAV does not step up at
    ///         expiry either.
    function test_losingPosition_noStepAtExpiry() public {
        (bytes32 swapId, uint256 entryTimestamp) = _buyTracked(0.045e18);
        _warpTo(entryTimestamp + TERM - 1);

        (uint256 accruedNet, uint8 recipient) = swapCore.getSwapNetAmount(swapId);
        (,,,, uint256 collateral,,,,,,,,,) = swapCore.swapPositions(swapId);
        assertEq(recipient, 0, "control: buyer owes");
        assertGt(accruedNet, 10_000e6, "control: loss is material");
        assertLt(accruedNet, collateral, "control: not buyer-liquidatable");

        uint256 liveValue = swapCore.getBuyerSettlementValue(swapId);
        // Positive control: a fee-bearing mark would sit 25% of the loss (~12k) below this.
        assertApproxEqAbs(liveValue, _posted(swapId) - accruedNet, 1e6, "live NAV carries the loss fee-free");

        _warpTo(entryTimestamp + TERM);
        uint256 expiredValue = swapCore.getBuyerSettlementValue(swapId);
        uint256 step = expiredValue > liveValue ? expiredValue - liveValue : liveValue - expiredValue;
        assertLt(step, 1e6, "no step at expiry beyond one second of accrual");
    }

    /// @notice BUY_FLOATING (buyer receives fixed, pays floating + fees): same continuity whether the
    ///         buyer is owed (floating falls) or owes (floating rises).
    function test_buyFloating_noStepAtExpiry_bothSides() public {
        _assertFloatingNoStep(0.03e18, 1);
        _assertFloatingNoStep(0.07e18, 0);
    }

    function _assertFloatingNoStep(int256 refRate, uint8 expectedRecipient) internal {
        uint256 snap = vm.snapshotState();
        bytes32 swapId = _buySwap(buyer1, floatMarketId, NOTIONAL);
        (,,,,,,,, uint256 entryTimestamp, uint256 entryIndex,,,,) = swapCore.swapPositions(swapId);
        ref.setCumulativeIndex(entryIndex);
        ref.setValue(refRate);
        _warpTo(entryTimestamp + TERM - 1);

        (uint256 accruedNet, uint8 recipient) = swapCore.getSwapNetAmount(swapId);
        (,,,, uint256 collateral,,,,,, uint256 poolBacking,,,) = swapCore.swapPositions(swapId);
        assertEq(recipient, expectedRecipient, "control: direction");
        assertGt(accruedNet, 10_000e6, "control: net is material");
        assertLt(accruedNet, recipient == 1 ? poolBacking - poolBacking * LIQUIDATION_INCENTIVE / 1e18 : collateral, "control: not liquidatable");

        uint256 liveValue = swapCore.getBuyerSettlementValue(swapId);
        uint256 posted = _posted(swapId);
        // Positive control: a fee-bearing mark would sit 25% of the net away from this.
        assertApproxEqAbs(liveValue, recipient == 1 ? posted + accruedNet : posted - accruedNet, 1e6, "live NAV is fee-free");

        _warpTo(entryTimestamp + TERM);
        uint256 expiredValue = swapCore.getBuyerSettlementValue(swapId);
        uint256 step = expiredValue > liveValue ? expiredValue - liveValue : liveValue - expiredValue;
        assertLt(step, 1e6, "no step at expiry beyond one second of accrual");
        vm.revertToState(snap);
    }
}
