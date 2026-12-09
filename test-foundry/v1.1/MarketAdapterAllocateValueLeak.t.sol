// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../contracts/v1.1/interfaces/morpho/IVaultV2.sol";

/// @notice Regression suite for KairosMarketAdapter.allocate()'s deposit-side value-conservation
///         guard (AllocateValueLeak) — the twin of the withdraw-side E422.
///
///         SwapCore mints floor(assets * WAD / mintPrice) LP shares for the full `assets` and
///         sweeps the sub-share remainder into the pool, lifting every share's price. When a pool
///         is thin and its share price has been seasoned very high (one raw share worth a large
///         amount), a COARSE allocation — just under a whole-share multiple — receives one share
///         and donates most of the remainder to the market's OTHER LPs. The decoded minSharesOut
///         is a share-COUNT floor and cannot see that value loss (the fair quote is itself already
///         floored to the same count), so the adapter bounds the co-LP-owned leak to 0.1% of
///         `assets` and reverts otherwise.
///
///         The high share price is reached through ORDINARY protocol operations: a sole 1-share LP,
///         then repeated buyer-loss settlements (buySwap → makePayment) that move collateral into
///         the pool without minting shares. The market is tuned so GAIN_RATE * GAIN_TERM ==
///         WAD * YEAR, which makes a BUY_FIXED buyer's fixed leg exactly equal to the notional and
///         (with a zero floating leg, zero fees) donate the whole notional to the pool on
///         settlement — so the pool grows by exactly the notional each round.
contract MarketAdapterAllocateValueLeakTest is BaseTest {
    // GAIN_RATE * GAIN_TERM == WAD * YEAR  (365 * 86400 == 31_536_000). The fixed leg of a
    // notional-N BUY_FIXED swap is then N * GAIN_RATE * GAIN_TERM / (WAD * YEAR) == N, so a
    // fully-lost swap donates exactly N to the pool.
    uint32 internal constant GAIN_TERM = 86400; // 1 day (reuses the default bucket geometry)
    int256 internal constant GAIN_RATE = 365e18; // 36,500%
    uint32 internal constant GAIN_BUCKET_INTERVAL = DEFAULT_BUCKET_INTERVAL;
    uint32 internal constant GAIN_BUCKETS = DEFAULT_NUM_BUCKETS;

    // Reciprocal of the tolerated co-LP leak fraction (mirrors the adapter's allocate-side constant).
    uint256 internal constant MAX_ALLOCATE_ROUNDING_LEAK_DENOM = 1_000;

    TestERC20 internal sixDec;
    address internal incumbent;
    address internal seasonBuyer;

    function setUp() public override {
        super.setUp();
        sixDec = new TestERC20("Six Decimal Asset", "SIX", 6);
        incumbent = makeAddr("value-leak-incumbent");
        seasonBuyer = makeAddr("value-leak-season-buyer");
    }

    // ── Market / adapter construction ─────────────────────────────────────────

    /// @dev Creates a BUY_FIXED market where a settled buyer donates its whole notional to the pool.
    function _createGainMarket() internal returns (bytes32 fixedId) {
        MockOracle ref = new MockOracle();
        MockOracle fx = new MockOracle();
        MockOracle fl = new MockOracle();
        ref.setValue(0); // SpotRate floating leg accrues nothing
        fx.setValue(GAIN_RATE);
        fl.setValue(GAIN_RATE);
        // SpotRate forbids a compounded-tenor attestation on BOTH base slots (E613/E614); the
        // MockOracle default (isCompoundedTenorQuote() == false) is the correct shape here.

        (fixedId,) = swapCore.createMarket(
            address(ref),
            address(fx),
            address(fl),
            address(sixDec),
            uint64(WAD), // leverage 1x
            GAIN_TERM,
            0, // utilFeeSlopeWad
            0.7e18, // kinkUtilization
            0, // maxKinkFeeWad
            false, // earlyExitAllowed
            0, // earlyExitFee
            0, // liquidationIncentive (no bounty ⇒ buyer donates the whole leg)
            GAIN_BUCKETS,
            GAIN_BUCKET_INTERVAL,
            address(0), // fixed risk premium oracle
            address(0), // floating risk premium oracle
            false, // lpWhitelistEnabled
            uint88(1), // minCollateral
            Types.RateConvention.SpotRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    function _newAdapter(bytes32 marketId, address asset) internal returns (KairosMarketAdapter adapter) {
        // parentVault == address(this): the test drives allocate() directly as the trusted vault,
        // exactly as the production onlyParentVault path would.
        adapter = new KairosMarketAdapter(address(this), address(swapCore), asset, marketId);
    }

    // ── LP / seasoning helpers ────────────────────────────────────────────────

    function _supplyAsset(TestERC20 asset, address lp, bytes32 marketId, uint256 amount) internal {
        asset.mint(lp, amount);
        vm.prank(lp);
        asset.approve(address(swapCore), type(uint256).max);
        vm.prank(lp);
        swapCore.supplyCollateral(marketId, amount, lp, 0);
    }

    /// @dev One buyer-loss settlement: buys notional `gain`, warps a full term, settles. The buyer
    ///      donates exactly `gain` to the pool (fixed leg == notional, floating == 0, no fees/bounty).
    function _donateToPool(bytes32 marketId, uint256 gain) internal {
        sixDec.mint(seasonBuyer, gain);
        vm.prank(seasonBuyer);
        sixDec.approve(address(swapCore), type(uint256).max);
        vm.prank(seasonBuyer);
        bytes32 swapId = swapCore.buySwap(marketId, gain, seasonBuyer, type(int256).max, 0, type(uint256).max);
        vm.warp(block.timestamp + GAIN_TERM);
        vm.roll(block.number + 1);
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        swapCore.makePayment(ids);
    }

    /// @dev Geometrically doubles the pool (capped by available liquidity) until totalCollateral
    ///      reaches `target`, keeping the share count fixed at whatever supplied before the call.
    function _seasonUntil(bytes32 marketId, uint256 target) internal {
        for (uint256 i = 0; i < 64; ++i) {
            (, uint256 collateral, uint256 locked) = swapCore.getPoolMetrics(marketId);
            assertEq(locked, 0, "pool must be idle between seasoning rounds");
            if (collateral >= target) return;
            uint256 avail = swapCore.totalLPAvailableCollateral(marketId);
            uint256 gain = collateral < avail ? collateral : avail; // double, but never exceed liquidity
            if (gain == 0) gain = 1;
            uint256 remaining = target - collateral;
            if (gain > remaining) gain = remaining;
            _donateToPool(marketId, gain);
        }
        revert("seasoning did not reach target");
    }

    /// @dev Mint `assets` to the adapter (mirroring the vault push) and drive one allocation.
    function _allocate(KairosMarketAdapter adapter, bytes32 marketId, uint256 assets, uint256 minSharesOut) internal {
        sixDec.mint(address(adapter), assets);
        adapter.allocate(abi.encode(marketId, minSharesOut), assets, IVaultV2.allocate.selector, address(this));
    }

    // ── Tests: the guard blocks the leak ──────────────────────────────────────

    /// @notice The core finding, now blocked: a coarse allocation into a seasoned thin pool that
    ///         has a co-LP reverts instead of donating ~half a raw share to the incumbent.
    function test_allocate_revertsOnCoarseDepositIntoSeasonedPoolWithCoLp() public {
        bytes32 marketId = _createGainMarket();
        _supplyAsset(sixDec, incumbent, marketId, 1); // incumbent: exactly one share
        _seasonUntil(marketId, 1_000e6); // one share now worth >= 1000 USDC

        (uint256 shares, uint256 collateral,) = swapCore.getPoolMetrics(marketId);
        assertEq(shares, 1, "thin pool: a single incumbent share");

        KairosMarketAdapter adapter = _newAdapter(marketId, address(sixDec));
        // Coarse: just under two whole shares ⇒ SwapCore floors to one, stranding almost a full
        // share of value in the pool for the incumbent.
        uint256 assets = 2 * collateral - 1;

        sixDec.mint(address(adapter), assets);
        vm.expectPartialRevert(KairosMarketAdapter.AllocateValueLeak.selector);
        adapter.allocate(abi.encode(marketId, uint256(0)), assets, IVaultV2.allocate.selector, address(this));
    }

    /// @notice minSharesOut set to the (floored) fair quote does NOT rescue the coarse deposit —
    ///         the leak guard still fires, proving the share-count check cannot see the value loss.
    function test_allocate_revertsEvenWhenMinSharesOutMatchesFlooredQuote() public {
        bytes32 marketId = _createGainMarket();
        _supplyAsset(sixDec, incumbent, marketId, 1);
        _seasonUntil(marketId, 1_000e6);

        (, uint256 collateral,) = swapCore.getPoolMetrics(marketId);
        KairosMarketAdapter adapter = _newAdapter(marketId, address(sixDec));
        uint256 assets = 2 * collateral - 1;

        sixDec.mint(address(adapter), assets);
        // The honest floored quote for `assets` is exactly 1 share; passing it as the floor does
        // not protect against the value donation.
        vm.expectPartialRevert(KairosMarketAdapter.AllocateValueLeak.selector);
        adapter.allocate(abi.encode(marketId, uint256(1)), assets, IVaultV2.allocate.selector, address(this));
    }

    // ── Tests: legitimate allocations still pass ──────────────────────────────

    /// @notice A well-sized allocation (many share-values) into the SAME seasoned pool passes: the
    ///         rounding remainder is a negligible fraction of the deposit.
    function test_allocate_succeedsForWellSizedDepositIntoSeasonedPool() public {
        bytes32 marketId = _createGainMarket();
        _supplyAsset(sixDec, incumbent, marketId, 1);
        _seasonUntil(marketId, 1_000e6);

        (, uint256 collateral,) = swapCore.getPoolMetrics(marketId);
        KairosMarketAdapter adapter = _newAdapter(marketId, address(sixDec));
        // >= 1000 share-values ⇒ guaranteed pass by construction (leak < assets / DENOM).
        uint256 assets = 2000 * collateral;

        uint256 sharesBefore = swapCore.getLpShares(marketId, address(adapter));
        _allocate(adapter, marketId, assets, 0);
        assertGt(
            swapCore.getLpShares(marketId, address(adapter)),
            sharesBefore,
            "well-sized allocation should mint shares"
        );
        // No meaningful value lost: realAssets is within a share of what went in.
        assertGe(adapter.realAssets() + collateral, assets, "well-sized deposit keeps essentially all value");
    }

    /// @notice A coarse allocation into a seasoned pool where the adapter is the SOLE LP passes:
    ///         nothing leaks to co-LPs (othersShares == 0), so the guard does not fire even though
    ///         the deposit rounds down to a single share.
    function test_allocate_succeedsForSoleLpCoarseDeposit() public {
        bytes32 marketId = _createGainMarket();
        KairosMarketAdapter adapter = _newAdapter(marketId, address(sixDec));

        // Adapter is the first and only LP: one share at WAD.
        _allocate(adapter, marketId, 1, 0);
        assertEq(swapCore.getLpShares(marketId, address(adapter)), 1, "adapter is the sole one-share LP");

        // Season the pool while the adapter holds the only share (buyer losses mint no shares).
        _seasonUntil(marketId, 1_000e6);
        (uint256 shares, uint256 collateral,) = swapCore.getPoolMetrics(marketId);
        assertEq(shares, 1, "still a single (adapter-owned) share after seasoning");

        // Coarse top-up that would leak to a co-LP — but there is none, so it is allowed.
        uint256 assets = 2 * collateral - 1;
        _allocate(adapter, marketId, assets, 0);
        assertEq(swapCore.getLpShares(marketId, address(adapter)), 2, "sole-LP coarse deposit still mints");
    }

    /// @notice A coarse top-up passes when the adapter already holds the bulk of the pool's shares:
    ///         only the tiny co-LP-owned fraction of the remainder leaves the vault, so the guard's
    ///         othersShares/preExistingShares term stays far below the threshold. Exercises the
    ///         sharesBefore > 0 branch where preExistingShares >> othersShares.
    function test_allocate_coarseTopUpPassesWhenAdapterHoldsMostShares() public {
        bytes32 marketId = _createGainMarket();
        _supplyAsset(sixDec, incumbent, marketId, 1); // a single co-LP share
        _seasonUntil(marketId, 1_000e6); // one share now worth V

        (, uint256 collateral,) = swapCore.getPoolMetrics(marketId);
        KairosMarketAdapter adapter = _newAdapter(marketId, address(sixDec));

        // Adapter becomes the dominant holder: >= 1000 share-values passes the guard cleanly.
        _allocate(adapter, marketId, 1000 * collateral, 0);
        uint256 adapterShares = swapCore.getLpShares(marketId, address(adapter));
        assertGe(adapterShares, 1000, "adapter now holds the bulk of the pool");

        // A coarse top-up that mints only one share: with the adapter owning ~1000 shares against a
        // single co-LP share, the co-LP-owned leak is ~1/1000 of one share — well within tolerance.
        (, uint256 collateral2,) = swapCore.getPoolMetrics(marketId);
        uint256 sharePriceApprox = collateral2 / (adapterShares + 1); // ~V, one raw share value
        uint256 sharesBefore = adapterShares;
        _allocate(adapter, marketId, 2 * sharePriceApprox - 1, 0);
        assertGt(
            swapCore.getLpShares(marketId, address(adapter)),
            sharesBefore,
            "coarse top-up by a dominant adapter is allowed (negligible co-LP leak)"
        );
    }

    /// @notice The 1:1 first deposit into an empty pool passes (no shortfall, no co-LPs).
    function test_allocate_succeedsOnFirstDeposit() public {
        bytes32 marketId = _createGainMarket();
        KairosMarketAdapter adapter = _newAdapter(marketId, address(sixDec));

        _allocate(adapter, marketId, 100_000e6, 0);
        assertEq(
            swapCore.getLpShares(marketId, address(adapter)),
            100_000e6,
            "first deposit mints 1:1 at WAD"
        );
    }

    /// @notice A normal allocation into an ordinary (near-1:1) pool with a co-LP passes untouched.
    function test_allocate_succeedsOnNormalPool() public {
        // Default market pair from BaseTest uses `token` (6-dec). Give it a normal, deep incumbent.
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6);
        KairosMarketAdapter adapter = _newAdapter(fixedMarketId, address(token));

        token.mint(address(adapter), 100_000e6);
        uint256 sharesBefore = swapCore.getLpShares(fixedMarketId, address(adapter));
        adapter.allocate(abi.encode(fixedMarketId, uint256(0)), 100_000e6, IVaultV2.allocate.selector, address(this));
        assertGt(
            swapCore.getLpShares(fixedMarketId, address(adapter)),
            sharesBefore,
            "normal-pool allocation should mint shares"
        );
    }

    // ── Test: the share-count threshold is exact ──────────────────────────────

    /// @notice Sweeps deposit sizes across the leak threshold on a real seasoned pool and asserts
    ///         the guard's accept/reject decision matches the independently-derived predicate.
    ///
    ///         The guard is price-free: with a single incumbent share and a fresh adapter, a deposit
    ///         minting `n` shares has othersShares == preExistingShares == 1, so it reverts iff
    ///         DENOM * 1 > (n + 1) * 1, i.e. iff n <= DENOM - 2. On an idle seasoned pool one share
    ///         is worth V atoms, so a deposit of `n * V` mints exactly n shares — letting us drive n
    ///         straight across the boundary at n == DENOM - 1.
    function test_allocate_thresholdBoundaryIsExact() public {
        bytes32 marketId = _createGainMarket();
        _supplyAsset(sixDec, incumbent, marketId, 1);
        _seasonUntil(marketId, 1_000e6);

        (uint256 shares, uint256 V,) = swapCore.getPoolMetrics(marketId);
        assertEq(shares, 1, "boundary test requires exactly one incumbent share");

        // Probe minted-share counts straddling the boundary (DENOM - 1).
        for (uint256 n = MAX_ALLOCATE_ROUNDING_LEAK_DENOM - 4; n <= MAX_ALLOCATE_ROUNDING_LEAK_DENOM + 2; ++n) {
            uint256 assets = n * V; // idle pool ⇒ exactly n shares minted
            bool predictedRevert = MAX_ALLOCATE_ROUNDING_LEAK_DENOM > (n + 1); // others == preExisting == 1

            uint256 snap = vm.snapshotState();
            KairosMarketAdapter adapter = _newAdapter(marketId, address(sixDec));
            sixDec.mint(address(adapter), assets);
            try adapter.allocate(abi.encode(marketId, uint256(0)), assets, IVaultV2.allocate.selector, address(this)) {
                assertFalse(predictedRevert, "guard allowed a deposit the predicate says leaks");
                assertEq(swapCore.getLpShares(marketId, address(adapter)), n, "deposit mints exactly n shares");
            } catch (bytes memory reason) {
                assertTrue(predictedRevert, "guard blocked a deposit the predicate says is fine");
                assertEq(
                    bytes4(reason),
                    KairosMarketAdapter.AllocateValueLeak.selector,
                    "revert must be the leak guard, not another error"
                );
            }
            vm.revertToState(snap);
        }
    }

    // ── Regression: no false positive on active markets where mint price > fair ────────

    /// @notice A normal allocation into an ACTIVE market (open swaps, MTM pricing where the mint
    ///         basis — accrued-only upper bound — and the fair mark can diverge) must not revert.
    ///
    ///         This is the regression for the price-basis concern: an earlier draft priced the
    ///         minted shares at the fair mark (getPoolSharePrice) while SwapCore mints at the
    ///         accrued-only upper bound. Where the book projects an LP loss the mint basis exceeds
    ///         fair, and that intended pricing spread would be misread as a rounding leak, DoS-ing
    ///         normal active-market deposits. The shipped guard reads NO price — its decision is a
    ///         pure function of the share counts — so no mint-vs-fair spread, however wide, can
    ///         make it fire on a well-sized deposit. Here we assert the deposit is genuinely in the
    ///         active MTM regime (locked > 0, mint price marked off book, not a flat WAD) and that a
    ///         normal co-LP allocation still mints.
    function test_allocate_noFalsePositiveInActiveMarket() public {
        _supplyCollateral(lp1, fixedMarketId, 1_000_000e6); // deep co-LP
        _buySwap(buyer1, fixedMarketId, 1_000_000e6); // open a large swap
        referenceRateOracle.setValue(50e18); // move the floating leg so the book marks off par
        _advanceTimeAndIndex(3600);

        (, , uint256 locked) = swapCore.getPoolMetrics(fixedMarketId);
        assertGt(locked, 0, "precondition: pool has an active swap (MTM pricing regime)");

        KairosMarketAdapter adapter = _newAdapter(fixedMarketId, address(token));
        uint256 assets = 100_000e6;
        token.mint(address(adapter), assets);

        uint256 sharesBefore = swapCore.getLpShares(fixedMarketId, address(adapter));
        vm.recordLogs();
        adapter.allocate(abi.encode(fixedMarketId, uint256(0)), assets, IVaultV2.allocate.selector, address(this));
        uint256 sharesReceived = swapCore.getLpShares(fixedMarketId, address(adapter)) - sharesBefore;

        // The allocation went through untouched by the leak guard.
        assertGt(sharesReceived, 0, "active-market allocation must not be DoS'd by the leak guard");

        // Confirm we exercised the active pricing path: the mint price is a marked (non-par) MTM
        // value, i.e. the very regime where a fair-vs-mint basis spread exists.
        uint256 mintPrice = _mintPriceFromLogs();
        assertTrue(mintPrice != WAD, "precondition: mint price is marked off book (active MTM regime)");

        // And the decision was share-count driven, not price driven: many shares minted ⇒ far under
        // the threshold, independent of any mint-vs-fair spread.
        (uint256 poolSharesAfter,,) = swapCore.getPoolMetrics(fixedMarketId);
        uint256 othersShares = poolSharesAfter - swapCore.getLpShares(fixedMarketId, address(adapter));
        uint256 preExisting = poolSharesAfter - sharesReceived;
        assertLe(
            MAX_ALLOCATE_ROUNDING_LEAK_DENOM * othersShares,
            (sharesReceived + 1) * preExisting,
            "price-free guard passes on share count alone"
        );
    }

    /// @dev Pulls `mintPrice` out of the last CollateralSupplied log recorded via vm.recordLogs.
    function _mintPriceFromLogs() internal returns (uint256 mintPrice) {
        bytes32 sig = keccak256(
            "CollateralSupplied(bytes32,address,address,uint256,uint256,uint256,uint256,uint256,uint64)"
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = logs.length; i > 0; --i) {
            Vm.Log memory log = logs[i - 1];
            if (log.topics.length > 0 && log.topics[0] == sig) {
                // data = (caller, amount, sharesMinted, sharePrice, mintPrice, entryPrice, vestEndTimestamp)
                (, , , , mintPrice, ,) =
                    abi.decode(log.data, (address, uint256, uint256, uint256, uint256, uint256, uint64));
                return mintPrice;
            }
        }
        revert("CollateralSupplied event not found");
    }
}
