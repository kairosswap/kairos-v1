// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/interfaces/Types.sol";
import "../../contracts/lib/Errors.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

/// @title MarketAdapterVaultDilutionEndToEndTest
/// @notice End-to-end reproduction of the finding's headline economic PoC, at the VAULT-share layer
///         (not just the adapter layer), using a Morpho-faithful mock: `MockVaultV2.navInclusive`
///         makes totalAssets() = idle cash + Σ adapter.realAssets(), so vault deposits and
///         redemptions price against the adapters' mark-to-market NAV exactly as real Morpho Vault V2
///         does. The mock recognizes adapter uplift INSTANTLY (no maxRate lag) — the most favorable
///         case for a deposit-side attacker, since maxRate only delays recognition.
///
///         The finding claims: an entrant deposits after a favorable rate move against the
///         accrued-only (conservative) NAV, then redeems the fair uplift, and its profit equals an
///         incumbent vault shareholder's loss (a zero-sum transfer). These tests run the full
///         deposit → (attack) → redeem cycle and measure both parties' P&L.
contract MarketAdapterVaultDilutionEndToEndTest is BaseTest {
    uint256 internal constant SETUP_TIME = 1_900_000_000;
    uint32 internal constant LONG_TERM = 30 days;
    uint32 internal constant LONG_BUCKET_INTERVAL = 5 days; // >= LONG_TERM/7 (E729)
    uint32 internal constant LONG_NUM_BUCKETS = 12; // 12*3d >= term + interval (E705)
    uint256 internal constant ELAPSED = 2 days;
    uint256 internal constant DEPOSIT = 1_000_000e6; // each vault depositor
    uint256 internal constant CO_LP = 1_000_000e6; // direct Kairos co-LP
    uint256 internal constant NOTIONAL = 100_000_000e6;

    MockVaultV2Factory internal vaultFactory;
    MockVaultV2 internal vault;
    KairosMarketAdapterFactory internal adapterFactory;
    KairosMarketAdapter internal adapter;

    address internal vaultOwner;
    address internal allocator;
    address internal incumbent; // vault shareholder present before the move
    address internal entrant; // deposits after the favorable move — the finding's attacker

    bytes32 internal mktId;

    function setUp() public override {
        vm.warp(SETUP_TIME);
        super.setUp();

        (mktId, ) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle),
            address(floatingBaseSwapRateOracle),
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            LONG_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            LONG_NUM_BUCKETS,
            LONG_BUCKET_INTERVAL,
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

        vaultOwner = makeAddr("vaultOwner");
        allocator = makeAddr("allocator");
        incumbent = makeAddr("incumbent");
        entrant = makeAddr("entrant");

        vaultFactory = new MockVaultV2Factory();
        // NOTE: no pre-seed of vault cash — depositors bring all capital so share pricing is clean.
        vault = MockVaultV2(vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("dilute-e2e")));

        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vm.stopPrank();

        adapterFactory = new KairosMarketAdapterFactory(address(swapCore));
        vm.prank(vaultOwner);
        adapter = KairosMarketAdapter(adapterFactory.createAdapter(address(vault), address(token), mktId));

        vm.startPrank(vaultOwner);
        vault.addAdapter(address(adapter));
        vault.setNavInclusive(true); // Morpho-faithful realAssets()-based share pricing
        vm.stopPrank();
    }

    function _deposit(address who, uint256 amount) internal returns (uint256 shares) {
        token.mint(who, amount);
        vm.prank(who);
        token.approve(address(vault), amount);
        vm.prank(who);
        shares = vault.deposit(amount, who);
    }

    function _allocate(uint256 amount) internal {
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(mktId, uint256(0)), amount);
    }

    function _deallocate(uint256 amount) internal {
        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(0), mktId, uint256(0), false), amount);
    }

    /// Bring the book to: incumbent capital working in Kairos, a healthy open BUY_FIXED swap, and a
    /// favorable rate move (5% -> 3% forward) that lifts the fair mark above the conservative NAV.
    function _incumbentInThenFavorableMove() internal returns (bytes32 swapId) {
        // Incumbent deposits and their capital is put to work in the Kairos pool.
        _deposit(incumbent, DEPOSIT);
        _allocate(DEPOSIT);
        _supplyCollateral(lp1, mktId, CO_LP); // direct co-LP so the adapter is never the last LP

        swapId = _buySwap(buyer1, mktId, NOTIONAL);
        _advanceTimeAndIndex(ELAPSED);
        swapCore.updateMarketRateIndex(mktId);
        baseSwapRateOracle.setTenorRate(LONG_TERM - ELAPSED, 0.03e18); // favorable move
        vm.roll(block.number + 1);
    }

    /// The finding's core claim, tested at the vault layer: after the favorable move, an entrant
    /// deposits against the conservative NAV and then immediately tries to realize the fair uplift by
    /// force-deallocating the adapter and redeeming. If the claim held, the entrant would redeem more
    /// than it deposited and the incumbent would lose the difference. It does not: the force-dealloc
    /// burns at the conservative mark (no uplift reaches idle cash), so an instant round-trip returns
    /// the deposit (minus the penalty the finding assumes) and the incumbent is untouched.
    function test_entrantDepositForceDeallocRedeem_extractsNothing() public {
        _incumbentInThenFavorableMove();

        uint256 navBefore = vault.totalAssets();
        uint256 fairShare =
            swapCore.getLpShares(mktId, address(adapter)) *
                swapCore.getVirtualSharePrice(mktId, Types.PriceMode.Fair) /
                WAD;
        emit log_named_uint("adapter realAssets (conservative NAV)", adapter.realAssets());
        emit log_named_uint("adapter FAIR value (finding's target)", fairShare);

        // Entrant deposits at the post-move conservative NAV.
        uint256 entrantShares = _deposit(entrant, DEPOSIT);

        // Attack: permissionlessly force-deallocate the adapter's position to idle vault cash, then
        // redeem. forceDeallocate burns Kairos shares at getPoolBurnPrice == conservative, so the
        // cash that lands is conservative-valued — the fair uplift never materializes.
        uint256 pull = adapter.realAssets() / 2; // partial, well within the position
        vm.prank(entrant);
        vault.forceDeallocate(address(adapter), abi.encode(uint8(0), mktId, uint256(0), false), pull, entrant);

        uint256 entrantOut = _redeemAll(entrant, entrantShares);
        int256 entrantPnl = int256(entrantOut) - int256(DEPOSIT);

        emit log_named_int("entrant P&L (deposit -> forceDealloc -> redeem)", entrantPnl);
        // No extraction: the entrant cannot end up ahead by round-tripping the conservative mark.
        // (Dust-level rounding only; certainly far below the 27,043 the finding claims.)
        assertLt(entrantPnl, int256(1e6), "entrant extracts no fair uplift via forceDeallocate");
        // And totalAssets is conserved across the forced move — no uplift entered the vault.
        assertApproxEqAbs(vault.totalAssets(), navBefore, 2, "forced deallocation conserves vault NAV");
    }

    /// The accrual variant CONFIRMS the finding. The entrant does NOT force anything — it deposits at
    /// the conservative NAV after the favorable move and simply holds while the swap runs to
    /// settlement, then redeems. Because the vault priced its entry at the conservative mark (which
    /// excludes the already-present fair uplift), the entrant buys vault shares below the holdings'
    /// true forward value and captures a pro-rata slice of that uplift as it crystallizes — directly
    /// out of the incumbent's pocket. Measured against the counterfactual where the entrant never
    /// showed up, the transfer is exactly zero-sum: entrant gain == incumbent loss.
    ///
    /// `entrantAllocated` optionally routes the entrant's fresh deposit into Kairos too (at the mint
    /// price), to check whether deploying the capital neutralizes the dilution. It does not.
    function _entrantHoldThroughSettlement(bool entrantAllocated)
        internal
        returns (int256 incumbentDelta, int256 entrantPnl)
    {
        // ---- Counterfactual run: incumbent alone, no entrant ----
        uint256 incumbentSolo = _runToSettlementAndRedeemIncumbentOnly();

        // ---- Rebuild identical state, now WITH an entrant depositing after the move ----
        setUp();
        bytes32 swapId = _incumbentInThenFavorableMove();
        uint256 incShares = vault.balanceOf(incumbent);

        uint256 entrantShares = _deposit(entrant, DEPOSIT);
        if (entrantAllocated) {
            _allocate(DEPOSIT); // deploy the fresh capital at the Kairos mint price
            vm.roll(block.number + 1); // clear the 1-block deposit/withdraw lock
        }

        // Run the swap to expiry and settle — the projection crystallizes at its true value.
        _settleToExpiry(swapId);
        _deallocateAll(); // free cash for redemptions at the honest post-settlement price

        uint256 incWith = _redeemAll(incumbent, incShares);
        uint256 entrantOut = _redeemAll(entrant, entrantShares);

        incumbentDelta = int256(incWith) - int256(incumbentSolo);
        entrantPnl = int256(entrantOut) - int256(DEPOSIT);

        emit log_named_uint("incumbent redeem (solo, no entrant)", incumbentSolo);
        emit log_named_uint("incumbent redeem (with entrant)", incWith);
        emit log_named_int("incumbent delta caused by entrant", incumbentDelta);
        emit log_named_int("entrant P&L", entrantPnl);
    }

    /// Entrant's fresh capital left idle in the vault (finding's canonical framing).
    function test_entrantHoldThroughSettlement_dilutesIncumbent_idle() public {
        (int256 incumbentDelta, int256 entrantPnl) = _entrantHoldThroughSettlement(false);

        // Finding CONFIRMED: a real, positive extraction that is exactly the incumbent's loss.
        assertGt(entrantPnl, int256(1e9), "entrant profits from the pre-deposit fair uplift");
        assertApproxEqAbs(entrantPnl, -incumbentDelta, 2, "zero-sum: entrant gain == incumbent loss");
    }

    /// Entrant's fresh capital deployed into Kairos at the mint price — does NOT neutralize it; if
    /// anything the entrant extracts MORE (here ~8,100 vs ~6,076 idle), because the dilution now also
    /// falls on the direct co-LP, not only the incumbent vault shareholder. So the incumbent's loss
    /// (~4,050) is smaller than the entrant's gain, the remainder coming out of the co-LP.
    function test_entrantHoldThroughSettlement_dilutesIncumbent_allocated() public {
        (int256 incumbentDelta, int256 entrantPnl) = _entrantHoldThroughSettlement(true);

        assertGt(entrantPnl, int256(1e9), "deploying the entrant's capital does not remove the dilution");
        assertLt(incumbentDelta, int256(0), "incumbent is still diluted");
        // Not strictly zero-sum vs the incumbent alone: the co-LP absorbs the rest of the transfer.
        assertGt(entrantPnl, -incumbentDelta, "entrant extracts from the co-LP too, not just the incumbent");
    }

    // ── helpers for the counterfactual / settlement flow ──────────────────────

    function _runToSettlementAndRedeemIncumbentOnly() internal returns (uint256 incumbentOut) {
        bytes32 swapId = _incumbentInThenFavorableMove();
        uint256 incShares = vault.balanceOf(incumbent);
        _settleToExpiry(swapId);
        _deallocateAll();
        incumbentOut = _redeemAll(incumbent, incShares);
    }

    function _settleToExpiry(bytes32 swapId) internal {
        // Advance past expiry, snapshot the index, and settle the swap.
        vm.warp(SETUP_TIME + LONG_TERM + 1);
        swapCore.updateMarketRateIndex(mktId);
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        swapCore.makePayment(ids);
    }

    function _deallocateAll() internal {
        uint256 val = adapter.realAssets();
        if (val > 0) _deallocate(val);
    }

    function _redeemAll(address who, uint256 shares) internal returns (uint256 out) {
        vm.prank(who);
        out = vault.redeem(shares, who, who);
    }
}
