// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SwapCore } from "../contracts/SwapCore.sol";

interface ISwapStoreGovernorMainnet {
    function owner() external view returns (address);
    function IMPLEMENTATION_TIMELOCK() external view returns (uint256);
    function pendingImplementationActivation() external view returns (uint256);
    function queueImplementation(address newImplementation) external;
    function cancelPendingImplementation() external;
    function activateImplementation() external;
}

interface ISwapStoreMainnet {
    function kairosImplementation() external view returns (address);
}

interface ISwapPositionWrapperMainnet {
    function wrap(bytes32 swapId) external returns (uint256 tokenId);
    function settle(uint256 tokenId) external;
    function redeem(uint256 tokenId) external;
}

/**
 * @notice Mainnet-fork rehearsal of upgrading the live SwapStore to this branch's SwapCore and libraries,
 *         across EVERY live market rather than one. EarlyExitCapUpgradeFork.t.sol pins exit payouts on the
 *         USDC 30d market; this suite walks all markets so each oracle stack (Aave USDC and USDT, Morpho,
 *         every tenor) meets the new code, which pokes market oracles on entry paths the deployed
 *         implementation did not. Through the real SwapStoreGovernor queue → timelock → activate path:
 *           - every market that prices on the deployed implementation prices on the new one, no burn price
 *             falls and no mint price rises at activation, and the deployed Views (linked to the old
 *             libraries) still answers for it;
 *           - on every market that is not terminated, a position opened before the upgrade settles after it
 *             for exactly what the deployed implementation would have paid, and the LP withdraws;
 *           - every such market still accepts a deposit and a buy after the upgrade, and runs a full life;
 *           - a position wrapped in the deployed SwapPositionWrapper before the upgrade settles and redeems
 *             through the wrapper after it.
 *
 *         Terminated markets take no deposit or buy and are skipped. Any other market that refuses one on
 *         the deployed implementation fails the suite: look at why before trusting the rehearsal.
 *
 *         Runs only on a mainnet fork, via --fork-url so the linked libraries deploy into the fork;
 *         self-skips otherwise (CI sets none):
 *
 *           forge test --match-contract MainnetUpgradeFork --fork-url <mainnet rpc> -vv
 */
