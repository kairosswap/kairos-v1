// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SwapCore } from "../contracts/SwapCore.sol";
import { Admin } from "../contracts/Admin.sol";
import { Types } from "../contracts/interfaces/Types.sol";
import { ICumulativeRateOracle, ITenorRateOracle, IPokeable } from "../contracts/interfaces/External.sol";

interface ISwapStoreGovernorFork {
    function owner() external view returns (address);
    function IMPLEMENTATION_TIMELOCK() external view returns (uint256);
    function pendingImplementationActivation() external view returns (uint256);
    function queueImplementation(address newImplementation) external;
    function cancelPendingImplementation() external;
    function activateImplementation() external;
}

interface ISwapStoreFork {
    function kairosImplementation() external view returns (address);
}

/**
 * @notice Mainnet-fork rehearsal of the SwapCore upgrade that ships the per-market early-exit payout
 *         cap. Runs the real SwapStoreGovernor queue → timelock → activate path onto the live
 *         SwapStore, with this branch's SwapCore and freshly deployed libraries, then checks:
 *           - every live market's stored config is byte-identical and reads uncapped;
 *           - on a live market, a winning and a losing early exit pay out exactly as they would have
 *             on the deployed implementation at the same block, and are valued at that payout before
 *             the early-exit fee (buyer-adapter NAV excludes it, since maturity settlement charges none);
 *           - a market created after the upgrade with the cap on pays a winner only what it posted.
 *
 *         The upgrade ships everything merged since the deployed implementation, not only the cap, so
 *         an equality failure here is a real behaviour change for live swaps, from whichever change.
 *
 *         Runs only on a mainnet fork, via --fork-url so the linked libraries deploy into the fork;
 *         self-skips otherwise (CI sets none):
 *
 *           forge test --match-contract EarlyExitCapUpgradeFork --fork-url <mainnet rpc> \
 *             [--fork-block-number <n>] -vv
 */
