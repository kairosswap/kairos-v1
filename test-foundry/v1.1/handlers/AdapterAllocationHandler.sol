// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import "../../../contracts/SwapCore.sol";
import "../../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../mocks/v1.1/MockVaultV2.sol";
import "../../base/BaseTest.sol";

/// @title AdapterAllocationHandler
/// @notice Stateful handler driving every path that can move a KairosMarketAdapter's reported
///         allocation: both report sites (allocate, deallocate), both deallocate callers (the
///         allocator and the permissionless forcer), all three deallocate encodings (partial, full,
///         sweep), plus donations and time/block advances to unblock the deposit↔withdraw lock.
///         `handler_deallocateToDust` is the one guided action — it sizes the largest legal partial
///         (fullValue - 1), which on a below-par pool is what leaves a residual worth zero units and
///         drives the adapter into the dust-anchored state. Everything else is free fuzz, so the
///         fuzzer reaches that state through arbitrary interleavings rather than the single scripted
///         order MarketAdapterDustZeroMirror pins.
///
///         Every action is try/caught: most reverts here are legitimate (a partial below one unit,
///         an exhausted vault balance, a leak guard) and should not end the sequence. Ghost counters
///         increment only on success, so `afterInvariant`'s positive control counts real coverage.
contract AdapterAllocationHandler is Test {
    SwapCore public swapCore;
    MockVaultV2 public vault;
    KairosMarketAdapter public adapter;
    TestERC20 public token;
    bytes32 public marketId;

    address public allocator;
    address public forcer;

    /// @dev Per-action success counts, read by the invariant suite's positive control.
    mapping(string => uint256) public callCounts;

    /// @notice Times a completed action left the adapter holding shares that value to zero units —
    ///         the state the dust anchor exists for. The whole point of the invariant run is that
    ///         this is reached, so `afterInvariant` fails the run if it stays at zero.
    uint256 public ghost_anchoredObservations;

    /// @notice Times a completed action left the mirror at zero (necessarily with nothing held).
    uint256 public ghost_zeroMirrorObservations;

    /// @notice Allocator sweeps that reverted. Must stay at zero — see `handler_sweep`.
    uint256 public ghost_sweepReverts;

    constructor(
        SwapCore _swapCore,
        MockVaultV2 _vault,
        KairosMarketAdapter _adapter,
        TestERC20 _token,
        bytes32 _marketId,
        address _allocator,
        address _forcer
    ) {
        swapCore = _swapCore;
        vault = _vault;
        adapter = _adapter;
        token = _token;
        marketId = _marketId;
        allocator = _allocator;
        forcer = _forcer;
    }

    // ── Handler actions ───────────────────────────────────────────────

    function handler_allocate(uint256 amountSeed) external {
        uint256 amount = bound(amountSeed, 1e6, 500_000e6);
        if (token.balanceOf(address(vault)) < amount) return;
        vm.prank(allocator);
        try vault.allocate(address(adapter), _allocateData(), amount) {
            callCounts["allocate"]++;
            _observe();
        } catch {}
    }

    function handler_deallocatePartial(uint256 amountSeed) external {
        uint256 fullValue = _burnableValue();
        if (fullValue < 2) return;
        uint256 amount = bound(amountSeed, 1, fullValue - 1);
        vm.prank(allocator);
        try vault.deallocate(address(adapter), _withdrawData(), amount) {
            callCounts["deallocatePartial"]++;
            _observe();
        } catch {}
    }

    /// @dev The largest legal partial. On a below-par pool this is what strands a residual worth
    ///      under one base unit, which is the only way a held position revalues to zero.
    function handler_deallocateToDust() external {
        uint256 fullValue = _burnableValue();
        if (fullValue < 2) return;
        vm.prank(allocator);
        try vault.deallocate(address(adapter), _withdrawData(), fullValue - 1) {
            callCounts["deallocateToDust"]++;
            _observe();
        } catch {}
    }

    function handler_deallocateFull() external {
        vm.prank(allocator);
        try vault.deallocate(address(adapter), _fullData(), 0) {
            callCounts["deallocateFull"]++;
            _observe();
        } catch {}
    }

    function handler_forcePartial(uint256 amountSeed) external {
        uint256 fullValue = _burnableValue();
        if (fullValue < 2) return;
        uint256 amount = bound(amountSeed, 1, fullValue - 1);
        vm.prank(forcer);
        try vault.forceDeallocate(address(adapter), _withdrawData(), amount, forcer) {
            callCounts["forcePartial"]++;
            _observe();
        } catch {}
    }

    /// @dev An allocator sweep must succeed from EVERY state this handler can reach: with a position
    ///      held the mirror is anchored above zero, and with nothing held the zero-mirror no-op
    ///      reports empty ids so the vault's per-id loop — and its ZeroAllocation guard with it — is
    ///      skipped. Nothing else in the sweep path can revert here. So a reverting sweep means the
    ///      recovery channel has closed, which is the failure the no-op exists to prevent; record it
    ///      rather than swallowing it, and let `invariant_theSweepChannelNeverCloses` fail the run.
    function handler_sweep() external {
        vm.prank(allocator);
        try vault.deallocate(address(adapter), _sweepData(), 0) {
            callCounts["sweep"]++;
            _observe();
        } catch {
            ghost_sweepReverts++;
        }
    }

    /// @dev Tokens landing on the adapter outside the LP position. They are not in `_realAssets()`,
    ///      so they never move a report — but they are what a sweep at a zero mirror must recover.
    function handler_donate(uint256 amountSeed) external {
        token.mint(address(adapter), bound(amountSeed, 1, 1_000e6));
        callCounts["donate"]++;
    }

    /// @dev Clears the 1-block deposit↔withdraw lock and keeps the rate index fresh.
    function handler_advance(uint256 seed) external {
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + bound(seed, 1, 2 days));
        try swapCore.updateMarketRateIndex(marketId) {} catch {}
        callCounts["advance"]++;
    }

    // ── Internals ─────────────────────────────────────────────────────

    /// @dev What the position would pay out right now, at the burn price a partial transacts on.
    function _burnableValue() internal view returns (uint256) {
        uint256 shares = swapCore.getLpShares(marketId, address(adapter));
        if (shares == 0) return 0;
        return Math.mulDiv(shares, swapCore.getPoolBurnPrice(marketId), 1e18);
    }

    function _observe() internal {
        if (swapCore.getLpShares(marketId, address(adapter)) > 0 && adapter.realAssets() == 0) {
            ghost_anchoredObservations++;
        }
        if (adapter.lastReportedAllocation() == 0) ghost_zeroMirrorObservations++;
    }

    function _allocateData() internal view returns (bytes memory) {
        return abi.encode(marketId, uint256(0));
    }

    function _withdrawData() internal view returns (bytes memory) {
        return abi.encode(uint8(0), marketId, uint256(0), false);
    }

    function _fullData() internal view returns (bytes memory) {
        return abi.encode(uint8(0), marketId, uint256(0), true);
    }

    function _sweepData() internal pure returns (bytes memory) {
        return abi.encode(uint8(1));
    }
}
