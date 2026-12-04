// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SwapCore } from "../contracts/SwapCore.sol";
import { Types } from "../contracts/interfaces/Types.sol";

interface ISwapStoreGovernorSepolia {
    function owner() external view returns (address);
    function IMPLEMENTATION_TIMELOCK() external view returns (uint256);
    function pendingImplementationActivation() external view returns (uint256);
    function implementationGeneration() external view returns (uint256);
    function queueImplementation(address newImplementation) external;
    function cancelPendingImplementation() external;
    function activateImplementation() external;
}

interface ISwapStoreSepolia {
    function kairosImplementation() external view returns (address);
}

/**
 * @notice Sepolia-fork rehearsal of upgrading the live Sepolia SwapStore to this branch's SwapCore and
 *         libraries, through the real SwapStoreGovernor queue → timelock → activate path (the step
 *         `npx hardhat swapstore-upgrade --network sepolia` runs for real). Checks:
 *           - every live market's stored config is byte-identical, and every pool still values
 *             (mint, burn and conservative virtual prices) on the new code;
 *           - a swap and an LP deposit opened on the deployed implementation settle and withdraw on
 *             the new one, across the upgrade;
 *           - a swap opened after the upgrade runs its full life (buy → expiry → makePayment).
 *
 *         Sepolia's markets run on mock oracles (deploy/dev/25_deploy_sepolia_mock_base_oracles.ts), so
 *         this proves the code and the stored state are compatible, not any pricing outcome.
 *
 *         Runs only on a Sepolia fork, via --fork-url so the linked libraries deploy into the fork;
 *         self-skips otherwise (CI sets none):
 *
 *           forge test --match-contract SepoliaUpgradeFork --fork-url <sepolia rpc> -vv
 */
