// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./BaseTest.sol";
import "../../contracts/lib/Errors.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
// Named import: pull in only `Views`, not the inline `ISwapCore` it declares.
import { Views } from "../../contracts/lib/Views.sol";

/// @title ViewsParityBase
/// @notice Shared harness for the Views preview / vesting read-surface suites. Deploys a Views
///         lens over the BaseTest stack plus a long-term, oracle-controllable market pair
///         (EarlyExitVesting's geometry) for vesting-reserve scenarios, and provides
///         preview→snapshot→execute→revert parity helpers against the live LP mutation paths.
///
///         Parity contract encoded in every helper: preview and mutation execute at the same
///         block.timestamp against the same oracle readings and pre-mutation storage, so equality
///         is EXACT — the live paths refresh the oracle index via rateIndex.update() before
///         pricing, the previews price off Utils.getFreshIndex's bit-equivalent read-only
///         simulation. All comparisons are assertEq; a tolerance would mask rounding drift.
abstract contract ViewsParityBase is BaseTest {
    // Hardcoded anchor time so multi-warp tests reason from a stable origin (project convention).
    uint256 internal constant SETUP_TIME = 1_900_000_000;

    Views internal views;

    // Long-term market (early exits book a vesting reserve here).
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;
    bytes32 internal mkt; // BUY_FIXED side
    bytes32 internal fmkt; // paired BUY_FLOATING side

    uint64 internal constant LEV = 1e18;
    uint32 internal constant TERM = 90 days;
    uint256 internal constant LP_AMT = 1_000_000e6;
    uint256 internal constant NOTIONAL = 2_000_000e6;
    int256 internal constant START_RATE = 0.05e18; // 5%
    int256 internal constant SPIKE_RATE = 0.30e18; // 30% — makes the remaining leg buyer-favorable

    bytes32 internal constant SUPPLIED_TOPIC =
        keccak256("CollateralSupplied(bytes32,address,address,uint256,uint256,uint256,uint256,uint256,uint64)");
    bytes32 internal constant WITHDRAWN_TOPIC =
        keccak256("CollateralTokenWithdrawn(bytes32,address,address,address,uint256,uint256,uint256,bool)");
    bytes32 internal constant EXIT_VESTED_TOPIC =
        keccak256("EarlyExitValueVested(bytes32,bytes32,uint256,uint64)");

    function setUp() public virtual override {
        vm.warp(SETUP_TIME);
        super.setUp();
        views = new Views(address(swapCore));

        refO = new MockOracle();
        baseO = new MockOracle();
        floatBaseO = new MockOracle();
        rpO = new MockOracle();

        refO.setValue(START_RATE);
        baseO.setValue(START_RATE);
        baseO.setCompoundedQuote(true); // BUY_FIXED slot attests compounded (E613)
        floatBaseO.setValue(START_RATE);
        rpO.setValue(0); // isolate the vest mechanism: no risk premium

        (mkt, fmkt) = swapCore.createMarket(
            address(refO),
            address(baseO),
            address(floatBaseO),
            address(token),
            LEV,
            TERM,
            0.01e18, // utilFeeSlope
            0.7e18, // kink
            0.05e18, // maxKinkFee
            true, // earlyExitAllowed
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            11, // numBuckets
            15 days, // bucketInterval: 15*6=90d >= 90d (E729); 11*15=165d >= 90d+15d (E705)
            address(rpO),
            address(rpO),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    // ── State-arming helpers ────────────────────────────────────────────

    /// @dev Ages seed liquidity a full util-fee EMA window so subsequent buys price as seasoned.
    function _seasonSeed() internal {
        _advanceTime(1 hours + 1);
        vm.roll(block.number + 1);
    }

    /// @dev Incumbent LP + one BUY_FIXED swap on the long market, advanced to mid-life with the
    ///      base rate spiked so the projected remaining leg favors the buyer — the forfeit branch
    ///      on early exit, which books a vesting reserve.
    function _armForfeit() internal returns (bytes32 swapId) {
        _supplyCollateral(lp1, mkt, LP_AMT);
        _seasonSeed();
        swapId = _buySwap(buyer1, mkt, NOTIONAL);
        _advanceTime(30 days);
        baseO.setValue(SPIKE_RATE);
    }

    function _exitEarly(bytes32 swapId, address buyer) internal {
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });
        vm.prank(buyer);
        swapCore.exitSwapEarly(reqs, buyer);
    }

    /// @dev Early exit under vm.recordLogs, returning the EarlyExitValueVested payload. Reading
    ///      the drip horizon off this event is also the documented frontend route — the
    ///      VestingReserve struct deliberately has no on-chain getter.
    function _exitEarlyCapturingVest(bytes32 swapId, address buyer) internal returns (uint256 booked, uint64 dripEnd) {
        vm.recordLogs();
        _exitEarly(swapId, buyer);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == EXIT_VESTED_TOPIC) {
                (booked, dripEnd) = abi.decode(logs[i].data, (uint256, uint64));
            }
        }
    }

    // ── Parity helpers ──────────────────────────────────────────────────

    /// @dev previewSupply, then execute the live supply under a state snapshot, compare minted
    ///      shares and the emitted mintPrice bit-for-bit, and roll the state back.
    function _assertSupplyParity(bytes32 marketId, address lp, uint256 amount, string memory label) internal {
        (uint256 pShares, uint256 pPrice) = views.previewSupply(marketId, amount);

        uint256 snap = vm.snapshotState();
        _mintAndApprove(lp, amount);
        vm.recordLogs();
        vm.prank(lp);
        swapCore.supplyCollateral(marketId, amount, lp, 0);
        (uint256 minted, uint256 mintPrice) = _lastSupplied();
        vm.revertToState(snap);

        assertEq(pShares, minted, string.concat(label, ": sharesOut"));
        assertEq(pPrice, mintPrice, string.concat(label, ": mintPrice"));
    }

    function _lastSupplied() internal returns (uint256 sharesMinted, uint256 mintPrice) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == SUPPLIED_TOPIC) {
                (, , sharesMinted, , mintPrice, , ) = abi.decode(
                    logs[i].data,
                    (address, uint256, uint256, uint256, uint256, uint256, uint64)
                );
            }
        }
    }

    struct WithdrawObs {
        uint256 returned;
        uint256 received;
        uint256 burned;
        uint256 evtShares;
        uint256 evtPrice;
        bool evtCap;
    }

    /// @dev previewWithdraw, then execute the live withdrawal under a snapshot, compare all four
    ///      preview outputs against the call's return value, the share/balance deltas, and the
    ///      CollateralTokenWithdrawn payload (whose sharePrice is the post-cap effective price).
    function _assertWithdrawParity(bytes32 marketId, address lp, uint256 amount, string memory label) internal {
        (uint256 pShares, uint256 pOut, bool pCap, uint256 pPrice) = views.previewWithdraw(marketId, lp, amount);

        uint256 snap = vm.snapshotState();
        WithdrawObs memory o;
        uint256 sharesBefore = swapCore.getLpShares(marketId, lp);
        uint256 balBefore = token.balanceOf(lp);
        vm.recordLogs();
        vm.prank(lp);
        o.returned = swapCore.withdrawCollateral(marketId, amount, lp, lp, 0, 0);
        o.burned = sharesBefore - swapCore.getLpShares(marketId, lp);
        o.received = token.balanceOf(lp) - balBefore;
        (o.evtShares, o.evtPrice, o.evtCap) = _lastWithdrawn();
        vm.revertToState(snap);

        assertEq(pOut, o.returned, string.concat(label, ": amountOut vs return value"));
        assertEq(pOut, o.received, string.concat(label, ": amountOut vs balance delta"));
        assertEq(pShares, o.burned, string.concat(label, ": sharesBurned vs share delta"));
        assertEq(pShares, o.evtShares, string.concat(label, ": sharesBurned vs event"));
        assertEq(pPrice, o.evtPrice, string.concat(label, ": effectivePrice vs event"));
        assertEq(pCap, o.evtCap, string.concat(label, ": capApplied vs event"));
    }

    function _lastWithdrawn() internal returns (uint256 sharesRedeemed, uint256 sharePrice, bool capApplied) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == WITHDRAWN_TOPIC) {
                (, , , sharesRedeemed, sharePrice, capApplied) = abi.decode(
                    logs[i].data,
                    (address, address, uint256, uint256, uint256, bool)
                );
            }
        }
    }

    /// @dev Both the preview and the live supply must revert with the same error selector.
    function _assertSupplyRevertParity(bytes32 marketId, address lp, uint256 amount, bytes4 sel) internal {
        vm.expectRevert(sel);
        views.previewSupply(marketId, amount);

        _mintAndApprove(lp, amount);
        vm.prank(lp);
        vm.expectRevert(sel);
        swapCore.supplyCollateral(marketId, amount, lp, 0);
    }

    /// @dev Both the preview and the live withdrawal must revert with the same error selector.
    function _assertWithdrawRevertParity(bytes32 marketId, address lp, uint256 amount, bytes4 sel) internal {
        vm.expectRevert(sel);
        views.previewWithdraw(marketId, lp, amount);

        vm.prank(lp);
        vm.expectRevert(sel);
        swapCore.withdrawCollateral(marketId, amount, lp, lp, 0, 0);
    }
}