contract EarlyExitCapUpgradeForkTest is Test {
    address internal constant STORE = 0x8d271F5196Dd19E9C4A117ff8053285134582895;
    address internal constant GOVERNOR = 0x5eE50B1269158AdE85d3713B2fE9856c9C31Af1E;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    // deployments/mainnet: the USDC 30d pair's oracle wiring (12h-window base-rate stack).
    address internal constant USDC_INDEX = 0x2beE013B25413353a35Cc8Eb1B642660724BF380;
    address internal constant BASE_RING = 0x0340af51A60d81B5cD9C340B7d565f441d30F184;
    address internal constant BASE_FIXED = 0xA02eF38209FDd5AcC6e1e2A35eeEC7FeC98b9a06;
    address internal constant BASE_FLOATING = 0xF6dB5506cD9Bbc8A6a43ff5556FC9BE3B8e00642;
    address internal constant PREMIUM_30D_UP = 0x5739c7Fc6114b6aEC7669cb7c3137cf8a80F203A;
    address internal constant PREMIUM_30D_LO = 0x0cFfe794F861B0Fe589845318CA006D2392eFD77;

    // USDC-AAVE-V3-30D, live since 2026-09-09 (tasks/prodMarkets.config.ts): early exit on at 25%.
    bytes32 internal constant USDC_30D_FIXED = 0x97cfc9d38d152bb8b35b639d5481d30c9b70ab17f76f1fddb94055a237bf0587;
    uint256 internal constant USDC_30D_EARLY_EXIT_FEE = 0.25e18;

    uint256 internal constant LP_AMOUNT = 100_000e6;
    uint256 internal constant NOTIONAL = 1_000_000e6;
    uint256 internal constant HOLD = 6 hours;
    // Winner setup: the reference index accrues ~100% annualized over HOLD (a gain well inside the
    // pool-side liquidation threshold), and the fixed-side base quote triples so the remaining leg is
    // buyer-favorable and forfeited rather than fee-adverse.
    uint256 internal constant INDEX_BUMP_WAD = 1e18 + (1e18 * HOLD) / 365 days;
    int256 internal constant BASE_MULTIPLIER = 3;

    SwapCore internal constant core = SwapCore(payable(STORE));

    bool internal forkReady;
    address internal buyer;
    address internal lp;
    uint256 internal entryIndex;

    struct Outcome {
        uint256 value; // getBuyerSettlementValue before the exit
        uint256 payout; // settlementPayouts after the exit
        uint256 received; // buyer's token balance change across the exit
    }

    function setUp() public {
        if (block.chainid != 1) return;
        forkReady = true;
        buyer = makeAddr("buyer");
        lp = makeAddr("lp");
    }

    modifier onFork() {
        if (!forkReady) {
            vm.skip(true);
            return;
        }
        _;
    }

    // ── Upgrade ────────────────────────────────────────────────────────────

    function test_fork_upgradeKeepsLiveMarketsUncappedAndUnchanged() public onFork {
        bytes32[] memory ids = core.getAllMarketIds();
        assertGt(ids.length, 0, "control: live markets exist");
        bytes32[] memory before = new bytes32[](ids.length);
        for (uint256 i; i < ids.length; i++) before[i] = _marketHash(ids[i]);
        // The launch release has no CORE_VERSION: a reverting call is version 1.
        (bool versioned,) = STORE.staticcall(abi.encodeCall(SwapCore.CORE_VERSION, ()));
        assertFalse(versioned, "control: the live implementation is the launch release");

        address impl = _upgrade();

        assertEq(ISwapStoreFork(STORE).kairosImplementation(), impl);
        assertEq(core.CORE_VERSION(), 2, "one more than the launch release");
        for (uint256 i; i < ids.length; i++) {
            assertEq(_marketHash(ids[i]), before[i], "stored market config changed");
            assertFalse(core.earlyExitGainCapped(ids[i]), "live market reads capped");
        }
    }

    // ── Live market: identical exits before and after ──────────────────────

    /// @notice Two BUY_FIXED positions on the live USDC 30d market: one exited at a loss on the real
    ///         oracles, one exited in the money after a rate spike. Both paths start from the same
    ///         fork state; only the implementation differs.
    function test_fork_liveMarketExitsUnchangedByUpgrade() public onFork {
        _supply(USDC_30D_FIXED);
        bytes32 loser = _buy(USDC_30D_FIXED);
        bytes32 winner = _buy(USDC_30D_FIXED);
        _hold();
        uint256 loserPosted = _posted(loser);
        uint256 winnerPosted = _posted(winner);

        uint256 snap = vm.snapshotState();
        (Outcome memory losePre, Outcome memory winPre) = _loseThenWin(loser, winner);
        assertLt(losePre.payout, loserPosted, "control: loser pays a loss");
        assertGt(winPre.payout, winnerPosted, "control: uncapped winner is paid a gain");

        vm.revertToState(snap);
        _upgrade();
        (Outcome memory losePost, Outcome memory winPost) = _loseThenWin(loser, winner);

        assertEq(winPost.payout, winPre.payout, "winner payout changed");
        assertEq(winPost.received, winPre.received, "winner transfer changed");
        assertEq(losePost.payout, losePre.payout, "loser payout changed");
        assertEq(losePost.received, losePre.received, "loser transfer changed");
        assertEq(winPost.payout, _lessFee(winPost.value, winnerPosted), "winner valued at the payout before the fee");
        assertEq(losePost.payout, _lessFee(losePost.value, loserPosted), "loser valued at the payout before the fee");
    }

    // ── New capped market after the upgrade ────────────────────────────────

    function test_fork_newCappedMarketPaysWinnerOnlyPosted() public onFork {
        _upgrade();
        (bytes32 fixedId, bytes32 floatingId) = _createCapped30d();
        assertTrue(core.earlyExitGainCapped(fixedId));
        assertTrue(core.earlyExitGainCapped(floatingId));

        _supply(fixedId);
        bytes32 winner = _buy(fixedId);
        _hold();
        _spike();

        (uint256 gain, uint8 recipient) = core.getSwapNetAmount(winner);
        assertEq(recipient, 1, "control: buyer is owed");
        assertGt(gain, 0, "control: accrued gain is nonzero");

        uint256 posted = _posted(winner);
        Outcome memory o = _exit(winner);
        assertGt(o.value, posted, "valuation counts the gain held to expiry");
        assertEq(o.payout, posted, "capped exit pays collateral + bounty");
        assertEq(o.received, posted);
    }

    // ── Helpers ────────────────────────────────────────────────────────────

    /// @dev Real governor path; the clock is put back afterwards so pre/post reads see the same
    ///      oracle state. The governor's only probe of the candidate is admin(). Timestamps come from
    ///      vm.getBlockTimestamp(): under via-IR a cached block.timestamp can re-read the warped value.
    function _upgrade() internal returns (address impl) {
        uint256 t0 = vm.getBlockTimestamp();
        impl = address(new SwapCore(address(core.admin())));
        ISwapStoreGovernorFork gov = ISwapStoreGovernorFork(GOVERNOR);
        vm.startPrank(gov.owner());
        if (gov.pendingImplementationActivation() != 0) gov.cancelPendingImplementation();
        gov.queueImplementation(impl);
        vm.warp(t0 + gov.IMPLEMENTATION_TIMELOCK());
        gov.activateImplementation();
        vm.stopPrank();
        vm.warp(t0);
    }

    function _marketHash(bytes32 id) internal view returns (bytes32) {
        (bool ok, bytes memory ret) = STORE.staticcall(abi.encodeWithSignature("markets(bytes32)", id));
        assertTrue(ok, "markets() read failed");
        return keccak256(ret);
    }

    /// @dev Low-level: the deployed implementation's supplyCollateral returns nothing, this branch's
    ///      returns (shares, positionValue), so a typed call would fail to decode pre-upgrade.
    function _supply(bytes32 marketId) internal {
        deal(USDC, lp, LP_AMOUNT);
        vm.startPrank(lp);
        IERC20(USDC).approve(STORE, LP_AMOUNT);
        (bool ok,) = STORE.call(abi.encodeCall(SwapCore.supplyCollateral, (marketId, LP_AMOUNT, lp, 0)));
        vm.stopPrank();
        assertTrue(ok, "supplyCollateral reverted");
    }

    function _buy(bytes32 marketId) internal returns (bytes32 swapId) {
        (entryIndex,) = ICumulativeRateOracle(USDC_INDEX).getCumulativeIndex();
        deal(USDC, buyer, NOTIONAL);
        vm.startPrank(buyer);
        IERC20(USDC).approve(STORE, NOTIONAL);
        swapId = core.buySwap(marketId, NOTIONAL, buyer, type(int256).max, type(uint256).max, type(uint256).max);
        vm.stopPrank();
    }

    function _hold() internal {
        vm.warp(vm.getBlockTimestamp() + HOLD);
        vm.roll(vm.getBlockNumber() + HOLD / 12);
        try IPokeable(BASE_RING).poke() { } catch { }
    }

    /// @dev Pins the reference index to a spike over the hold and raises the fixed-side base quote.
    ///      Both are mocked at the oracle, so every implementation reads the same values.
    function _spike() internal {
        vm.mockCall(
            USDC_INDEX,
            abi.encodeWithSelector(ICumulativeRateOracle.getCumulativeIndex.selector),
            abi.encode((entryIndex * INDEX_BUMP_WAD) / 1e18, true)
        );
        (int256 base, bool ok) = ITenorRateOracle(BASE_FIXED).getRateByTenor(30 days);
        assertTrue(ok, "control: base quote valid");
        vm.mockCall(
            BASE_FIXED,
            abi.encodeWithSelector(ITenorRateOracle.getRateByTenor.selector),
            abi.encode(base * BASE_MULTIPLIER, true)
        );
    }

    function _loseThenWin(bytes32 loser, bytes32 winner)
        internal
        returns (Outcome memory lose, Outcome memory win)
    {
        lose = _exit(loser);
        _spike();
        (, uint8 recipient) = core.getSwapNetAmount(winner);
        assertEq(recipient, 1, "control: winner is owed on the accrued mark");
        win = _exit(winner);
        vm.clearMockedCalls();
    }

    function _exit(bytes32 swapId) internal returns (Outcome memory o) {
        o.value = core.getBuyerSettlementValue(swapId);
        uint256 balanceBefore = IERC20(USDC).balanceOf(buyer);
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });
        vm.prank(buyer);
        core.exitSwapEarly(reqs, buyer);
        o.payout = core.settlementPayouts(swapId);
        o.received = IERC20(USDC).balanceOf(buyer) - balanceBefore;
    }

    /// @dev The exit payout for a fee-free valuation: less the fee on its net (no collateral or
    ///      backing cap binds in these fixtures).
    function _lessFee(uint256 value, uint256 posted) internal pure returns (uint256) {
        uint256 net = value > posted ? value - posted : posted - value;
        return value - net * USDC_30D_EARLY_EXIT_FEE / 1e18;
    }

    function _posted(bytes32 swapId) internal view returns (uint256) {
        (,,,, uint256 collateral,,,,,,,,, uint256 bounty) = core.swapPositions(swapId);
        return collateral + bounty;
    }

    /// @dev USDC-AAVE-V3-30D's wiring and MAINNET_30D_PARAMS, with the cap on.
    function _createCapped30d() internal returns (bytes32 fixedId, bytes32 floatingId) {
        Admin admin = core.admin();
        address feeToken = admin.CREATE_MARKET_FEE_TOKEN();
        uint256 feeAmount = admin.CREATE_MARKET_FEE_AMOUNT();
        address creator = makeAddr("creator");
        uint256 ethFee;
        if (feeAmount > 0) {
            if (feeToken == address(0)) {
                ethFee = feeAmount;
                vm.deal(creator, feeAmount);
            } else {
                deal(feeToken, creator, feeAmount);
                vm.prank(creator);
                IERC20(feeToken).approve(STORE, feeAmount);
            }
        }
        vm.prank(creator);
        (fixedId, floatingId) = core.createMarket{ value: ethFee }(
            USDC_INDEX,
            BASE_FIXED,
            BASE_FLOATING,
            USDC,
            2e18, // leverageMultiplier
            30 days, // swapTerm
            0.01e18, // utilFeeSlopeWad
            0.85e18, // kinkUtilization
            0.2e18, // maxKinkFeeWad
            true, // earlyExitAllowed
            0.25e18, // earlyExitFee
            0.02e18, // liquidationIncentive
            8, // numBuckets
            5 days, // bucketInterval
            PREMIUM_30D_UP,
            PREMIUM_30D_LO,
            false, // lpWhitelistEnabled
            5e6, // minCollateral
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            true, // capEarlyExitGain
            feeToken,
            feeAmount,
            vm.getBlockTimestamp() + 1 hours
        );
    }
}
