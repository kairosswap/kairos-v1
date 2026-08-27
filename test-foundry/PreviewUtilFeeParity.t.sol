// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/SwapFormulas.sol";
// Named import: pull in only `Views`, not the inline `ISwapCore` it declares.
import { Views } from "../contracts/lib/Views.sol";

/// @title PreviewUtilFeeParity
/// @notice Pins Views.previewUtilizationFee to the fee SwapCore.buySwap actually charges. The
///         seasoning logic is a single shared pure core (SwapFormulas.seasonedUtilizationFee), but
///         the view feeds it state read off-chain (utilAcc getter + markets() pool) while buySwap
///         feeds it storage; these tests prove the two paths agree in the same block, so an
///         off-chain quote can never drift from the on-chain charge.
contract PreviewUtilFeeParityTest is BaseTest {
    Views internal views;

    uint256 internal constant BASE_DEPOSIT = 1_000_000e6; // incumbent liquidity (C)

    function setUp() public override {
        super.setUp();
        views = new Views(address(swapCore));
    }

    // ── Helpers ─────────────────────────────────────────────────────────────

    /// @dev Notional capacity a given collateral amount can back at the default rate/term/leverage.
    function _liq(uint256 collateral) internal pure returns (uint256) {
        return
            SwapFormulas.calculateAvailableLiquidity(
                collateral,
                DEFAULT_BASE_RATE,
                DEFAULT_SWAP_TERM,
                DEFAULT_LIQ_THRESHOLD // leverageMultiplier
            );
    }

    /// @dev Reads the stored utilization fee (SwapPosition field 11) for a swap.
    function _readUtilFee(bytes32 swapId) internal view returns (uint256 utilFee) {
        (, , , , , , , , , , , utilFee, , ) = swapCore.swapPositions(swapId);
    }

    /// @dev Quotes via the view, then proves the next buy in the SAME block charges exactly that.
    ///      Preview is read before the snapshot; the buy is executed, its fee read, then reverted —
    ///      so no time/state advances between quote and charge.
    function _assertParity(bytes32 marketId, uint256 notional, string memory label) internal {
        uint256 previewed = views.previewUtilizationFee(marketId, notional);

        uint256 snap = vm.snapshotState();
        bytes32 swapId = _buySwap(buyer1, marketId, notional);
        uint256 charged = _readUtilFee(swapId);
        vm.revertToState(snap);

        assertEq(previewed, charged, label);
    }

    // ── 1. Seasoned pool, trade within capacity ─────────────────────────────

    function test_parity_seasonedPool() public {
        _supplyCollateral(lp1, fixedMarketId, BASE_DEPOSIT); // bootstrap: EMA = C
        _assertParity(fixedMarketId, _liq(BASE_DEPOSIT) / 2, "preview must equal charge on a seasoned pool");
    }

    // ── 2. JIT (unseasoned) deposit: preview must equal the high charged fee ─

    function test_parity_jitDeposit() public {
        _supplyCollateral(lp1, fixedMarketId, BASE_DEPOSIT); // EMA = C
        _supplyCollateral(lp2, fixedMarketId, 9 * BASE_DEPOSIT); // spot 10C, EMA ~ C (unseasoned)
        _assertParity(fixedMarketId, _liq(BASE_DEPOSIT) / 2, "preview must track the unseasoned charge");
    }

    // ── 3. Over seasoned capacity: blended excess at f(100%) ────────────────

    function test_parity_overCapacity() public {
        _supplyCollateral(lp1, fixedMarketId, BASE_DEPOSIT); // seasoned EMA = C
        _supplyCollateral(lp2, fixedMarketId, 100 * BASE_DEPOSIT); // spot 101C, EMA ~ C

        uint256 cap = _liq(BASE_DEPOSIT); // seasoned available capacity
        _assertParity(fixedMarketId, cap + cap / 2, "preview must match the over-capacity blend");
    }

    // ── 4. Fully seasoned: preview must equal the lowered charge ─────────────

    function test_parity_fullySeasoned() public {
        _supplyCollateral(lp1, fixedMarketId, BASE_DEPOSIT); // EMA = C
        _supplyCollateral(lp2, fixedMarketId, 9 * BASE_DEPOSIT);
        _advanceTime(3600 + 1); // full window: EMA decays to 10C
        vm.roll(block.number + 1);
        _assertParity(fixedMarketId, _liq(BASE_DEPOSIT) / 2, "preview must equal the seasoned-low charge");
    }

    // ── 5. Fuzz: parity across the full spot capacity (fit + over-capacity) ──

    function testFuzz_parity(uint256 notional) public {
        _supplyCollateral(lp1, fixedMarketId, BASE_DEPOSIT); // seasoned EMA = C
        _supplyCollateral(lp2, fixedMarketId, 100 * BASE_DEPOSIT); // spot 101C, EMA ~ C

        // Bound to [seasoned-cap/100, 99% of spot capacity]: low end fits seasoned capacity, high
        // end exceeds it (exercising the blend) while staying clear of the spot ceiling so buySwap's
        // LP-collateral gate (E404, tightened by I-04 ceil rounding right at the boundary) doesn't
        // reject the probe buy. Parity of the fee itself holds across the whole range.
        uint256 spotCap = _liq(101 * BASE_DEPOSIT);
        notional = bound(notional, _liq(BASE_DEPOSIT) / 100, (spotCap * 99) / 100);

        _assertParity(fixedMarketId, notional, "preview must equal charge for any in-capacity notional");
    }
}
