// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";
import "../../contracts/v1.1/interfaces/morpho/IVaultV2.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Boundary suite for the withdraw-side value-conservation guard
///         (SwapCore E422, raised in VirtualShareLib.withdraw).
///
///         This is the coverage the guard never had. Its deposit-side twin has
///         MarketAdapterAllocateValueLeak.t.sol, including an exact threshold sweep; the withdraw
///         side had only two hand-picked scenarios asserting the error fires on a dust amount and
///         does not fire on a 50,000e6 one — two points bracketing the threshold across six orders
///         of magnitude, pinning nothing.
///
///         Everything here goes through the REAL path: MockVaultV2.forceDeallocate() →
///         KairosMarketAdapter.deallocate() → SwapCore.withdrawCollateral(). That matters because
///         DbgRoundingLeakDenomCalibration deliberately bypasses the adapter (the only way to
///         observe amounts the live guard rejects) and re-implements the guard's arithmetic
///         alongside it. test_mirrorAgreesWithRealAdapter cross-validates that re-implementation,
///         so the probe's conclusions can be trusted.
///
///         The threshold, derived and measured in that probe: the maximal exit burns the whole
///         position, so `sharesAfter == 0`, the POST-withdrawal co-LP fraction
///         `othersShares / poolSharesAfter` is exactly 1, and `leak * denom <= assets` becomes
///         `(s - 1) * denom <= (vaultShares - 1) * s + 1` for a share worth `s` atoms.
///
///         That is ~`vaultShares > denom` only while `denom` is small relative to `s`; the true
///         boundary sits about `denom/s` below `denom`. At the shipped withdraw denom (1e6), probed
///         here against a share worth s == 1e6 atoms, that offset is a WHOLE share — so this suite
///         uses the exact predicate `(s - 1) * denom <= maximalExit` (see `_maximalExitAdmitted`)
///         rather than the naive `shares > denom` form. That offset is precisely the effect the
///         shipped constant must be verified against, not rounded away; see
///         DbgRoundingLeakDenomCalibration.test_lawHoldsAtProposedThreshold.
contract MarketAdapterForceDeallocateLeakBoundaryTest is BaseTest {
    // Mirrors the adapter's private withdraw-side constant.
    uint256 internal constant MAX_WITHDRAW_ROUNDING_LEAK_DENOM = 1_000_000;

    // GAIN_RATE * GAIN_TERM == WAD * YEAR, so a fully-lost BUY_FIXED swap donates exactly its
    // notional to the pool — grows share price without minting shares.
    uint32 internal constant GAIN_TERM = 86400;
    int256 internal constant GAIN_RATE = 365e18;

    /// @dev Fixed anchor so multi-warp arithmetic is readable (block.timestamp would be inlined).
    uint256 internal constant SETUP_TIME = 1_800_000_000;

    /// @dev Past the 7-day upper bound on lpProfitVestSeconds, so forced exits price uncapped.
    uint256 internal constant VEST_CLEAR = 7 days + 1;

    /// @dev Explicit clock. `vm.warp(block.timestamp + X)` inside a loop reads a value the compiler
    ///      inlined from before the previous warp, so the seasoning rounds silently stop advancing
    ///      and settlement reverts E506. Tracking the timestamp in storage defeats that.
    uint256 internal nowTs;

    /// @dev Explicit block counter, for the same reason as `nowTs`: `vm.roll(block.number + 1)` in a
    ///      loop reads a stale inlined value, so the seasoning rounds stop advancing the block and
    ///      the allocate-then-withdraw sequence trips SwapCore's 1-block deposit lock (E413).
    uint256 internal nowBlock;

    MockVaultV2Factory internal vaultFactory;
    MockVaultV2 internal vault;
    KairosMarketAdapterFactory internal adapterFactory;

    address internal vaultOwner;
    address internal allocator;
    address internal rando;
    address internal incumbent;
    address internal seasonBuyer;

    function setUp() public override {
        nowTs = SETUP_TIME;
        vm.warp(nowTs);
        nowBlock = 1;
        vm.roll(nowBlock);
        super.setUp();

        vaultOwner = makeAddr("vaultOwner");
        allocator = makeAddr("allocator");
        rando = makeAddr("rando");
        incumbent = makeAddr("boundary-incumbent");
        seasonBuyer = makeAddr("boundary-season-buyer");

        vaultFactory = new MockVaultV2Factory();
        vault = MockVaultV2(vaultFactory.createVaultV2(vaultOwner, address(token), bytes32("salt1")));

        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vm.stopPrank();

        adapterFactory = new KairosMarketAdapterFactory(address(swapCore));
        token.mint(address(vault), 100_000_000e6);
    }

    // ── Market construction ───────────────────────────────────────────────────

    function _createGainMarket() internal returns (bytes32 fixedId) {
        MockOracle ref = new MockOracle();
        MockOracle fx = new MockOracle();
        MockOracle fl = new MockOracle();
        ref.setValue(0);
        fx.setValue(GAIN_RATE);
        fl.setValue(GAIN_RATE);

        (fixedId,) = swapCore.createMarket(
            address(ref), address(fx), address(fl), address(token),
            uint64(WAD), GAIN_TERM,
            0, 0.7e18, 0,
            false, 0, 0,
            DEFAULT_NUM_BUCKETS, DEFAULT_BUCKET_INTERVAL,
            address(0), address(0),
            false, uint88(1),
            Types.RateConvention.SpotRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), 0, type(uint256).max
        );
    }

    function _supplyAsset(address lp, bytes32 marketId, uint256 amount) internal {
        token.mint(lp, amount);
        vm.prank(lp);
        token.approve(address(swapCore), type(uint256).max);
        vm.prank(lp);
        swapCore.supplyCollateral(marketId, amount, lp, 0);
    }

    function _donateToPool(bytes32 marketId, uint256 gain) internal {
        token.mint(seasonBuyer, gain);
        vm.prank(seasonBuyer);
        token.approve(address(swapCore), type(uint256).max);
        vm.prank(seasonBuyer);
        bytes32 swapId = swapCore.buySwap(marketId, gain, seasonBuyer, type(int256).max, 0, type(uint256).max);
        nowTs += GAIN_TERM;
        vm.warp(nowTs);
        nowBlock += 1;
        vm.roll(nowBlock);
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        swapCore.makePayment(ids);
    }

    function _seasonUntil(bytes32 marketId, uint256 target) internal {
        for (uint256 i = 0; i < 64; ++i) {
            (, uint256 collateral, uint256 locked) = swapCore.getPoolMetrics(marketId);
            assertEq(locked, 0, "pool must be idle between seasoning rounds");
            if (collateral >= target) return;
            uint256 avail = swapCore.totalLPAvailableCollateral(marketId);
            uint256 gain = collateral < avail ? collateral : avail;
            if (gain == 0) gain = 1;
            uint256 remaining = target - collateral;
            if (gain > remaining) gain = remaining;
            _donateToPool(marketId, gain);
        }
        revert("seasoning did not reach target");
    }

    /// @dev A pool where one raw share is worth `shareValue` atoms, with `coLpShares` held by an
    ///      incumbent and `adapterShares` held by a freshly-created adapter wired to the vault.
    function _seasonedAdapter(uint256 shareValue, uint256 coLpShares, uint256 adapterShares)
        internal
        returns (KairosMarketAdapter adapter, bytes32 marketId)
    {
        marketId = _createGainMarket();
        _supplyAsset(incumbent, marketId, 1);
        _seasonUntil(marketId, shareValue);
        uint256 v = swapCore.getPoolBurnPrice(marketId) / WAD;
        assertEq(v, shareValue, "seasoning must land exactly on the target share value");

        if (coLpShares > 1) _supplyAsset(incumbent, marketId, (coLpShares - 1) * v);

        vm.prank(vaultOwner);
        adapter = KairosMarketAdapter(adapterFactory.createAdapter(address(vault), address(token), marketId));
        vm.prank(vaultOwner);
        vault.addAdapter(address(adapter));

        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(marketId, uint256(0)), adapterShares * v);
        assertEq(swapCore.getLpShares(marketId, address(adapter)), adapterShares, "adapter share count");

        nowBlock += 1;
        vm.roll(nowBlock);
        nowTs += VEST_CLEAR;
        vm.warp(nowTs);
    }

    function _withdrawData(bytes32 marketId) internal pure returns (bytes memory) {
        return abi.encode(uint8(0), marketId, uint256(0), false);
    }

    /// @dev The exit that maximizes the rounding excess: one atom above a whole-share multiple, so
    ///      the burn rounds up to `shares` while the payout covers only `shares - 1`.
    function _maximalExit(uint256 shares, uint256 shareValue) internal pure returns (uint256) {
        return (shares - 1) * shareValue + 1;
    }

    /// @dev Exact admit/refuse decision for the maximal-leak exit of a whole `shares`-sized adapter
    ///      position whose surviving pool is entirely co-LP (so the leaked fraction is 1). Mirrors
    ///      the guard on that exit: the excess is `s - 1`, the leaked slice is the whole excess, and
    ///      the request is `_maximalExit(shares, s)`, so it admits iff
    ///      `(s - 1) * denom <= _maximalExit(shares, s)`. Exact at every regime — in particular it
    ///      captures the ~denom/s boundary offset the naive `shares > denom` form drops once denom
    ///      approaches s (here denom == s == 1e6, so the offset is a full share).
    function _maximalExitAdmitted(uint256 shares, uint256 shareValue) internal pure returns (bool) {
        return (shareValue - 1) * MAX_WITHDRAW_ROUNDING_LEAK_DENOM <= _maximalExit(shares, shareValue);
    }

    // ══ The threshold, through the real vault → adapter → SwapCore path ══════

    /// @notice At or below the threshold, the leaking exit is refused. With denom == s == 1e6 the
    ///         boundary offset is a full share, so the last-refused position is `denom - 1` shares
    ///         (not `denom`); `_maximalExitAdmitted` pins that the chosen count is genuinely refused.
    function test_guardRefusesAtThreshold() public {
        uint256 shares = MAX_WITHDRAW_ROUNDING_LEAK_DENOM - 1;
        assertFalse(_maximalExitAdmitted(shares, 1e6), "chosen count must sit in the refused region");
        (KairosMarketAdapter adapter, bytes32 marketId) = _seasonedAdapter(1e6, 999_000, shares);

        vm.prank(rando);
        vm.expectRevert(Errors.E422.selector);
        vault.forceDeallocate(address(adapter), _withdrawData(marketId), _maximalExit(shares, 1e6), rando);
    }

    /// @notice The finding's EXACT reported request is now refused. Pre-fix (denom 1e3) a 1,000-share
    ///         adapter with a 999,000-share co-LP admitted a 999.001 USDC exit that ceil-burned all
    ///         1,000 shares and leaked 0.999 USDC. At the shipped withdraw denom (1e6) a 1,000-share
    ///         position is three orders of magnitude below the threshold, so that request reverts.
    ///         Runtime coverage of the number the real-Vault-V2 regression can only assert when the
    ///         artifact is present (MarketAdapterForceDeallocateLeakRealVault.t.sol).
    function test_findingExactRequestIsRefused() public {
        (KairosMarketAdapter adapter, bytes32 marketId) = _seasonedAdapter(1e6, 999_000, 1_000);

        vm.prank(rando);
        vm.expectRevert(Errors.E422.selector);
        vault.forceDeallocate(address(adapter), _withdrawData(marketId), 999_001_000, rando);
    }

    /// @notice Just above the threshold, the same shaped exit is admitted — and a near-full raw
    ///         share genuinely leaves the vault, confirming the guard is the only thing standing
    ///         between the caller and the leak (not some unrelated revert).
    function test_guardAdmitsJustAboveThreshold() public {
        uint256 shares = MAX_WITHDRAW_ROUNDING_LEAK_DENOM + 8;
        assertTrue(_maximalExitAdmitted(shares, 1e6), "chosen count must sit in the admitted region");
        (KairosMarketAdapter adapter, bytes32 marketId) = _seasonedAdapter(1e6, 999_000, shares);

        uint256 assets = _maximalExit(shares, 1e6);
        uint256 vaultBefore = token.balanceOf(address(vault));

        vm.prank(rando);
        vault.forceDeallocate(address(adapter), _withdrawData(marketId), assets, rando);

        assertEq(token.balanceOf(address(vault)) - vaultBefore, assets, "vault receives exactly assets");
        assertEq(swapCore.getLpShares(marketId, address(adapter)), 0, "maximal exit burns the whole position");
    }

    /// @notice The threshold is exact and sits where the law says. With denom == s == 1e6 the
    ///         boundary offset is a full share, so it refuses at `denom - 1` and admits from `denom`
    ///         (not `denom + 1`); `_maximalExitAdmitted` encodes that exactly. Sweeps adapter share
    ///         counts straddling it, each on a fresh pool.
    function test_thresholdIsExact() public {
        for (uint256 shares = MAX_WITHDRAW_ROUNDING_LEAK_DENOM - 1; shares <= MAX_WITHDRAW_ROUNDING_LEAK_DENOM + 2; ++shares) {
            uint256 snap = vm.snapshotState();
            (KairosMarketAdapter adapter, bytes32 marketId) = _seasonedAdapter(1e6, 999_000, shares);

            bool predictedAdmit = _maximalExitAdmitted(shares, 1e6);

            vm.prank(rando);
            try vault.forceDeallocate(address(adapter), _withdrawData(marketId), _maximalExit(shares, 1e6), rando) {
                assertTrue(predictedAdmit, "guard admitted an exit the law says it must refuse");
            } catch (bytes memory reason) {
                assertFalse(predictedAdmit, "guard refused an exit the law says it must admit");
                assertEq(
                    bytes4(reason),
                    Errors.E422.selector,
                    "must be the leak guard, not an unrelated revert"
                );
            }
            vm.revertToState(snap);
        }
    }

    // ══ Honest withdrawals survive the real path ═════════════════════════════

    /// @notice A normal market, a normally-sized adapter position, and a spread of honest exit
    ///         sizes at arbitrary offsets inside a share — none may be refused. This is the
    ///         liveness half of the guard's contract, and the property most at risk if the
    ///         denominator is ever tightened.
    function test_honestWithdrawalsAreNotRefused() public {
        vm.prank(vaultOwner);
        KairosMarketAdapter adapter =
            KairosMarketAdapter(adapterFactory.createAdapter(address(vault), address(token), fixedMarketId));
        vm.prank(vaultOwner);
        vault.addAdapter(address(adapter));

        _supplyCollateral(lp1, fixedMarketId, 500_000e6); // co-LP, so othersShares != 0
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), 500_000e6);

        nowBlock += 1;
        vm.roll(nowBlock);
        nowTs += VEST_CLEAR;
        vm.warp(nowTs);

        uint256 position = Math.mulDiv(
            swapCore.getLpShares(fixedMarketId, address(adapter)), swapCore.getPoolBurnPrice(fixedMarketId), WAD
        );

        // 1009 is prime, so these land at arbitrary sub-share offsets rather than on boundaries —
        // boundary-aligned sizes produce no excess and would pass vacuously.
        for (uint256 i = 1; i <= 12; ++i) {
            uint256 snap = vm.snapshotState();
            uint256 assets = Math.mulDiv(position, 70 * i, 1009);
            vm.prank(rando);
            vault.forceDeallocate(address(adapter), _withdrawData(fixedMarketId), assets, rando);
            vm.revertToState(snap);
        }
    }

    // ══ Cross-validation of the probe's mirrored arithmetic ══════════════════

    /// @notice DbgRoundingLeakDenomCalibration re-implements the guard's arithmetic so it can
    ///         observe amounts the live guard rejects. If that mirror drifts from the adapter, every
    ///         conclusion drawn from it is void. This asserts they agree on the real path, across
    ///         the threshold, where disagreement would actually show up.
    function test_mirrorAgreesWithRealAdapter() public {
        uint256 shares = MAX_WITHDRAW_ROUNDING_LEAK_DENOM + 8;
        // Burn counts straddling the guard's decision, all within the adapter's position.
        uint256[5] memory burnCounts = [uint256(200_000), 400_000, 700_000, 900_000, shares];

        for (uint256 i = 0; i < burnCounts.length; ++i) {
            uint256 snap = vm.snapshotState();
            (KairosMarketAdapter adapter, bytes32 marketId) = _seasonedAdapter(1e6, 999_000, shares);

            uint256 assets = _maximalExit(burnCounts[i], 1e6);

            // --- mirror: recompute the guard's decision from pre-withdrawal state ---
            uint256 price = swapCore.getPoolBurnPrice(marketId);
            uint256 sharesBefore = swapCore.getLpShares(marketId, address(adapter));
            uint256 burned = Math.mulDiv(assets, WAD, price, Math.Rounding.Ceil);
            uint256 sharesAfter = sharesBefore - burned;
            (uint256 poolShares,,) = swapCore.getPoolMetrics(marketId);
            uint256 poolSharesAfter = poolShares - burned;
            uint256 burnValue = Math.mulDiv(burned, price, WAD, Math.Rounding.Ceil);
            uint256 leak;
            if (burnValue > assets) {
                uint256 others = poolSharesAfter - sharesAfter;
                if (others != 0) leak = Math.mulDiv(burnValue - assets, others, poolSharesAfter);
            }
            bool mirrorAdmits = leak * MAX_WITHDRAW_ROUNDING_LEAK_DENOM <= assets;

            // --- real path ---
            vm.prank(rando);
            try vault.forceDeallocate(address(adapter), _withdrawData(marketId), assets, rando) {
                assertTrue(mirrorAdmits, "adapter admitted an exit the mirror predicted it would refuse");
            } catch (bytes memory reason) {
                assertEq(
                    bytes4(reason),
                    Errors.E422.selector,
                    "must be the leak guard, not an unrelated revert"
                );
                assertFalse(mirrorAdmits, "adapter refused an exit the mirror predicted it would admit");
            }
            vm.revertToState(snap);
        }
    }
}