contract MainnetUpgradeForkTest is Test {
    address internal constant STORE = 0x8d271F5196Dd19E9C4A117ff8053285134582895;
    address internal constant GOVERNOR = 0x5eE50B1269158AdE85d3713B2fE9856c9C31Af1E;
    // deployments/mainnet: satellites built against the deployed implementation's interface.
    address internal constant WRAPPER = 0xF2FB84cC6cfB178EF4c9F559A1beaaD2A698457E;
    address internal constant VIEWS = 0x91a42cAEB51C016465A99396aF63cAe2D5Ac8bC0;

    /// deployments/mainnet/SwapCoreImpl.json at source commit 9ad9000b: the launch implementation this
    /// rehearsal upgrades FROM. Once mainnet runs a later one the suite fails here, not vacuously.
    address internal constant LAUNCH_IMPL = 0xdC583a3834347ff61A0B347d7Af8D6542e01F03C;

    uint256 internal constant LP_UNITS = 1_000_000;
    uint256 internal constant NOTIONAL_UNITS = 5_000_000; // a 1d term posts little collateral; clear minCollateral

    SwapCore internal constant core = SwapCore(payable(STORE));

    bool internal forkReady;
    address internal buyer;
    address internal lp;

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

    // ── Every market still prices, on the core and on the deployed Views ──

    function test_fork_everyMarketPricesAfterUpgrade() public onFork {
        bytes32[] memory ids = core.getAllMarketIds();
        bytes4[3] memory viewSelectors = [
            bytes4(keccak256("getPoolSharePriceVirtual(bytes32)")),
            bytes4(keccak256("getBaseRate(bytes32)")),
            bytes4(keccak256("getCalculatedAvailableLiquidity(bytes32)"))
        ];
        bool[] memory priced = new bool[](ids.length);
        uint256[] memory mintBefore = new uint256[](ids.length);
        uint256[] memory burnBefore = new uint256[](ids.length);
        bool[3][] memory viewed = new bool[3][](ids.length);
        assertGt(VIEWS.code.length, 0, "control: Views is deployed");
        for (uint256 i; i < ids.length; i++) {
            (priced[i], mintBefore[i], burnBefore[i]) = _prices(ids[i]);
            for (uint256 v; v < 3; v++) {
                (viewed[i][v],) = VIEWS.staticcall(abi.encodeWithSelector(viewSelectors[v], ids[i]));
            }
        }

        _upgrade();

        uint256 pricedCount;
        uint256 viewedCount;
        uint256 maxStepBps;
        for (uint256 i; i < ids.length; i++) {
            (bool ok, uint256 mintAfter, uint256 burnAfter) = _prices(ids[i]);
            if (priced[i]) {
                pricedCount++;
                assertTrue(ok, "a market that priced before the upgrade no longer prices");
                assertGe(mintAfter, burnAfter, "mint below burn");
                assertGe(burnAfter, burnBefore[i], "burn price fell at activation");
                assertLe(mintAfter, mintBefore[i], "mint price rose at activation");
                maxStepBps = _max(maxStepBps, _stepBps(mintBefore[i], mintAfter));
                maxStepBps = _max(maxStepBps, _stepBps(burnBefore[i], burnAfter));
            }
            for (uint256 v; v < 3; v++) {
                if (!viewed[i][v]) continue;
                (bool stillOk,) = VIEWS.staticcall(abi.encodeWithSelector(viewSelectors[v], ids[i]));
                assertTrue(stillOk, "a deployed Views read stopped answering");
                viewedCount++;
            }
        }
        assertEq(pricedCount, ids.length, "control: every live market prices");
        assertGt(viewedCount, 0, "control: the deployed Views answers");
        emit log_named_uint("markets", ids.length);
        emit log_named_uint("markets priced before and after", pricedCount);
        emit log_named_uint("largest mint/burn price step at activation (bps)", maxStepBps);
    }

    // ── Positions straddling the upgrade ───────────────────────────────────

    function test_fork_positionsOpenedBeforeUpgradeSettleAfter() public onFork {
        bytes32[] memory ids = core.getAllMarketIds();
        uint256 covered;
        for (uint256 i; i < ids.length; i++) {
            uint256 snap = vm.snapshotState();
            (bool opened, bytes32 swapId) = _tryOpen(ids[i]);
            assertTrue(opened || _terminated(ids[i]), "a live market refuses a deposit or a buy today");
            if (opened) {
                // What the deployed implementation pays at expiry, from the same state.
                uint256 opening = vm.snapshotState();
                uint256 payoutOnDeployed = _settle(ids[i], swapId);
                vm.revertToState(opening);

                _upgrade();
                assertEq(_settle(ids[i], swapId), payoutOnDeployed, "the upgrade changed an open swap's payout");
                _withdrawHalf(ids[i]);
                covered++;
            }
            _logMarket(ids[i], opened);
            vm.revertToState(snap);
        }
        assertGt(covered, 0, "control: live markets exist");
        emit log_named_uint("markets straddled", covered);
    }

    // ── Whatever opens today opens, and lives a full life, after ───────────

    function test_fork_marketsOpenBeforeStillOpenAfter() public onFork {
        bytes32[] memory ids = core.getAllMarketIds();
        uint256 covered;
        for (uint256 i; i < ids.length; i++) {
            uint256 snap = vm.snapshotState();
            (bool opened,) = _tryOpen(ids[i]);
            vm.revertToState(snap);
            assertTrue(opened || _terminated(ids[i]), "a live market refuses a deposit or a buy today");
            if (!opened) continue;

            snap = vm.snapshotState();
            _upgrade();
            bytes32 swapId = this.openExternal(ids[i]);
            _settle(ids[i], swapId);
            _withdrawHalf(ids[i]);
            covered++;
            vm.revertToState(snap);
        }
        assertGt(covered, 0, "control: live markets exist");
        emit log_named_uint("markets run after the upgrade", covered);
    }

    // ── Deployed SwapPositionWrapper ───────────────────────────────────────

    function test_fork_wrappedPositionSettlesThroughWrapperAfterUpgrade() public onFork {
        bytes32[] memory ids = core.getAllMarketIds();
        for (uint256 i; i < ids.length; i++) {
            uint256 snap = vm.snapshotState();
            (bool opened, bytes32 swapId) = _tryOpen(ids[i]);
            if (!opened) {
                vm.revertToState(snap);
                continue;
            }
            vm.startPrank(buyer);
            core.setAuthorization(WRAPPER, true);
            uint256 tokenId = ISwapPositionWrapperMainnet(WRAPPER).wrap(swapId);
            vm.stopPrank();

            _upgrade();

            (address token, uint32 swapTerm) = _tokenAndTerm(ids[i]);
            _warp(swapTerm + 1);
            _poke(ids[i]);
            uint256 before = IERC20(token).balanceOf(buyer);
            vm.startPrank(buyer);
            ISwapPositionWrapperMainnet(WRAPPER).settle(tokenId);
            ISwapPositionWrapperMainnet(WRAPPER).redeem(tokenId);
            vm.stopPrank();
            (,, bool settled,,,,,,,,,,,) = core.swapPositions(swapId);
            assertTrue(settled, "wrapped swap settled");
            uint256 payout = core.settlementPayouts(swapId);
            assertGt(payout, 0, "control: the position pays out");
            assertEq(core.escrowedCollateral(swapId), 0, "payout escrowed");
            assertEq(IERC20(token).balanceOf(buyer) - before, payout, "holder paid the payout");
            return;
        }
        fail("control: no market opens on the deployed implementation");
    }

    // ── Helpers ────────────────────────────────────────────────────────────

    /// @dev Real governor path; the clock is put back afterwards so reads before and after see the same
    ///      oracle state. Timestamps come from vm.getBlockTimestamp(): under via-IR a cached
    ///      block.timestamp can re-read the warped value.
    function _upgrade() internal returns (address impl) {
        uint256 t0 = vm.getBlockTimestamp();
        assertEq(ISwapStoreMainnet(STORE).kairosImplementation(), LAUNCH_IMPL, "not upgrading from the launch impl");
        impl = address(new SwapCore(address(core.admin())));
        ISwapStoreGovernorMainnet gov = ISwapStoreGovernorMainnet(GOVERNOR);
        vm.startPrank(gov.owner());
        if (gov.pendingImplementationActivation() != 0) gov.cancelPendingImplementation();
        gov.queueImplementation(impl);
        vm.warp(t0 + gov.IMPLEMENTATION_TIMELOCK());
        gov.activateImplementation();
        vm.stopPrank();
        vm.warp(t0);
        assertEq(ISwapStoreMainnet(STORE).kairosImplementation(), impl, "upgrade did not land");
    }

    function _prices(bytes32 id) internal view returns (bool ok, uint256 mintPrice, uint256 burnPrice) {
        bytes memory ret;
        (ok, ret) = STORE.staticcall(abi.encodeCall(SwapCore.getPoolMintAndBurnPrice, (id)));
        if (ok) (mintPrice, burnPrice) = abi.decode(ret, (uint256, uint256));
    }

    function _stepBps(uint256 a, uint256 b) internal pure returns (uint256) {
        if (a == 0) return 0;
        return ((a > b ? a - b : b - a) * 10_000) / a;
    }

    function _max(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a : b;
    }

    function _tokenAndTerm(bytes32 id) internal view returns (address token, uint32 swapTerm) {
        (,, token,, swapTerm,,,,,,,,,,,,,,,,,) = core.markets(id);
    }

    function _terminated(bytes32 id) internal view returns (bool terminated) {
        (,,,,,,,,,,,,,,,, terminated,,,,,) = core.markets(id);
    }

    function _logMarket(bytes32 id, bool opened) internal {
        (, address referenceOracle, address token,, uint32 swapTerm,,,,,,,,,,,,,,,,,) = core.markets(id);
        emit log_named_bytes32(opened ? "covered" : "skipped (terminated)", id);
        emit log_named_address("  reference oracle", referenceOracle);
        emit log_named_address("  token", token);
        emit log_named_uint("  term (days)", swapTerm / 1 days);
    }

    function _warp(uint256 secs) internal {
        vm.warp(vm.getBlockTimestamp() + secs);
        vm.roll(vm.getBlockNumber() + secs / 12 + 1);
    }

    /// @dev A deposit then a buy; false when the market refuses either. The EVM revert does not undo the
    ///      warp or a prank left open, so callers restore a snapshot after a refusal.
    function _tryOpen(bytes32 id) internal returns (bool opened, bytes32 swapId) {
        try this.openExternal(id) returns (bytes32 opened_) {
            return (true, opened_);
        } catch {
            return (false, bytes32(0));
        }
    }

    /// @dev External so a refusal rolls back as one call. Low-level where the deployed implementation's
    ///      return shape differs from this branch's (supplyCollateral, updateMarketRateIndex).
    function openExternal(bytes32 id) external returns (bytes32 swapId) {
        require(msg.sender == address(this), "test only");
        (address token,) = _tokenAndTerm(id);
        uint256 unit = 10 ** IERC20Metadata(token).decimals();
        _flush(id);

        deal(token, lp, LP_UNITS * unit);
        vm.startPrank(lp);
        _approve(token, LP_UNITS * unit);
        (bool ok,) = STORE.call(abi.encodeCall(SwapCore.supplyCollateral, (id, LP_UNITS * unit, lp, 0)));
        vm.stopPrank();
        require(ok, "supplyCollateral reverted");
        // Let the deposit season: the utilization fee and the buy-rate budget price off seasoned collateral.
        _warp(2 hours);

        deal(token, buyer, NOTIONAL_UNITS * unit);
        vm.startPrank(buyer);
        _approve(token, NOTIONAL_UNITS * unit);
        swapId =
            core.buySwap(id, NOTIONAL_UNITS * unit, buyer, type(int256).max, type(uint256).max, type(uint256).max);
        vm.stopPrank();
    }

    /// @dev USDT's approve returns nothing, so no typed IERC20 call.
    function _approve(address token, uint256 amount) internal {
        (bool ok,) = token.call(abi.encodeCall(IERC20.approve, (STORE, amount)));
        require(ok, "approve reverted");
    }

    function _poke(bytes32 id) internal {
        (bool ok,) = STORE.call(abi.encodeCall(SwapCore.updateMarketRateIndex, (id)));
        require(ok, "updateMarketRateIndex reverted");
    }

    /// @dev Settles matured swaps at the queue head first: LP operations are E415-gated on them.
    function _flush(bytes32 id) internal {
        _poke(id);
        (uint256 length, uint256 pointer) = core.getExpiryQueueState(id);
        (, uint32 swapTerm) = _tokenAndTerm(id);
        bytes32[] memory due = new bytes32[](length - pointer);
        uint256 n;
        for (uint256 i = pointer; i < length; i++) {
            bytes32 swapId = core.getExpiryQueueEntry(id, i);
            if (swapId == bytes32(0)) continue;
            (,, bool settled,,,,,, uint256 entryTimestamp,,,,,) = core.swapPositions(swapId);
            if (settled) continue;
            if (entryTimestamp + swapTerm <= vm.getBlockTimestamp()) due[n++] = swapId;
        }
        assembly {
            mstore(due, n)
        }
        if (n > 0) core.makePayment(due);
    }

    function _settle(bytes32 id, bytes32 swapId) internal returns (uint256 payout) {
        (address token, uint32 swapTerm) = _tokenAndTerm(id);
        _warp(swapTerm + 1);
        _poke(id);
        bytes32[] memory swapIds = new bytes32[](1);
        swapIds[0] = swapId;
        uint256 before = IERC20(token).balanceOf(buyer);
        core.makePayment(swapIds);
        (,, bool settled,,,,,,,,,,,) = core.swapPositions(swapId);
        assertTrue(settled, "swap settled");
        payout = core.settlementPayouts(swapId);
        assertGt(payout, 0, "control: the position pays out");
        assertEq(core.escrowedCollateral(swapId), 0, "payout escrowed");
        assertEq(IERC20(token).balanceOf(buyer) - before, payout, "buyer paid its payout");
    }

    function _withdrawHalf(bytes32 id) internal {
        (address token,) = _tokenAndTerm(id);
        // Past the profit-vest window, so the burn is uncapped; then clear whatever matured meanwhile.
        _warp(8 days);
        _flush(id);
        uint256 value = core.getLpValue(id, lp);
        assertGt(value, 0, "LP holds value");
        uint256 before = IERC20(token).balanceOf(lp);
        vm.prank(lp);
        core.withdrawCollateral(id, value / 2, lp, lp, 0, type(uint256).max);
        assertEq(IERC20(token).balanceOf(lp) - before, value / 2, "LP withdrew what it asked for");
    }
}

interface IERC20Metadata {
    function decimals() external view returns (uint8);
}
