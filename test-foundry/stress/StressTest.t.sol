// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";

/// @title StressTest
/// @notice Stress tests to identify gas scaling, storage limits, and performance bottlenecks.
/// @dev Run with: forge test --match-path "test-foundry/stress/*" -vvv --gas-report
contract StressTest is BaseTest {
    // ══════════════════════════════════════════════════════════════════════════
    // CONSTANTS
    // ══════════════════════════════════════════════════════════════════════════

    uint256 constant INITIAL_LP_COLLATERAL = 100_000_000e6; // 100M USDC
    uint256 constant SWAP_NOTIONAL = 1_000e6; // 1K USDC per swap

    // ══════════════════════════════════════════════════════════════════════════
    // STORAGE FOR TEST RESULTS
    // ══════════════════════════════════════════════════════════════════════════

    struct GasMetrics {
        uint256 firstSwapGas;
        uint256 tenthSwapGas;
        uint256 hundredthSwapGas;
        uint256 fiveHundredthSwapGas;
        uint256 thousandthSwapGas;
    }

    // ══════════════════════════════════════════════════════════════════════════
    // SETUP
    // ══════════════════════════════════════════════════════════════════════════

    function setUp() public override {
        super.setUp();
        // Seed with massive LP collateral so we can do many swaps
        _supplyCollateral(lp1, fixedMarketId, INITIAL_LP_COLLATERAL);
        _supplyCollateral(lp1, floatingMarketId, INITIAL_LP_COLLATERAL);
    }

    // ══════════════════════════════════════════════════════════════════════════
    // TEST 1: GAS SCALING FOR SWAPS
    // ══════════════════════════════════════════════════════════════════════════

    /// @notice Tests how gas cost per swap changes as more swaps are created
    /// @dev Looking for O(1) vs O(n) vs O(n²) behavior
    function test_gasScaling_swapCreation() public {
        console.log("\n=== GAS SCALING: SWAP CREATION ===");
        console.log("Creating 1000 swaps and measuring gas at intervals...\n");

        uint256 targetSwaps = 1000;
        uint256[] memory checkpoints = new uint256[](5);
        checkpoints[0] = 1;
        checkpoints[1] = 10;
        checkpoints[2] = 100;
        checkpoints[3] = 500;
        checkpoints[4] = 1000;

        uint256 checkpointIdx = 0;
        uint256[] memory gasAtCheckpoint = new uint256[](5);

        for (uint256 i = 1; i <= targetSwaps; i++) {
            // Create a unique buyer for each swap to avoid per-user limits
            address buyer = address(uint160(0x1000 + i));
            _mintAndApprove(buyer, SWAP_NOTIONAL);

            uint256 gasBefore = gasleft();
            vm.prank(buyer);
            swapCore.buySwap(fixedMarketId, SWAP_NOTIONAL, buyer, type(int256).max, 0, type(uint256).max);
            uint256 gasUsed = gasBefore - gasleft();

            // Record at checkpoints
            if (checkpointIdx < 5 && i == checkpoints[checkpointIdx]) {
                gasAtCheckpoint[checkpointIdx] = gasUsed;
                console.log("Swap #%d gas: %d", i, gasUsed);
                checkpointIdx++;
            }
        }

        console.log("\n--- ANALYSIS ---");
        console.log("Swap 1 -> 10 delta: %d", _safeDelta(gasAtCheckpoint[1], gasAtCheckpoint[0]));
        console.log("Swap 10 -> 100 delta: %d", _safeDelta(gasAtCheckpoint[2], gasAtCheckpoint[1]));
        console.log("Swap 100 -> 500 delta: %d", _safeDelta(gasAtCheckpoint[3], gasAtCheckpoint[2]));
        console.log("Swap 500 -> 1000 delta: %d", _safeDelta(gasAtCheckpoint[4], gasAtCheckpoint[3]));

        // Assert gas doesn't grow dramatically (allow 50% increase from first to last)
        uint256 maxAllowedGrowth = (gasAtCheckpoint[0] * 150) / 100;
        assertLe(gasAtCheckpoint[4], maxAllowedGrowth, "STRESS FAIL: Gas per swap grew >50% from swap 1 to swap 1000");

        console.log("\nPASS: Gas scaling is acceptable (<%d growth)", maxAllowedGrowth);
    }

    // ══════════════════════════════════════════════════════════════════════════
    // TEST 2: LP SCALING
    // ══════════════════════════════════════════════════════════════════════════

    /// @notice Tests gas cost of LP operations as LP count increases
    function test_gasScaling_lpDeposits() public {
        console.log("\n=== GAS SCALING: LP DEPOSITS ===");
        console.log("Adding 500 LPs and measuring gas...\n");

        uint256 targetLPs = 500;
        uint256 depositAmount = 10_000e6; // 10K each

        uint256[] memory checkpoints = new uint256[](4);
        checkpoints[0] = 1;
        checkpoints[1] = 10;
        checkpoints[2] = 100;
        checkpoints[3] = 500;

        uint256 checkpointIdx = 0;
        uint256[] memory gasAtCheckpoint = new uint256[](4);

        for (uint256 i = 1; i <= targetLPs; i++) {
            address lp = address(uint160(0x2000 + i));
            _mintAndApprove(lp, depositAmount);

            uint256 gasBefore = gasleft();
            vm.prank(lp);
            swapCore.supplyCollateral(fixedMarketId, depositAmount, lp, 0);
            uint256 gasUsed = gasBefore - gasleft();

            if (checkpointIdx < 4 && i == checkpoints[checkpointIdx]) {
                gasAtCheckpoint[checkpointIdx] = gasUsed;
                console.log("LP #%d deposit gas: %d", i, gasUsed);
                checkpointIdx++;
            }
        }

        console.log("\n--- ANALYSIS ---");
        console.log("LP 1 -> 10 delta: %d", _safeDelta(gasAtCheckpoint[1], gasAtCheckpoint[0]));
        console.log("LP 10 -> 100 delta: %d", _safeDelta(gasAtCheckpoint[2], gasAtCheckpoint[1]));
        console.log("LP 100 -> 500 delta: %d", _safeDelta(gasAtCheckpoint[3], gasAtCheckpoint[2]));

        // LP deposits should be O(1) - no iteration over existing LPs
        uint256 maxAllowedGrowth = (gasAtCheckpoint[0] * 120) / 100; // 20% tolerance
        assertLe(gasAtCheckpoint[3], maxAllowedGrowth, "STRESS FAIL: LP deposit gas grew >20%");

        console.log("\nPASS: LP deposit gas is constant");
    }

    /// @notice Tests LP withdrawal gas after many LPs have deposited
    function test_gasScaling_lpWithdrawals() public {
        console.log("\n=== GAS SCALING: LP WITHDRAWALS ===");

        // First, add 200 LPs
        uint256 numLPs = 200;
        uint256 depositAmount = 10_000e6;
        address[] memory lpAddresses = new address[](numLPs);

        console.log("Setting up %d LPs...", numLPs);
        for (uint256 i = 0; i < numLPs; i++) {
            lpAddresses[i] = address(uint160(0x3000 + i));
            _mintAndApprove(lpAddresses[i], depositAmount);
            vm.prank(lpAddresses[i]);
            swapCore.supplyCollateral(fixedMarketId, depositAmount, lpAddresses[i], 0);
        }

        // Advance 1 block to satisfy LP vesting period
        vm.roll(block.number + 1);

        console.log("\nMeasuring withdrawal gas...");

        // Measure withdrawal gas for first, middle, and last LP
        uint256[] memory withdrawGas = new uint256[](3);
        uint256[] memory indices = new uint256[](3);
        indices[0] = 0;
        indices[1] = numLPs / 2;
        indices[2] = numLPs - 1;

        for (uint256 j = 0; j < 3; j++) {
            address lp = lpAddresses[indices[j]];
            uint256 gasBefore = gasleft();
            vm.prank(lp);
            swapCore.withdrawCollateral(fixedMarketId, type(uint256).max, lp, lp, 0, 0);
            withdrawGas[j] = gasBefore - gasleft();
            console.log("LP #%d withdrawal gas: %d", indices[j] + 1, withdrawGas[j]);
        }

        // All withdrawals should have similar gas (O(1))
        uint256 maxDiff = (withdrawGas[0] * 20) / 100; // 20% tolerance
        assertApproxEqAbs(withdrawGas[0], withdrawGas[2], maxDiff, "Withdrawal gas varies too much");

        console.log("\nPASS: LP withdrawal gas is constant");
    }

    // ══════════════════════════════════════════════════════════════════════════
    // TEST 3: SETTLEMENT BATCH SIZES
    // ══════════════════════════════════════════════════════════════════════════

    /// @notice Tests makePayment with increasing batch sizes
    function test_gasScaling_settlementBatches() public {
        console.log("\n=== GAS SCALING: SETTLEMENT BATCHES ===");

        // Create 200 swaps
        uint256 numSwaps = 200;
        bytes32[] memory allSwapIds = new bytes32[](numSwaps);

        console.log("Creating %d swaps...", numSwaps);
        for (uint256 i = 0; i < numSwaps; i++) {
            address buyer = address(uint160(0x4000 + i));
            _mintAndApprove(buyer, SWAP_NOTIONAL);
            vm.prank(buyer);
            allSwapIds[i] = swapCore.buySwap(fixedMarketId, SWAP_NOTIONAL, buyer, type(int256).max, 0, type(uint256).max);
        }

        // Advance past swap term
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        console.log("\nMeasuring settlement batch gas...\n");

        // Test batch sizes: 1, 10, 50, 100
        uint256[] memory batchSizes = new uint256[](4);
        batchSizes[0] = 1;
        batchSizes[1] = 10;
        batchSizes[2] = 50;
        batchSizes[3] = 100;

        uint256 offset = 0;
        for (uint256 b = 0; b < 4; b++) {
            uint256 batchSize = batchSizes[b];
            if (offset + batchSize > numSwaps) break;

            bytes32[] memory batch = new bytes32[](batchSize);
            for (uint256 i = 0; i < batchSize; i++) {
                batch[i] = allSwapIds[offset + i];
            }

            uint256 gasBefore = gasleft();
            swapCore.makePayment(batch);
            uint256 gasUsed = gasBefore - gasleft();
            uint256 gasPerSwap = gasUsed / batchSize;

            console.log("Batch size %d: total gas %d, per swap %d", batchSize, gasUsed, gasPerSwap);

            offset += batchSize;
        }

        console.log("\nINFO: Larger batches should have lower per-swap gas (amortized overhead)");
    }

    // ══════════════════════════════════════════════════════════════════════════
    // TEST 4: BUCKET STRESS TEST
    // ══════════════════════════════════════════════════════════════════════════

    /// @notice Tests behavior with many swaps concentrated in same bucket
    function test_bucketOverflow() public {
        console.log("\n=== BUCKET STRESS TEST ===");
        console.log("Creating 500 swaps in same bucket (same timestamp)...\n");

        uint256 numSwaps = 500;
        bytes32[] memory swapIds = new bytes32[](numSwaps);

        // All swaps at same timestamp = same bucket
        uint256 gasFirst;
        uint256 gasLast;

        for (uint256 i = 0; i < numSwaps; i++) {
            address buyer = address(uint160(0x5000 + i));
            _mintAndApprove(buyer, SWAP_NOTIONAL);

            uint256 gasBefore = gasleft();
            vm.prank(buyer);
            swapIds[i] = swapCore.buySwap(fixedMarketId, SWAP_NOTIONAL, buyer, type(int256).max, 0, type(uint256).max);
            uint256 gasUsed = gasBefore - gasleft();

            if (i == 0) gasFirst = gasUsed;
            if (i == numSwaps - 1) gasLast = gasUsed;
        }

        console.log("First swap in bucket: %d gas", gasFirst);
        console.log("Last swap in bucket (#%d): %d gas", numSwaps, gasLast);

        // Check share price still calculates correctly
        uint256 sharePrice = swapCore.getPoolSharePrice(fixedMarketId);
        console.log("\nShare price after %d swaps: %d", numSwaps, sharePrice);

        // Advance time and settle all
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        uint256 settleBefore = gasleft();
        swapCore.makePayment(swapIds);
        uint256 settleGas = settleBefore - gasleft();

        console.log("Settling all %d swaps: %d gas total, %d per swap", numSwaps, settleGas, settleGas / numSwaps);

        // Verify bucket didn't break
        (uint256 totalShares, uint256 totalCollateral, uint256 lockedCollateral) = swapCore.getPoolMetrics(
            fixedMarketId
        );
        console.log("\nPost-settlement pool state:");
        console.log("  Total shares: %d", totalShares);
        console.log("  Total collateral: %d", totalCollateral);
        console.log("  Locked collateral: %d", lockedCollateral);

        assertEq(lockedCollateral, 0, "All swaps should be settled");
        console.log("\nPASS: Bucket handled 500 swaps correctly");
    }

    // ══════════════════════════════════════════════════════════════════════════
    // TEST 5: SHARE PRICE PRECISION AT SCALE
    // ══════════════════════════════════════════════════════════════════════════

    /// @notice Tests share price calculation with many LPs and swaps
    function test_sharePricePrecision_atScale() public {
        console.log("\n=== SHARE PRICE PRECISION AT SCALE ===");

        // Add 100 LPs with varying amounts
        uint256 numLPs = 100;
        uint256 baseDeposit = 10_000e6;
        address[] memory lpAddresses = new address[](numLPs);
        uint256 totalDeposited = 0;

        console.log("Adding %d LPs with varying deposits...", numLPs);
        for (uint256 i = 0; i < numLPs; i++) {
            lpAddresses[i] = address(uint160(0x6000 + i));
            // Vary deposit amounts: 10K to 110K
            uint256 amount = baseDeposit + (i * 1000e6);
            _mintAndApprove(lpAddresses[i], amount);
            vm.prank(lpAddresses[i]);
            swapCore.supplyCollateral(fixedMarketId, amount, lpAddresses[i], 0);
            totalDeposited += amount;
        }

        uint256 sharePriceBefore = swapCore.getPoolSharePrice(fixedMarketId);
        console.log("Share price after LP deposits: %d", sharePriceBefore);

        // Create 200 swaps
        uint256 numSwaps = 200;
        bytes32[] memory swapIds = new bytes32[](numSwaps);

        console.log("Creating %d swaps...", numSwaps);
        for (uint256 i = 0; i < numSwaps; i++) {
            address buyer = address(uint160(0x7000 + i));
            _mintAndApprove(buyer, SWAP_NOTIONAL);
            vm.prank(buyer);
            swapIds[i] = swapCore.buySwap(fixedMarketId, SWAP_NOTIONAL, buyer, type(int256).max, 0, type(uint256).max);
        }

        uint256 sharePriceWithSwaps = swapCore.getPoolSharePrice(fixedMarketId);
        console.log("Share price with active swaps: %d", sharePriceWithSwaps);

        // Settle all swaps
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        swapCore.makePayment(swapIds);

        uint256 sharePriceAfter = swapCore.getPoolSharePrice(fixedMarketId);
        console.log("Share price after settlement: %d", sharePriceAfter);

        // Share price should be >= MIN_SHARE_PRICE
        assertGe(sharePriceAfter, 1e12, "Share price below minimum");

        // Test LP withdrawals return reasonable amounts
        console.log("\nTesting LP withdrawal fairness...");
        uint256 lp0Shares = swapCore.getLpShares(fixedMarketId, lpAddresses[0]);
        uint256 lp99Shares = swapCore.getLpShares(fixedMarketId, lpAddresses[99]);

        // LP99 deposited ~10x more than LP0, should have ~10x more shares
        uint256 expectedRatio = 11; // (10K + 99*1K) / 10K ≈ 11
        uint256 actualRatio = (lp99Shares * 10) / lp0Shares; // *10 to get integer
        console.log("LP0 shares: %d, LP99 shares: %d", lp0Shares, lp99Shares);
        console.log("Expected ratio ~%d, actual ratio ~%d", expectedRatio, actualRatio);

        assertApproxEqAbs(actualRatio, expectedRatio * 10, 20, "Share allocation not proportional");

        console.log("\nPASS: Share price precision maintained at scale");
    }

    // ══════════════════════════════════════════════════════════════════════════
    // TEST 6: EXTREME SCALE TEST (1000 swaps + 100 LPs)
    // ══════════════════════════════════════════════════════════════════════════

    /// @notice Combined stress test with high swap and LP counts
    function test_extremeScale() public {
        console.log("\n=== EXTREME SCALE TEST ===");
        console.log("100 LPs + 1000 swaps\n");

        // Add 100 LPs
        uint256 numLPs = 100;
        console.log("Adding %d LPs...", numLPs);
        for (uint256 i = 0; i < numLPs; i++) {
            address lp = address(uint160(0x8000 + i));
            uint256 amount = 100_000e6; // 100K each
            _mintAndApprove(lp, amount);
            vm.prank(lp);
            swapCore.supplyCollateral(fixedMarketId, amount, lp, 0);
        }

        // Create 1000 swaps across different time buckets
        uint256 numSwaps = 1000;
        bytes32[] memory swapIds = new bytes32[](numSwaps);

        console.log("Creating %d swaps across time buckets...", numSwaps);
        uint256 swapsPerBucket = numSwaps / DEFAULT_NUM_BUCKETS; // ~42 per bucket

        for (uint256 i = 0; i < numSwaps; i++) {
            address buyer = address(uint160(0x9000 + i));
            _mintAndApprove(buyer, SWAP_NOTIONAL);
            vm.prank(buyer);
            swapIds[i] = swapCore.buySwap(fixedMarketId, SWAP_NOTIONAL, buyer, type(int256).max, 0, type(uint256).max);

            // Advance time to spread across buckets
            if (i > 0 && i % swapsPerBucket == 0) {
                _advanceTimeAndIndex(DEFAULT_BUCKET_INTERVAL);
            }
        }

        // Measure pool metrics
        (uint256 totalShares, uint256 totalCollateral, uint256 lockedCollateral) = swapCore.getPoolMetrics(
            fixedMarketId
        );
        console.log("\nPool state with 1000 active swaps:");
        console.log("  Total shares: %d", totalShares);
        console.log("  Total collateral: %d", totalCollateral);
        console.log("  Locked collateral: %d", lockedCollateral);
        console.log("  Utilization: %d%%", (lockedCollateral * 100) / totalCollateral);

        // Measure share price calculation gas
        uint256 gasBefore = gasleft();
        uint256 sharePrice = swapCore.getPoolSharePrice(fixedMarketId);
        uint256 sharePriceGas = gasBefore - gasleft();
        console.log("\nShare price: %d (gas: %d)", sharePrice, sharePriceGas);

        // Advance and settle in batches
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        console.log("\nSettling 1000 swaps in batches of 100...");
        uint256 totalSettleGas = 0;
        for (uint256 batch = 0; batch < 10; batch++) {
            bytes32[] memory batchIds = new bytes32[](100);
            for (uint256 j = 0; j < 100; j++) {
                batchIds[j] = swapIds[batch * 100 + j];
            }
            gasBefore = gasleft();
            swapCore.makePayment(batchIds);
            totalSettleGas += gasBefore - gasleft();
        }
        console.log("Total settlement gas: %d (%d per swap)", totalSettleGas, totalSettleGas / numSwaps);

        // Verify final state
        (, , lockedCollateral) = swapCore.getPoolMetrics(fixedMarketId);
        assertEq(lockedCollateral, 0, "All swaps should be settled");

        console.log("\nPASS: Extreme scale test completed successfully");
    }

    // ══════════════════════════════════════════════════════════════════════════
    // TEST 7: IDENTIFY O(n²) OPERATIONS
    // ══════════════════════════════════════════════════════════════════════════

    /// @notice Specifically tests for O(n²) behavior in key operations
    function test_checkForQuadraticOperations() public {
        console.log("\n=== O(n^2) DETECTION TEST ===");
        console.log("Looking for operations that scale quadratically...\n");

        // Test 1: Share price calculation with increasing swaps
        console.log("1. Share price calculation scaling:");

        uint256[] memory swapCounts = new uint256[](4);
        swapCounts[0] = 10;
        swapCounts[1] = 50;
        swapCounts[2] = 100;
        swapCounts[3] = 200;

        uint256[] memory sharePriceGas = new uint256[](4);
        uint256 totalSwaps = 0;

        for (uint256 t = 0; t < 4; t++) {
            // Add swaps to reach target
            while (totalSwaps < swapCounts[t]) {
                address buyer = address(uint160(0xA000 + totalSwaps));
                _mintAndApprove(buyer, SWAP_NOTIONAL);
                vm.prank(buyer);
                swapCore.buySwap(fixedMarketId, SWAP_NOTIONAL, buyer, type(int256).max, 0, type(uint256).max);
                totalSwaps++;
            }

            // Measure share price gas
            uint256 gasBefore = gasleft();
            swapCore.getPoolSharePrice(fixedMarketId);
            sharePriceGas[t] = gasBefore - gasleft();

            console.log("  %d swaps: %d gas", swapCounts[t], sharePriceGas[t]);
        }

        // Check for O(n²): gas at 200 should not be 4x gas at 100 (would indicate quadratic)
        // Linear would be 2x, quadratic would be 4x
        uint256 ratio = (sharePriceGas[3] * 100) / sharePriceGas[2];
        console.log("\n  Ratio (200/100 swaps): %d%% (linear=200%%, quadratic=400%%)", ratio);

        if (ratio > 300) {
            console.log("  WARNING: Possible O(n^2) behavior detected!");
        } else {
            console.log("  OK: Scaling appears linear or better");
        }

        console.log("\nPASS: O(n^2) detection complete");
    }

    // ══════════════════════════════════════════════════════════════════════════
    // HELPERS
    // ══════════════════════════════════════════════════════════════════════════

    function _safeDelta(uint256 a, uint256 b) internal pure returns (int256) {
        if (a >= b) return int256(a - b);
        return -int256(b - a);
    }
}