contract SepoliaUpgradeForkTest is Test {
    address internal constant STORE = 0xa85A0ceba1332986B30d33EA1A90519Ce2c1c3D2;
    address internal constant GOVERNOR = 0x4fBBCEAAb33143fe8052eeFEECbfdCc48264074a;
    /// deployments/sepolia/MockERC20.json: kUSD, 6 decimals.
    address internal constant KUSD = 0x19724043E8EEE62cfb2E5e83E7aD55a6F7f49fcF;

    /// The kUSD 1d BUY_FIXED market (tasks/prodMarkets.config.ts, Sepolia test markets).
    bytes32 internal constant KUSD_1D_FIXED = 0x3600d16ee23d9a39e68762a0c57b6d4eacb4ddfcd00994d7f27c1389d030e624;

    uint256 internal constant LP_AMOUNT = 100_000e6;
    uint256 internal constant NOTIONAL = 5_000_000e6; // a 1d term posts little collateral; clear minCollateral

    SwapCore internal constant core = SwapCore(payable(STORE));

    bool internal forkReady;
    address internal buyer;
    address internal lp;

    function setUp() public {
        if (block.chainid != 11155111) return;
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

    function test_fork_upgradeKeepsMarketsAndValuations() public onFork {
        bytes32[] memory ids = core.getAllMarketIds();
        assertGt(ids.length, 0, "control: live markets exist");
        bytes32[] memory before = new bytes32[](ids.length);
        for (uint256 i; i < ids.length; i++) before[i] = _marketHash(ids[i]);
        uint256 generation = ISwapStoreGovernorSepolia(GOVERNOR).implementationGeneration();

        address impl = _upgrade();

        assertEq(ISwapStoreSepolia(STORE).kairosImplementation(), impl);
        assertEq(ISwapStoreGovernorSepolia(GOVERNOR).implementationGeneration(), generation + 1);
        for (uint256 i; i < ids.length; i++) {
            assertEq(_marketHash(ids[i]), before[i], "stored market config changed");
            assertFalse(core.earlyExitGainCapped(ids[i]), "live market reads capped");
            (uint256 mintPrice, uint256 burnPrice) = core.getPoolMintAndBurnPrice(ids[i]);
            assertGt(mintPrice, 0, "mint price");
            assertGt(burnPrice, 0, "burn price");
            assertGt(core.getVirtualSharePrice(ids[i], Types.PriceMode.Conservative), 0, "virtual price");
        }
    }

    function test_fork_positionsOpenedBeforeUpgradeSettleAfter() public onFork {
        _supply(KUSD_1D_FIXED);
        bytes32 swapId = _buy(KUSD_1D_FIXED);

        _upgrade();

        _settle(KUSD_1D_FIXED, swapId);
        _withdrawAll(KUSD_1D_FIXED);
    }

    function test_fork_newSwapLifecycleAfterUpgrade() public onFork {
        _upgrade();
        _supply(KUSD_1D_FIXED);
        bytes32 swapId = _buy(KUSD_1D_FIXED);
        _settle(KUSD_1D_FIXED, swapId);
        _withdrawAll(KUSD_1D_FIXED);
    }

    // ── Helpers ────────────────────────────────────────────────────────────

    /// @dev Real governor path. The governor's only probe of the candidate is admin().
    function _upgrade() internal returns (address impl) {
        impl = address(new SwapCore(address(core.admin())));
        ISwapStoreGovernorSepolia gov = ISwapStoreGovernorSepolia(GOVERNOR);
        vm.startPrank(gov.owner());
        if (gov.pendingImplementationActivation() != 0) gov.cancelPendingImplementation();
        gov.queueImplementation(impl);
        vm.warp(vm.getBlockTimestamp() + gov.IMPLEMENTATION_TIMELOCK());
        vm.roll(vm.getBlockNumber() + 1);
        gov.activateImplementation();
        vm.stopPrank();
    }

    function _marketHash(bytes32 id) internal view returns (bytes32) {
        (bool ok, bytes memory ret) = STORE.staticcall(abi.encodeWithSignature("markets(bytes32)", id));
        assertTrue(ok, "markets() read failed");
        return keccak256(ret);
    }

    /// @dev Low-level: the deployed implementation's updateMarketRateIndex returns nothing, this
    ///      branch's returns the index.
    function _poke(bytes32 marketId) internal {
        (bool ok,) = STORE.call(abi.encodeCall(SwapCore.updateMarketRateIndex, (marketId)));
        assertTrue(ok, "updateMarketRateIndex reverted");
    }

    /// @dev Flushes any matured swaps at the queue head first (LP ops are E415-gated on them). The
    ///      deployed implementation predates getExpiryQueueState; there the flush is skipped.
    function _flush(bytes32 marketId) internal {
        _poke(marketId);
        (bool ok, bytes memory ret) = STORE.staticcall(abi.encodeCall(SwapCore.getExpiryQueueState, (marketId)));
        if (!ok || ret.length < 64) return;
        (uint256 length, uint256 pointer) = abi.decode(ret, (uint256, uint256));
        bytes32[] memory due = new bytes32[](length - pointer);
        uint256 n;
        for (uint256 i = pointer; i < length; i++) {
            bytes32 id = core.getExpiryQueueEntry(marketId, i);
            if (id == bytes32(0)) continue;
            (,, bool settled,,,,,, uint256 entryTimestamp,,,,,) = core.swapPositions(id);
            if (settled) continue;
            (,,,, uint32 swapTerm,,,,,,,,,,,,,,,,,) = core.markets(marketId);
            if (entryTimestamp + swapTerm <= vm.getBlockTimestamp()) due[n++] = id;
        }
        assembly {
            mstore(due, n)
        }
        if (n > 0) core.makePayment(due);
    }

    /// @dev Low-level: the deployed implementation's supplyCollateral returns nothing, this branch's
    ///      returns (shares, positionValue), so a typed call would fail to decode pre-upgrade.
    function _supply(bytes32 marketId) internal {
        _flush(marketId);
        deal(KUSD, lp, LP_AMOUNT);
        vm.startPrank(lp);
        IERC20(KUSD).approve(STORE, LP_AMOUNT);
        (bool ok,) = STORE.call(abi.encodeCall(SwapCore.supplyCollateral, (marketId, LP_AMOUNT, lp, 0)));
        vm.stopPrank();
        assertTrue(ok, "supplyCollateral reverted");
        // The buy-rate limit budgets off seasoned collateral; let the deposit season.
        vm.warp(vm.getBlockTimestamp() + 2 hours);
        vm.roll(vm.getBlockNumber() + 600);
    }

    function _buy(bytes32 marketId) internal returns (bytes32 swapId) {
        deal(KUSD, buyer, NOTIONAL);
        vm.startPrank(buyer);
        IERC20(KUSD).approve(STORE, NOTIONAL);
        swapId = core.buySwap(marketId, NOTIONAL, buyer, type(int256).max, type(uint256).max, type(uint256).max);
        vm.stopPrank();
    }

    function _settle(bytes32 marketId, bytes32 swapId) internal {
        (,,,, uint32 swapTerm,,,,,,,,,,,,,,,,,) = core.markets(marketId);
        vm.warp(vm.getBlockTimestamp() + swapTerm + 1);
        vm.roll(vm.getBlockNumber() + swapTerm / 12);
        _poke(marketId);
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        uint256 before = IERC20(KUSD).balanceOf(buyer);
        core.makePayment(ids);
        (,, bool settled,,,,,,,,,,,) = core.swapPositions(swapId);
        assertTrue(settled, "swap settled");
        assertEq(IERC20(KUSD).balanceOf(buyer) - before, core.settlementPayouts(swapId), "buyer paid its payout");
    }

    function _withdrawAll(bytes32 marketId) internal {
        _flush(marketId);
        // Past the profit-vest window, so the burn is uncapped.
        vm.warp(vm.getBlockTimestamp() + 8 days);
        vm.roll(vm.getBlockNumber() + 1);
        _poke(marketId);
        uint256 value = core.getLpValue(marketId, lp);
        assertGt(value, 0, "LP holds value");
        uint256 before = IERC20(KUSD).balanceOf(lp);
        vm.prank(lp);
        core.withdrawCollateral(marketId, value / 2, lp, lp, 0, type(uint256).max);
        assertGt(IERC20(KUSD).balanceOf(lp) - before, 0, "LP withdrew");
    }
}
