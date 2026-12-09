// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import { VirtualShareLib } from "../../contracts/lib/VirtualShareLib.sol";
import "../../contracts/interfaces/Types.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

/// @title MarketAdapterVestGuardDecimalsTest
/// @notice The vest-cap forceDeallocate dust tolerance is a WAD-relative band
///         (`entryPrice / VEST_DUST_TOLERANCE_DENOM`), so the band itself is decimals-independent —
///         share price is normalized to WAD regardless of token decimals. Rounding dust, however,
///         scales with `1/totalShares` = `1/(tokens * 10^decimals)`: MORE decimals => more shares =>
///         SMALLER dust => MORE band headroom. So 18-decimal (WETH-like) is the *easy* case and
///         low-decimal, high-unit-value collateral (cbBTC-like, 8 decimals) is the *tight* case.
///
///         The 6-decimal case is covered in MarketAdapterVestGuard.t.sol. These tests confirm the
///         same behavior empirically at 18 and 8 decimals: (1) an at-par onboarding's rounding-dust
///         nudge lands inside the band, so the permissionless escape hatch stays OPEN and the burn is
///         still capped; (2) a real oracle-driven surplus beyond the band is still BLOCKED.
contract MarketAdapterVestGuardDecimalsTest is BaseTest {
    uint256 internal constant SETUP_TIME = 1_900_000_000;
    uint256 internal constant VEST = 12 hours;
    uint256 internal constant DENOM = VirtualShareLib.VEST_DUST_TOLERANCE_DENOM;

    MockVaultV2Factory internal vaultFactory;
    KairosMarketAdapterFactory internal adapterFactory;

    TestERC20 internal token18;
    TestERC20 internal token8;
    bytes32 internal marketId18;
    bytes32 internal marketId8;

    address internal vaultOwner;
    address internal allocator;
    address internal rando;

    function setUp() public override {
        vm.warp(SETUP_TIME);
        super.setUp();

        vaultOwner = makeAddr("vaultOwner");
        allocator = makeAddr("allocator");
        rando = makeAddr("rando");

        vaultFactory = new MockVaultV2Factory();
        adapterFactory = new KairosMarketAdapterFactory(address(swapCore));

        token18 = new TestERC20("Test kETH", "kETH", 18);
        (marketId18, ) = _createMarket(token18);
        token8 = new TestERC20("Test kBTC", "kBTC", 8);
        (marketId8, ) = _createMarket(token8);
    }

    // ── helpers ───────────────────────────────────────────────────────────

    function _createMarket(TestERC20 tkn) internal returns (bytes32 fixedId, bytes32 floatingId) {
        return swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(tkn),
            DEFAULT_LIQ_THRESHOLD,
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    function _mintApprove(TestERC20 tkn, address user, uint256 amt) internal {
        tkn.mint(user, amt);
        vm.prank(user);
        tkn.approve(address(swapCore), amt);
    }

    function _supply(TestERC20 tkn, address lp, bytes32 mkt, uint256 amt) internal {
        _mintApprove(tkn, lp, amt);
        vm.prank(lp);
        swapCore.supplyCollateral(mkt, amt, lp, 0);
    }

    function _buy(TestERC20 tkn, address buyer, bytes32 mkt, uint256 notional) internal returns (bytes32) {
        _mintApprove(tkn, buyer, notional);
        vm.prank(buyer);
        return swapCore.buySwap(mkt, notional, buyer, type(int256).max, 0, type(uint256).max);
    }

    /// @dev Deploys a vault + adapter for `tkn`/`mkt` and returns the adapter.
    function _newAdapter(TestERC20 tkn, bytes32 mkt) internal returns (MockVaultV2 vault, KairosMarketAdapter adapter) {
        vault = MockVaultV2(vaultFactory.createVaultV2(vaultOwner, address(tkn), keccak256(abi.encode(mkt))));
        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vm.stopPrank();
        vm.prank(vaultOwner);
        adapter = KairosMarketAdapter(adapterFactory.createAdapter(address(vault), address(tkn), mkt));
        vm.prank(vaultOwner);
        vault.addAdapter(address(adapter));
        tkn.mint(address(vault), 100_000_000 * (10 ** uint256(tkn.decimals())));
    }

    function _withdraw(bytes32 mkt) internal pure returns (bytes memory) {
        return abi.encode(uint8(0), mkt, uint256(0), false);
    }

    function _allocate(MockVaultV2 vault, KairosMarketAdapter adapter, bytes32 mkt, uint256 amt) internal {
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(mkt, uint256(0)), amt);
    }

    // ── in-band: at-par onboarding keeps the escape hatch open, at any decimals ──

    /// @dev Onboards `adapter` at a NON-round price (co-LP + one settled swap), then asserts the
    ///      floor-mint's dust nudge lands inside the band and the permissionless partial exit
    ///      succeeds while the burn is still capped.
    function _assertInBandExitAllowed(TestERC20 tkn, bytes32 mkt) internal {
        (MockVaultV2 vault, KairosMarketAdapter adapter) = _newAdapter(tkn, mkt);
        uint256 unit = 10 ** uint256(tkn.decimals());

        _supply(tkn, lp1, mkt, 1_000_000 * unit);
        bytes32 swapId = _buy(tkn, buyer1, mkt, 100_000 * unit);
        _advanceTime(uint256(DEFAULT_SWAP_TERM) + 1);
        _advanceTimeAndIndex(0);
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        swapCore.makePayment(ids);

        _allocate(vault, adapter, mkt, 1_000_000 * unit);
        vm.roll(block.number + 1);

        Types.LpPosition memory pos = swapCore.getLpPosition(mkt, address(adapter));
        uint256 price = swapCore.getPoolSharePrice(mkt);
        // The decimals-relevant invariant: the floor-mint's rounding dust stays within the band.
        // At high decimals (18) the dust is sub-wei and the price does not move at all (nudge == 0),
        // so the flip never even occurs; at low decimals (8) there is a measurable nudge, but still
        // within the band. Either way the surplus above entryPrice never exceeds the band.
        uint256 nudge = price - pos.entryPrice;
        emit log_named_uint("onboarding dust nudge (wei of WAD price)", nudge);
        emit log_named_uint("band width (wei of WAD price)", pos.entryPrice / DENOM);
        assertLe(nudge, pos.entryPrice / DENOM, "onboarding dust nudge is within the band at these decimals");

        // Escape hatch open (would revert under the strict guard when a nudge exists).
        vm.recordLogs();
        vm.prank(rando);
        vault.forceDeallocate(address(adapter), _withdraw(mkt), 50_000 * unit, rando);

        // When a nudge did lift the price above entryPrice, the burn must still be capped there —
        // the tolerance lifts the block, never the cap. (No nudge ⇒ no cap to apply.)
        if (nudge > 0) {
            Vm.Log[] memory logs = vm.getRecordedLogs();
            bytes32 sig =
                keccak256("CollateralTokenWithdrawn(bytes32,address,address,address,uint256,uint256,uint256,bool)");
            bool capApplied;
            uint256 burnPrice;
            for (uint256 i; i < logs.length; i++) {
                if (logs[i].topics[0] == sig) {
                    (, , , , burnPrice, capApplied) =
                        abi.decode(logs[i].data, (address, address, uint256, uint256, uint256, bool));
                }
            }
            assertTrue(capApplied, "in-band forced exit is still capped");
            assertEq(burnPrice, pos.entryPrice, "burn priced at the capped entryPrice");
        }
    }

    function test_inBandExitAllowed_18dec() public {
        _assertInBandExitAllowed(token18, marketId18);
    }

    function test_inBandExitAllowed_8dec() public {
        _assertInBandExitAllowed(token8, marketId8);
    }

    // ── beyond-band: a real oracle-driven surplus is still blocked, at any decimals ──

    function _assertRealSurplusBlocked(TestERC20 tkn, bytes32 mkt) internal {
        (MockVaultV2 vault, KairosMarketAdapter adapter) = _newAdapter(tkn, mkt);
        uint256 unit = 10 ** uint256(tkn.decimals());

        _allocate(vault, adapter, mkt, 1_000_000 * unit); // adapter first LP: entryPrice = WAD
        _supply(tkn, lp1, mkt, 1_000_000 * unit); // co-LP
        _buy(tkn, buyer1, mkt, 100_000 * unit); // active swap
        _setOracleRate(referenceRateOracle, 0.001e18); // BUY_FIXED: price UP, real surplus
        _advanceTime(1 hours);
        vm.roll(block.number + 1);

        Types.LpPosition memory pos = swapCore.getLpPosition(mkt, address(adapter));
        uint256 price = swapCore.getPoolSharePrice(mkt);
        assertGt(price - pos.entryPrice, pos.entryPrice / DENOM, "surplus is beyond the band (real vested gain)");

        vm.prank(rando);
        vm.expectRevert(Errors.E420.selector);
        vault.forceDeallocate(address(adapter), _withdraw(mkt), 50_000 * unit, rando);
    }

    function test_realSurplusBlocked_18dec() public {
        _assertRealSurplusBlocked(token18, marketId18);
    }

    function test_realSurplusBlocked_8dec() public {
        _assertRealSurplusBlocked(token8, marketId8);
    }

    // ── the genuinely tight case: a SMALL low-decimal, high-unit-value pool ──

    /// @notice Dust scales with `1/base_units`, so the worst case is few base units: a small pool of
    ///         a high-value low-decimal token (a couple of cbBTC). Here one onboarding's dust can
    ///         approach or exceed the band. This pins the SAFETY invariant either way — if the nudge
    ///         stays in-band the hatch is open and the burn is capped; if the dust overshoots the
    ///         band the flip simply re-appears (exit blocked), degrading to the strict guard and
    ///         forfeiting nothing. Effectiveness may lapse at this scale; safety does not.
    function test_smallCbBtcPool_safeEitherWay() public {
        (MockVaultV2 vault, KairosMarketAdapter adapter) = _newAdapter(token8, marketId8);
        uint256 unit = 1e8; // 8 decimals
        uint256 pool = 2 * unit; // ~2 cbBTC — a small, realistic high-value pool (few base units)

        _supply(token8, lp1, marketId8, pool);
        bytes32 swapId = _buy(token8, buyer1, marketId8, pool / 10);
        _advanceTime(uint256(DEFAULT_SWAP_TERM) + 1);
        _advanceTimeAndIndex(0);
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        swapCore.makePayment(ids);

        _allocate(vault, adapter, marketId8, pool);
        vm.roll(block.number + 1);

        Types.LpPosition memory pos = swapCore.getLpPosition(marketId8, address(adapter));
        uint256 nudge = swapCore.getPoolSharePrice(marketId8) - pos.entryPrice;
        uint256 band = pos.entryPrice / DENOM;
        emit log_named_uint("small-cbBTC-pool dust nudge (wei)", nudge);
        emit log_named_uint("band width (wei)", band);

        uint256 amt = pool / 4;
        if (nudge > band) {
            // Dust overshot the band on this tiny pool: the flip re-appears — but that is SAFE, it
            // is exactly the strict-guard behavior (blocked), so nothing is forfeited.
            vm.prank(rando);
            vm.expectRevert(Errors.E420.selector);
            vault.forceDeallocate(address(adapter), _withdraw(marketId8), amt, rando);
        } else {
            // Still in-band: hatch open, and any surplus burn is capped at entryPrice.
            vm.prank(rando);
            vault.forceDeallocate(address(adapter), _withdraw(marketId8), amt, rando);
        }
    }
}
