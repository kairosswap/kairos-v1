// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import { KairosMarketAdapter } from "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import { KairosMarketAdapterFactory } from "../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import { MockVaultV2 } from "../mocks/v1.1/MockVaultV2.sol";
import { Utils } from "../../contracts/lib/Utils.sol";
import { Errors } from "../../contracts/lib/Errors.sol";

/// @title MarketAdapterLiquidationVestCapture
/// @notice A buyer-side liquidation that cannot use the exact marginal mark must not step the
///         vesting-deducted NAV down: the vault adapter values its position at that price, so a
///         depressed price is a cheap entry into the vault.
///
///         Attack: an attacker leaves a dust swap matured and unsettled for one bucket-ring cycle,
///         then opens a whale that locks nearly the whole pool in the recycled slot, on the side that
///         loses (reference 10% vs base 1%, never changed). Liquidating the whale with the dust as a
///         matured survivor routes PoolInternalsLib.vestSettlementJump to its fallback. A worst-case
///         fallback (seized collateral + the whale's backing) reserved ~the whole pool, flooring the
///         adapter's NAV; the attacker then deposited into the vault for >99% of its shares and
///         redeemed the incumbent's capital once the reserve dripped back. The fallback now marks the
///         whale on its own, which is already at its collateral cap, so nothing is withheld.
contract MarketAdapterLiquidationVestCaptureTest is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;
    bytes32 internal mkt;
    bytes32 internal fmkt;

    uint64 internal constant LEV = 1e18;
    uint32 internal constant TERM = 90 days;
    uint32 internal constant INTERVAL = 15 days;
    uint8 internal constant NBUCKETS = 11;
    int256 internal constant REF_RATE = 0.10e18;
    int256 internal constant BASE_RATE = 0.01e18;
    uint256 internal constant LIQ_DELAY = 15 days;

    uint256 internal constant DUST = 1_000_000; // 1 USDC
    uint256 internal constant POOL_AMT = 2_000_000e6;
    uint256 internal constant DEPOSIT = 2_000_000e6;
    uint256 internal constant START = 20_000_000e6;

    uint256 internal base;
    uint256 internal cycle;

    MockVaultV2 internal vault;
    KairosMarketAdapter internal adapter;

    address internal vaultOwner = makeAddr("vaultOwner");
    address internal allocator = makeAddr("allocator");
    address internal incumbent = makeAddr("incumbent");
    address internal attacker = makeAddr("attacker");

    function setUp() public override {
        super.setUp();
        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();
        refO.setValue(REF_RATE);
        baseO.setValue(BASE_RATE);
        baseO.setCompoundedQuote(true);
        floatBaseO.setValue(BASE_RATE);
        rpO.setValue(0);

        (mkt, fmkt) = swapCore.createMarket(
            address(refO),
            address(baseO),
            address(floatBaseO),
            address(token),
            LEV,
            TERM,
            0,
            0.7e18,
            0,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            NBUCKETS,
            INTERVAL,
            address(rpO),
            address(rpO),
            false,
            1,
            Types.RateConvention.Cumulative,
            0,
            false,
            address(0),
            0,
            type(uint256).max
        );

        base = ((block.timestamp / uint256(INTERVAL)) + 1) * uint256(INTERVAL);
        cycle = uint256(NBUCKETS) * uint256(INTERVAL);
        vm.warp(base);
        swapCore.updateMarketRateIndex(fmkt);

        vault = new MockVaultV2(vaultOwner, address(token));
        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vm.stopPrank();

        KairosMarketAdapterFactory factory = new KairosMarketAdapterFactory(address(swapCore));
        vm.prank(vaultOwner);
        adapter = KairosMarketAdapter(factory.createAdapter(address(vault), address(token), fmkt));

        vm.startPrank(vaultOwner);
        vault.addAdapter(address(adapter));
        vault.setNavInclusive(true); // totalAssets = idle + Σ adapter.realAssets(), no maxRate lag
        vault.setTrackAllocations(true);
        vm.stopPrank();

        token.mint(incumbent, POOL_AMT);
        vm.startPrank(incumbent);
        token.approve(address(vault), POOL_AMT);
        vault.deposit(POOL_AMT, incumbent);
        vm.stopPrank();
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fmkt, uint256(0)), POOL_AMT);

        token.mint(attacker, START);
        vm.startPrank(attacker);
        token.approve(address(swapCore), type(uint256).max);
        token.approve(address(vault), type(uint256).max);
        vm.stopPrank();
    }

    function _buyAs(address buyer, uint256 notional) internal returns (bytes32) {
        vm.prank(buyer);
        return swapCore.buySwap(fmkt, notional, buyer, type(int256).max, 0, type(uint256).max);
    }

    function _maxNotional(uint256 available) internal pure returns (uint256 n) {
        n = SwapFormulas.calculateAvailableLiquidity(available, BASE_RATE, TERM, LEV);
        while (n > 0 && SwapFormulas.calculateLPCollateral(n, BASE_RATE, TERM, LEV) > available) {
            n -= 1e6;
        }
    }

    function _bucketOf(bytes32 id) internal view returns (uint256) {
        (, , , , , , int256 baseRate, , uint256 entryTs, , , , , ) = swapCore.swapPositions(id);
        return Utils.getBucketId(entryTs, baseRate, INTERVAL, NBUCKETS, Types.RateConvention.Cumulative);
    }

    function _settle(bytes32 id) internal {
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = id;
        swapCore.makePayment(ids);
    }

    function _poolCollateral() internal view returns (uint256 c) {
        (, c, ) = swapCore.getPoolMetrics(fmkt);
    }

    function test_recycledSlotLiquidation_cannotFloorAdapterNav() public {
        uint256 bal0 = token.balanceOf(attacker);

        bytes32 dust = _buyAs(attacker, DUST);
        vm.warp(base + cycle);
        swapCore.updateMarketRateIndex(fmkt);

        // Positive control: the dust sits matured-unsettled at the queue head (LP entry is gated).
        _mintAndApprove(lp3, 1_000e6);
        vm.expectRevert(Errors.E415.selector);
        vm.prank(lp3);
        swapCore.supplyCollateral(fmkt, 1_000e6, lp3, 0);

        bytes32 whale = _buyAs(attacker, _maxNotional(swapCore.totalLPAvailableCollateral(fmkt)));
        assertEq(_bucketOf(whale), _bucketOf(dust), "whale must recycle into the dust's slot");

        uint256 liqTime = base + cycle + LIQ_DELAY;
        vm.warp(liqTime);
        swapCore.updateMarketRateIndex(fmkt);
        uint256 navBefore = adapter.realAssets();
        vm.prank(attacker);
        swapCore.liquidateSwap(whale);
        _settle(dust);

        uint256 reserve = swapCore.vestingOutstanding(fmkt);
        uint256 navAfter = adapter.realAssets();
        emit log_named_uint("pool collateral after liquidation", _poolCollateral());
        emit log_named_uint("vesting reserve after liquidation", reserve);
        emit log_named_uint("adapter NAV before liquidation", navBefore);
        emit log_named_uint("adapter NAV after liquidation", navAfter);

        assertEq(reserve, 0, "the whale was already marked at its collateral cap");
        assertGe(navAfter, navBefore, "adapter NAV must not step down at the liquidation");
        assertGt(
            swapCore.getVirtualSharePrice(fmkt, Types.PriceMode.Conservative),
            Utils.MIN_SHARE_PRICE * 1000,
            "adapter price basis must not sit at the floor"
        );

        // The attacker's vault deposit now prices at full NAV, so it buys no one else's capital.
        vm.prank(attacker);
        uint256 entrantShares = vault.deposit(DEPOSIT, attacker);
        assertLt(entrantShares, vault.totalSupply() * 60 / 100, "entrant must not mint a dominant share");

        vm.warp(liqTime + 30 days + 1);
        vm.roll(block.number + 1);
        vm.prank(attacker);
        vault.forceDeallocate(
            address(adapter), abi.encode(uint8(0), fmkt, uint256(0), false), _poolCollateral(), attacker
        );
        vm.prank(attacker);
        vault.redeem(entrantShares, attacker, attacker);
        uint256 incumbentShares = vault.balanceOf(incumbent);
        vm.prank(incumbent);
        uint256 incumbentOut = vault.redeem(incumbentShares, incumbent, incumbent);

        int256 attackerPnl = int256(token.balanceOf(attacker)) - int256(bal0);
        emit log_named_int("attacker net P&L", attackerPnl);
        emit log_named_uint("incumbent redemption", incumbentOut);

        // The seized whale collateral stays with the LPs who were exposed to it.
        assertLt(attackerPnl, 0, "attacker must not profit");
        assertGe(incumbentOut, POOL_AMT, "incumbent must not lose principal");
    }
}
