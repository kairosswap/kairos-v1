// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/lib/Errors.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

/// @title ExpiredViewOracleStaleLivenessTest
/// @notice Companion to IdlePoolVirtualPriceStaleOracleTest, covering the wound-down-but-unsettled
///         window rather than the idle pool. When every unsettled swap has expired and is bracketed
///         by a stored post-maturity snapshot, computeVirtualSharePrice can settle it virtually from
///         getIndexAt history alone — there is no remaining active notional to mark, so a current
///         reference index is never needed. getPoolSharePriceVirtual (and the Morpho adapter's
///         realAssets() NAV read layered on it) therefore stay answerable during a reference-oracle
///         outage, instead of reverting on an up-front getFreshIndex the result never consumed.
///
///         The bypass is strictly scoped to "stored history is sufficient". The moment the math
///         genuinely needs a current index — an expired swap with no post-maturity snapshot, or any
///         active (unexpired) notional — the read still loads the index and still reverts on an
///         outage. We never price off a stale index; we only skip a read we don't use.
contract ExpiredViewOracleStaleLivenessTest is BaseTest {
    /// @dev MIN_SNAPSHOT_GAP in RateIndexLib. A snapshot younger than this is treated as
    ///      overwrite-pending by hasSnapshotAtOrAfter, so we warp past it before reading to make
    ///      the post-maturity snapshot a stable bracket.
    uint256 internal constant DEDUP_GAP = 12;

    MockVaultV2Factory internal vaultFactory;
    MockVaultV2 internal vault;
    KairosMarketAdapterFactory internal adapterFactory;
    KairosMarketAdapter internal adapter;

    address internal vaultOwner;
    address internal allocator;

    function setUp() public override {
        super.setUp();

        vaultOwner = makeAddr("vaultOwner");
        allocator = makeAddr("allocator");

        vaultFactory = new MockVaultV2Factory();
        vault = MockVaultV2(vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("salt1")));

        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vm.stopPrank();

        adapterFactory = new KairosMarketAdapterFactory(address(swapCore));
        vm.prank(vaultOwner);
        adapter = KairosMarketAdapter(adapterFactory.createAdapter(address(vault), address(token), fixedMarketId));
        vm.prank(vaultOwner);
        vault.addAdapter(address(adapter));

        token.mint(address(vault), 10_000_000e6);
    }

    function _locked() internal view returns (uint256 locked) {
        (, , locked) = _getPoolMetrics(fixedMarketId);
    }

    /// @dev Expire the open swap, write a post-maturity snapshot while the oracle is healthy, then
    ///      warp past the dedup window so the snapshot is a stable bracket. The swap is left
    ///      unsettled, so lockedCollateral stays > 0 and the pool is NOT idle.
    function _expireAndBracket() internal {
        _advanceTime(DEFAULT_SWAP_TERM + 1);
        swapCore.updateMarketRateIndex(fixedMarketId); // snapshot at expiry+1, oracle healthy
        _advanceTime(DEDUP_GAP + 1); // clear the overwrite-pending window
    }

    // ── getPoolSharePriceVirtual ────────────────────────────────────────

    function test_virtualPrice_expiredBracketed_oracleDown_staysLive() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        _buySwap(buyer1, fixedMarketId, 100_000e6);
        _expireAndBracket();

        assertGt(_locked(), 0, "setup: expired swap is unsettled, so the pool is not idle");

        // With a healthy oracle the all-expired-bracketed path already prices from stored
        // snapshots and never reads the oracle. Killing it must leave the value untouched.
        uint256 priceHealthy = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);

        referenceRateOracle.setShouldRevert(true);

        // Before the fix this reverted: getFreshIndex was read up front, even though the bracketed
        // virtual settlement below never consumes it.
        uint256 priceDown = swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);
        assertEq(priceDown, priceHealthy, "bracketed virtual price must be oracle-free and unchanged");
    }

    function test_virtualPrice_expiredUnbracketed_oracleDown_reverts() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        _buySwap(buyer1, fixedMarketId, 100_000e6);

        // Expire WITHOUT writing a post-maturity snapshot — the expiry is not bracketed.
        _advanceTime(DEFAULT_SWAP_TERM + 1);
        assertGt(_locked(), 0, "setup: expired swap is unsettled");

        referenceRateOracle.setShouldRevert(true);

        // Unbracketed expiry needs a current index to extrapolate the virtual settlement point, so
        // the read happens and the outage reverts. The bypass never falls back to stale pricing.
        vm.expectRevert("Oracle reverted");
        swapCore.getVirtualSharePrice(fixedMarketId, Types.PriceMode.Fair);
    }

    // ── KairosMarketAdapter.realAssets() (Morpho NAV path) ──────────────

    function test_realAssets_expiredBracketed_oracleDown_staysLive() public {
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), 1_000_000e6);

        _buySwap(buyer1, fixedMarketId, 100_000e6);
        _expireAndBracket();

        assertGt(_locked(), 0, "setup: expired swap is unsettled, so the pool is not idle");

        uint256 navHealthy = adapter.realAssets();
        assertGt(navHealthy, 0, "setup: adapter holds LP value");

        referenceRateOracle.setShouldRevert(true);

        // The vault aggregates realAssets() across adapters with no try/catch, so a revert here
        // would freeze deposits/withdrawals for the whole vault. The bracketed path keeps NAV
        // answerable through the outage.
        uint256 navDown = adapter.realAssets();
        assertEq(navDown, navHealthy, "adapter NAV must survive the outage unchanged");
    }
}
