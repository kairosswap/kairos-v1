// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/lib/Errors.sol";

/// @title CountScaleStress
/// @notice Stress the protocol along the *cardinality* axis of the launch scenarios: many
///         swaps and many distinct LPs, driven through the FULL lifecycle — swap purchase,
///         LP add/withdraw, and settlement of every last swap.
///
/// @dev "100k / 1M / 1B / uintmax swaps and LPs" cannot be materialised literally: 1B is 1e9
///      state-changing txs (hours+) and uintmax (2^256) is more entities than atoms in the
///      universe. So this suite proves the property those numbers probe — that the protocol keeps
///      working no matter the count — by two complementary means:
///
///        1. SCALE-INVARIANCE. Every hot path is O(1) in the number of already-open swaps / LPs:
///           swap IDs are keccak hashes (not array indices), LP accounting is share-based, and the
///           expiry queue is drained by a pointer bounded to MAX_POINTER_ADVANCE (=50) per call.
///           The flat-per-op-gas tests below assert that empirically at real counts. Flat gas ⇒
///           the cost of the 1,000,000th swap equals the cost of the 1st ⇒ it holds at ANY count.
///
///        2. BOUNDARY PROBES. The uintmax edge is hit directly with cheatcodes instead of loops:
///           the nonce that feeds ID generation is seeded to ~2^256 (SwapCoreHarness.setGlobalNonce)
///           to prove IDs stay unique near the ceiling and that the 2^256-th creation fails closed;
///           and pool aggregates are driven to astronomical magnitude to prove the share-price math
///           does not overflow.
///
///      CI runs the light tier (counts in the low thousands) — enough to make the O(1) slope
///      unmistakable and to exercise the whole lifecycle — plus the (cheap) boundary probes. The
///      heavy 100k tier lives in the `Dbg`-prefixed twin at the bottom, excluded from CI by the
///      `--no-match-contract Dbg` filter; run it on demand:
///          forge test --match-contract DbgCountScaleStress -vvv
contract CountScaleStress is BaseTest {
    uint256 constant POOL = 500_000_000e6; // 500M seed — backs every swap in every test here
    uint256 constant NOTIONAL = 1_000e6; // 1K per swap
    uint256 constant LP_DEPOSIT = 10_000e6; // 10K per LP

    // Mirror of Utils.MAX_POINTER_ADVANCE (the expiry-queue drain bound). Kept as a local literal
    // so the drain assertions read standalone; asserted-against, so a drift in the contract shows up.
    uint256 constant MAX_POINTER_ADVANCE = 50;

    function setUp() public override {
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, POOL);
    }

    // getExpiryQueueState returns (length, pointer); these unpack the field each call site needs.
    function _queueLen(bytes32 m) internal view returns (uint256 l) {
        (l, ) = swapCore.getExpiryQueueState(m);
    }

    function _queuePtr(bytes32 m) internal view returns (uint256 p) {
        (, p) = swapCore.getExpiryQueueState(m);
    }

    // ════════════════════════════════════════════════════════════════════════════
    // 1. SCALE-INVARIANCE — flat per-op gas proves O(1), hence correctness at any count
    // ════════════════════════════════════════════════════════════════════════════

    /// @dev Buys `n` swaps (each from a fresh buyer, all in one bucket to isolate the count axis)
    ///      and records the gas of the k-th buy at each checkpoint. Returns the per-checkpoint gas.
    function _buyGasByCheckpoint(uint256 n, uint256[] memory ckpt) internal returns (uint256[] memory gasAt) {
        gasAt = new uint256[](ckpt.length);
        uint256 ci;
        for (uint256 i = 1; i <= n; i++) {
            address buyer = address(uint160(0x100000 + i));
            // Fund OUTSIDE the measured region so only buySwap gas is captured.
            token.mint(buyer, NOTIONAL);
            vm.prank(buyer);
            token.approve(address(swapCore), NOTIONAL);

            vm.prank(buyer);
            uint256 g0 = gasleft();
            swapCore.buySwap(fixedMarketId, NOTIONAL, buyer, type(int256).max, 0, type(uint256).max);
            uint256 used = g0 - gasleft();

            if (ci < ckpt.length && i == ckpt[ci]) {
                gasAt[ci] = used;
                console.log("  buy #%d gas: %d", i, used);
                ci++;
            }
        }
    }

    function _assertBuyGasFlat(uint256 n) internal {
        uint256[] memory ckpt = new uint256[](4);
        ckpt[0] = 2; // past the one-time cold-bucket init (#1)
        ckpt[1] = n / 4;
        ckpt[2] = n / 2;
        ckpt[3] = n;
        console.log("=== buySwap gas vs open-swap count (n=%d) ===", n);
        uint256[] memory g = _buyGasByCheckpoint(n, ckpt);

        // O(1): the last buy must not cost meaningfully more than an early (warmed) buy. A linear
        // scan over open swaps would make g[last] ~ (n/4)x g[1]; the 2x band fails loudly on that
        // while tolerating cold/warm SSTORE sawtooth.
        assertLe(g[3], g[0] * 2, "buySwap gas grows with open-swap count -> not O(1)");
        assertEq(_queueLen(fixedMarketId), n, "every swap tracked in expiry queue");
    }

    function test_buySwap_gasFlat_provesCountInvariance() public {
        _assertBuyGasFlat(1200);
    }

    /// @dev `n` distinct LPs each supply once; records per-LP supply gas at checkpoints.
    function _assertLpSupplyGasFlat(uint256 n) internal {
        uint256[] memory ckpt = new uint256[](4);
        ckpt[0] = 2;
        ckpt[1] = n / 4;
        ckpt[2] = n / 2;
        ckpt[3] = n;
        console.log("=== supplyCollateral gas vs LP count (n=%d) ===", n);

        uint256[] memory g = new uint256[](4);
        uint256 ci;
        for (uint256 i = 1; i <= n; i++) {
            address lp = address(uint160(0x200000 + i));
            token.mint(lp, LP_DEPOSIT);
            vm.prank(lp);
            token.approve(address(swapCore), LP_DEPOSIT);

            vm.prank(lp);
            uint256 g0 = gasleft();
            swapCore.supplyCollateral(fixedMarketId, LP_DEPOSIT, lp, 0);
            uint256 used = g0 - gasleft();

            if (ci < 4 && i == ckpt[ci]) {
                g[ci] = used;
                console.log("  LP #%d supply gas: %d", i, used);
                ci++;
            }
        }
        // Share-based accounting touches the same pool slots regardless of how many LPs exist.
        assertLe(g[3], g[0] * 2, "supplyCollateral gas grows with LP count -> not O(1)");
        // Equal deposits into a flat (no-swap, no-fee) pool mint ~equal shares whether you are the
        // 1st or the n-th LP — the share price does not drift with LP count. (approx, not exact: the
        // pool's virtual-share offset makes the ratio move by sub-basis-point dust as it grows.)
        uint256 sharesFirst = swapCore.getLpShares(fixedMarketId, address(uint160(0x200000 + 1)));
        uint256 sharesLast = swapCore.getLpShares(fixedMarketId, address(uint160(0x200000 + n)));
        assertGt(sharesFirst, 0, "first LP minted shares");
        assertApproxEqRel(sharesLast, sharesFirst, 1e16, "equal deposits mint ~equal shares at any LP count"); // 1%
    }

    function test_lpSupply_gasFlat_provesCountInvariance() public {
        _assertLpSupplyGasFlat(800);
    }

    // ════════════════════════════════════════════════════════════════════════════
    // 2. SETTLE EVERY SWAP — and prove the queue drains via bounded, constant-gas steps
    // ════════════════════════════════════════════════════════════════════════════

    /// @notice Open `n` swaps, expire them, settle ALL, and drain the expiry queue to empty.
    ///         Asserts (a) per-swap settle gas is flat vs queue depth, (b) the pointer advances by
    ///         at most MAX_POINTER_ADVANCE per call, (c) the queue fully drains, (d) all backing is
    ///         released. (b)+(c) are the liveness guarantee that makes settling 1B swaps tractable:
    ///         ceil(N / 50) constant-cost calls, never one unbounded loop.
    function _openSettleAllDrain(uint256 n) internal {
        bytes32[] memory ids = new bytes32[](n);
        for (uint256 i = 0; i < n; i++) {
            address buyer = address(uint160(0x300000 + i));
            _mintAndApprove(buyer, NOTIONAL);
            vm.prank(buyer);
            ids[i] = swapCore.buySwap(fixedMarketId, NOTIONAL, buyer, type(int256).max, 0, type(uint256).max);
        }
        assertEq(_queueLen(fixedMarketId), n, "queue holds every open swap");

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Settle in fixed-size batches (mirrors how a keeper would; also required at the 100k tier
        // where one array can't hold everything). Measure per-swap gas of an early vs a late batch.
        uint256 batch = 100;
        uint256 firstBatchPerSwap;
        uint256 lastBatchPerSwap;
        for (uint256 off = 0; off < n; off += batch) {
            uint256 size = off + batch > n ? n - off : batch;
            bytes32[] memory slice = new bytes32[](size);
            for (uint256 j = 0; j < size; j++) slice[j] = ids[off + j];

            uint256 g0 = gasleft();
            swapCore.makePayment(slice);
            uint256 perSwap = (g0 - gasleft()) / size;
            if (off == 0) firstBatchPerSwap = perSwap;
            lastBatchPerSwap = perSwap;
        }
        console.log("settle per-swap gas: firstBatch=%d lastBatch=%d", firstBatchPerSwap, lastBatchPerSwap);
        if (n > batch) {
            assertLe(lastBatchPerSwap, firstBatchPerSwap * 2, "settle gas grows with queue depth -> not O(1)");
        }

        // Drain whatever the settle path did not already auto-advance. Bounded loop: each call
        // moves the pointer by <= MAX_POINTER_ADVANCE, so ceil(len/50) iterations suffice.
        uint256 len = _queueLen(fixedMarketId);
        uint256 ptr = _queuePtr(fixedMarketId);
        for (uint256 c = 0; c < len && ptr < len; c++) {
            uint256 before = ptr;
            swapCore.advanceExpiryPointer(fixedMarketId);
            ptr = _queuePtr(fixedMarketId);
            assertLe(ptr - before, MAX_POINTER_ADVANCE, "pointer advanced more than MAX_POINTER_ADVANCE in one call");
        }
        assertEq(ptr, len, "expiry queue must fully drain after settling every swap");

        (, , uint256 locked) = swapCore.getPoolMetrics(fixedMarketId);
        assertEq(locked, 0, "all LP backing released once every swap is settled");
        // Spot-check settled flags at the ends and middle (avoids an n-length getter loop).
        for (uint256 k = 0; k < 3; k++) {
            uint256 idx = k == 0 ? 0 : (k == 1 ? n / 2 : n - 1);
            (, , , bool settled) = _getSwapState(ids[idx]);
            assertTrue(settled, "sampled swap must be settled");
        }
    }

    function test_settleAllSwaps_queueFullyDrains() public {
        _openSettleAllDrain(600);
    }

    // ════════════════════════════════════════════════════════════════════════════
    // 3. FULL LAUNCH LIFECYCLE — many LPs + many swaps, add/withdraw interleaved, settle all
    // ════════════════════════════════════════════════════════════════════════════

    /// @notice The launch scenario in miniature: `mLPs` LPs form the pool, `nSwaps` buyers open
    ///         positions, LPs add AND withdraw while swaps are live, then every swap settles and
    ///         LP ops recover. Proves the protocol functions end-to-end at cardinality — the exact
    ///         thing the "100k/1M/... swaps and LPs" ask is after — and that the E415 expired-
    ///         unsettled LP freeze engages during winddown and releases once the queue is drained.
    function _fullLifecycle(uint256 mLPs, uint256 nSwaps) internal {
        // (a) Many LPs form the pool.
        address[] memory lps = new address[](mLPs);
        for (uint256 i = 0; i < mLPs; i++) {
            lps[i] = address(uint160(0x400000 + i));
            _mintAndApprove(lps[i], LP_DEPOSIT);
            vm.prank(lps[i]);
            swapCore.supplyCollateral(fixedMarketId, LP_DEPOSIT, lps[i], 0);
        }
        vm.roll(block.number + 1); // clear the 1-block deposit/withdraw lock (E413)

        // (b) Many buyers open swaps against the pool.
        bytes32[] memory ids = new bytes32[](nSwaps);
        for (uint256 i = 0; i < nSwaps; i++) {
            address buyer = address(uint160(0x480000 + i));
            _mintAndApprove(buyer, NOTIONAL);
            vm.prank(buyer);
            ids[i] = swapCore.buySwap(fixedMarketId, NOTIONAL, buyer, type(int256).max, 0, type(uint256).max);
        }
        assertEq(_queueLen(fixedMarketId), nSwaps, "all swaps queued");

        // (c) LP add/withdraw WHILE swaps are live (not yet expired -> permitted). A quarter of the
        //     LPs exit fully; a fresh cohort joins on top. Both must succeed with open exposure.
        uint256 quarter = mLPs / 4;
        for (uint256 i = 0; i < quarter; i++) {
            vm.prank(lps[i]);
            swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lps[i], lps[i], 0, 0);
        }
        for (uint256 i = 0; i < quarter; i++) {
            address late = address(uint160(0x4C0000 + i));
            _mintAndApprove(late, LP_DEPOSIT);
            vm.prank(late);
            swapCore.supplyCollateral(fixedMarketId, LP_DEPOSIT, late, 0);
        }

        // (d) Expire the swaps. Now LP ops are frozen until the queue head is cleared (E415).
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        vm.roll(block.number + 1);
        vm.prank(lps[quarter]); // an LP that never withdrew
        vm.expectRevert(Errors.E415.selector);
        swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lps[quarter], lps[quarter], 0, 0);

        // (e) Settle EVERY swap in batches, then drain the queue to empty.
        uint256 batch = 100;
        for (uint256 off = 0; off < nSwaps; off += batch) {
            uint256 size = off + batch > nSwaps ? nSwaps - off : batch;
            bytes32[] memory slice = new bytes32[](size);
            for (uint256 j = 0; j < size; j++) slice[j] = ids[off + j];
            swapCore.makePayment(slice);
        }
        uint256 len = _queueLen(fixedMarketId);
        uint256 ptr = _queuePtr(fixedMarketId);
        for (uint256 c = 0; c < len && ptr < len; c++) {
            swapCore.advanceExpiryPointer(fixedMarketId);
            ptr = _queuePtr(fixedMarketId);
        }
        assertEq(ptr, len, "queue drained after settling all swaps");
        (, , uint256 locked) = swapCore.getPoolMetrics(fixedMarketId);
        assertEq(locked, 0, "no backing locked once every swap settled");

        // (f) LP ops recover: the frozen LP can now exit.
        vm.prank(lps[quarter]);
        uint256 out = swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lps[quarter], lps[quarter], 0, 0);
        assertGt(out, 0, "LP withdrawal succeeds again once the queue is clear");
        console.log("full lifecycle ok: %d LPs, %d swaps, all settled & drained", mLPs, nSwaps);
    }

    function test_fullLifecycle_manyLPs_manySwaps() public {
        _fullLifecycle(300, 600);
    }

    // ════════════════════════════════════════════════════════════════════════════
    // 4. UINTMAX BOUNDARY PROBES — the count ceiling, reached with cheatcodes not loops
    // ════════════════════════════════════════════════════════════════════════════

    /// @notice Seed the ID nonce to just below 2^256 and open several swaps. The swap counter
    ///         "at uintmax" scale must still mint unique IDs and settle normally — IDs are keccak
    ///         hashes of the nonce, so magnitude is irrelevant to correctness.
    function test_uintmaxNonce_idsUniqueAndSettleNearCeiling() public {
        SwapCoreHarness(address(swapCore)).setGlobalNonce(type(uint256).max - 4);

        bytes32[] memory ids = new bytes32[](3);
        for (uint256 i = 0; i < 3; i++) {
            address buyer = address(uint160(0x500000 + i));
            _mintAndApprove(buyer, NOTIONAL);
            vm.prank(buyer);
            ids[i] = swapCore.buySwap(fixedMarketId, NOTIONAL, buyer, type(int256).max, 0, type(uint256).max);
        }
        // Unique despite the nonce sitting at ~2^256.
        assertTrue(ids[0] != ids[1] && ids[1] != ids[2] && ids[0] != ids[2], "IDs must stay unique near the nonce ceiling");

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        swapCore.makePayment(ids);
        for (uint256 i = 0; i < 3; i++) {
            (, , , bool settled) = _getSwapState(ids[i]);
            assertTrue(settled, "swap opened at a near-max nonce must settle normally");
        }
    }

    /// @notice At exactly uint256 max the next ID generation does `++globalNonce`, which is checked
    ///         arithmetic (no `unchecked` block anywhere near it) — so it reverts (Panic 0x11)
    ///         rather than wrapping to 0 and risking an ID collision. The 2^256-th creation fails
    ///         closed. This is the literal "uintmax swaps" ceiling, verified in O(1).
    function test_uintmaxNonce_creationRevertsAtCeiling() public {
        SwapCoreHarness(address(swapCore)).setGlobalNonce(type(uint256).max);

        address buyer = address(uint160(0x600000));
        _mintAndApprove(buyer, NOTIONAL);
        vm.prank(buyer);
        vm.expectRevert(stdError.arithmeticError); // ++globalNonce overflow
        swapCore.buySwap(fixedMarketId, NOTIONAL, buyer, type(int256).max, 0, type(uint256).max);
    }

    /// @notice Aggregate-magnitude proxy for "~uintmax LPs": drive the pool to astronomical
    ///         collateral, then round-trip a normal-sized LP on top. Proves the share-price mulDiv
    ///         does not overflow and a small LP is priced correctly against a colossal pool.
    function test_uintmaxAggregate_hugePool_smallLpRoundTrips() public {
        // Whale and LP both deposit in the same block; a single roll then clears the 1-block
        // deposit/withdraw lock (E413) before the LP exits — the proven deposit -> roll -> withdraw
        // ordering. (Rolling *between* the two deposits is what left the LP's own deposit and
        // withdraw insufficiently separated and tripped E413.)
        address whale = address(uint160(0x700000));
        uint256 huge = 1e24; // 1e18 tokens (6 decimals): astronomically past any real TVL, well under 2^256
        _mintAndApprove(whale, huge);
        vm.prank(whale);
        swapCore.supplyCollateral(fixedMarketId, huge, whale, 0);

        address lp = address(uint160(0x700001));
        _mintAndApprove(lp, LP_DEPOSIT);
        vm.prank(lp);
        swapCore.supplyCollateral(fixedMarketId, LP_DEPOSIT, lp, 0);

        vm.roll(block.number + 2);
        vm.prank(lp);
        uint256 out = swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp, lp, 0, 0);
        assertLe(out, LP_DEPOSIT, "cannot withdraw more than deposited against a huge pool");
        assertApproxEqRel(out, LP_DEPOSIT, 1e16, "small LP round-trips against a colossal pool with no overflow"); // 1%
    }
}

/// @notice Heavy 100k twin. Excluded from CI by the `Dbg` name filter (`--no-match-contract Dbg`);
///         run explicitly to exercise real large-count execution end-to-end:
///             forge test --match-contract DbgCountScaleStress -vvv
///         The same code paths run at 1M+ by raising the constant — only slower; there is no new
///         behaviour past what the CI-tier scale-invariance + boundary probes already pin down.
contract DbgCountScaleStress is CountScaleStress {
    function test_Dbg_settleAllSwaps_100k() public {
        _openSettleAllDrain(100_000);
    }

    function test_Dbg_lpSupply_gasFlat_100k() public {
        _assertLpSupplyGasFlat(100_000);
    }

    function test_Dbg_fullLifecycle_50k() public {
        _fullLifecycle(20_000, 50_000);
    }
}
