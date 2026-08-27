// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { Utils } from "../contracts/lib/Utils.sol";
import { Types } from "../contracts/interfaces/Types.sol";

/// @dev Harness exposing the internal `Utils._applyPoolValueChanges` for direct unit
///      testing. The function is the shared pool-accounting primitive behind both the
///      settlement path (Utils.settleSwap) and the liquidation path (Utils.liquidateSwap),
///      so its return value is exactly the `collateralZeroed` flag that SwapCore turns
///      into a `PoolCollateralZeroed` event.
contract PoolValueChangeHarness {
    Types.Pool internal pool;

    function setCollateral(uint256 c) external {
        pool.totalCollateral = c;
    }

    function totalCollateral() external view returns (uint256) {
        return pool.totalCollateral;
    }

    function applyChanges(uint256 increase, uint256 decrease) external returns (bool) {
        return Utils._applyPoolValueChanges(pool, increase, decrease);
    }
}

/// @notice L-11 regression coverage for the pool-collateral-zeroed signal.
///
///         The bug was twofold: (1) `_applyPoolValueChanges` only reported a zeroing when
///         the decrease *strictly exceeded* collateral, missing the exact-drain
///         (decrease == collateral) case; and (2) `Utils.liquidateSwap` discarded the
///         return entirely on the pool-liquidation branch. This suite pins the shared
///         primitive (1) deterministically. The liquidation plumbing (2) — capturing the
///         flag and emitting `PoolCollateralZeroed` in SwapCore.liquidateSwap — is a
///         mechanical pass-through exercised by the existing liquidation suites; driving a
///         real pool to exactly zero through protocol economics is impractical (a near-
///         total wipe takes thousands of settlements, as documented in
///         MarketAdapterWipedPoolGuard.t.sol), which is why the primitive is unit-tested.
contract PoolCollateralZeroedUnitTest is Test {
    PoolValueChangeHarness harness;

    function setUp() public {
        harness = new PoolValueChangeHarness();
    }

    /// The core fix: an exact drain (decrease == collateral) reports zeroed = true.
    function test_applyPoolValueChanges_exactDrain_reportsZeroed() public {
        harness.setCollateral(100e6);
        bool zeroed = harness.applyChanges(0, 100e6);
        assertTrue(zeroed, "exact drain must report collateralZeroed");
        assertEq(harness.totalCollateral(), 0, "collateral fully drained");
    }

    /// An underwater decrease (decrease > collateral) still reports zeroed (unchanged).
    function test_applyPoolValueChanges_underwater_reportsZeroed() public {
        harness.setCollateral(100e6);
        bool zeroed = harness.applyChanges(0, 150e6);
        assertTrue(zeroed, "underwater decrease must report collateralZeroed");
        assertEq(harness.totalCollateral(), 0, "collateral clamped to zero");
    }

    /// A partial decrease leaves collateral positive and reports false.
    function test_applyPoolValueChanges_partial_reportsNotZeroed() public {
        harness.setCollateral(100e6);
        bool zeroed = harness.applyChanges(0, 40e6);
        assertFalse(zeroed, "partial decrease must not report zeroed");
        assertEq(harness.totalCollateral(), 60e6, "collateral reduced by the decrease");
    }

    /// A decrease against an already-empty pool must NOT report a spurious zeroing.
    function test_applyPoolValueChanges_alreadyEmpty_reportsNotZeroed() public {
        harness.setCollateral(0);
        bool zeroed = harness.applyChanges(0, 50e6);
        assertFalse(zeroed, "already-empty pool has no positive->zero transition");
        assertEq(harness.totalCollateral(), 0, "stays empty");
    }

    /// A pure increase never zeroes.
    function test_applyPoolValueChanges_increaseOnly_reportsNotZeroed() public {
        harness.setCollateral(100e6);
        bool zeroed = harness.applyChanges(50e6, 0);
        assertFalse(zeroed, "increase-only must not report zeroed");
        assertEq(harness.totalCollateral(), 150e6, "collateral increased");
    }
}
