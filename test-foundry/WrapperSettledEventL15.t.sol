// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/SwapPositionWrapper.sol";
import "../contracts/interfaces/ISwapPositionWrapper.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Base for callback-capable settlement tokens that reenter a wrapper settlement path
///         mid-transfer. Only public transfer() is hooked by subclasses, so the transferFrom pulls
///         during buy/supply do not trigger the reentry. 6 decimals to match the USDC-like default.
abstract contract L15CallbackTokenBase is ERC20 {
    SwapPositionWrapper public wrapper;
    uint256 public tokenIdToReenter;
    bool public armed;

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    /// @notice Arm a one-shot reentrant settlement call on the next transfer to the wrapper.
    function arm(SwapPositionWrapper _wrapper, uint256 _tokenId) external {
        wrapper = _wrapper;
        tokenIdToReenter = _tokenId;
        armed = true;
    }
}

/// @notice Callback token that reenters wrapper.settle() during the buyer payout transfer of a
///         DIRECT SwapCore.makePayment() call (wrapper's own guard is not engaged).
contract L15SettleCallbackToken is L15CallbackTokenBase {
    constructor() ERC20("L15 Settle Callback", "rL15S") {}

    function transfer(address to, uint256 amount) public override returns (bool) {
        if (armed && to == address(wrapper)) {
            armed = false; // one-shot: avoid infinite recursion
            wrapper.settle(tokenIdToReenter);
        }
        return super.transfer(to, amount);
    }
}

/// @notice Same as above but reenters wrapper.settleBatch().
contract L15SettleBatchCallbackToken is L15CallbackTokenBase {
    constructor() ERC20("L15 Batch Callback", "rL15B") {}

    function transfer(address to, uint256 amount) public override returns (bool) {
        if (armed && to == address(wrapper)) {
            armed = false; // one-shot
            uint256[] memory ids = new uint256[](1);
            ids[0] = tokenIdToReenter;
            wrapper.settleBatch(ids);
        }
        return super.transfer(to, amount);
    }
}

/// @title WrapperSettledEventL15Test
/// @notice PositionSettled must fire exactly once per token, on the credit transition — no stale
///         event before the payout is final, no missing event when crediting lands on a path other
///         than settle()/settleBatch().
///
///         No stale event: during the buyer payout transfer of a direct makePayment, swap.settled is
///         already true but settlementPayouts is still 0, so a callback token reentering settle() or
///         settleBatch() pre-fix emitted PositionSettled with a stale/zero amount — followed later by
///         a second, correct event for the same settlement.
///
///         No missing event: crediting also happens inside redeem()'s auto-credit, which is the
///         ordinary path whenever settlement was driven through SwapCore directly (a keeper batch)
///         rather than through the wrapper. Emitting from _creditKnownSettled() covers every route
///         and makes repeats silent.
contract WrapperSettledEventL15Test is BaseTest {
    SwapPositionWrapper public wrapper;

    bytes32 internal constant SETTLED_TOPIC = keccak256("PositionSettled(uint256,bytes32,uint256)");

    event PositionSettled(uint256 indexed tokenId, bytes32 indexed swapId, uint256 amount);

    function setUp() public override {
        super.setUp();
        wrapper = new SwapPositionWrapper(address(swapCore));
    }

    /// @dev Creates a market denominated in `tok`, seeds LP liquidity, opens a buyer position and
    ///      wraps it. Returns the swapId and wrapped tokenId. Buyer1 keeps the NFT.
    function _wrapPositionInCallbackToken(
        L15CallbackTokenBase tok
    ) internal returns (bytes32 swapId, uint256 tokenId) {
        (bytes32 rMarketId, ) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(tok),
            DEFAULT_LIQ_THRESHOLD,
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        tok.mint(lp1, 1_000_000e6);
        vm.prank(lp1);
        tok.approve(address(swapCore), 1_000_000e6);
        vm.prank(lp1);
        swapCore.supplyCollateral(rMarketId, 1_000_000e6, lp1, 0);

        uint256 notional = 100_000e6;
        tok.mint(buyer1, notional);
        vm.prank(buyer1);
        tok.approve(address(swapCore), notional);
        vm.prank(buyer1);
        swapId = swapCore.buySwap(rMarketId, notional, buyer1, type(int256).max, 0, type(uint256).max);

        vm.prank(buyer1);
        swapCore.setAuthorization(address(wrapper), true);
        vm.prank(buyer1);
        tokenId = wrapper.wrap(swapId);
    }

    /// @dev Counts PositionSettled events emitted by the wrapper in `logs`; returns the last amount.
    function _countSettledEvents(Vm.Log[] memory logs) internal view returns (uint256 count, uint256 lastAmount) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(wrapper) && logs[i].topics[0] == SETTLED_TOPIC) {
                count++;
                lastAmount = abi.decode(logs[i].data, (uint256));
            }
        }
    }

    /// @notice L-15 (settle path): a reentrant settle() during a direct makePayment must emit
    ///         nothing — crediting was deferred, so any PositionSettled would carry a stale amount.
    function test_L15_settle_reentryEmitsNoStaleSettledEvent() public {
        L15SettleCallbackToken rtoken = new L15SettleCallbackToken();
        (bytes32 swapId, uint256 tokenId) = _wrapPositionInCallbackToken(rtoken);

        rtoken.arm(wrapper, tokenId);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Direct third-party makePayment; the buyer payout transfer reenters wrapper.settle().
        vm.recordLogs();
        _settleSwap(swapId);
        (uint256 count, uint256 lastAmount) = _countSettledEvents(vm.getRecordedLogs());

        assertFalse(rtoken.armed(), "reentry should have fired");
        assertEq(wrapper.redeemable(tokenId), 0, "credit deferred during settlement");
        assertEq(count, 0, string.concat("stale PositionSettled emitted, amount=", vm.toString(lastAmount)));

        // The next (unlocked) settle() credits and emits the real payout exactly once.
        uint256 expectedPayout = swapCore.settlementPayouts(swapId);
        assertGt(expectedPayout, 0, "payout should be positive");
        vm.expectEmit(true, true, false, true, address(wrapper));
        emit PositionSettled(tokenId, swapId, expectedPayout);
        wrapper.settle(tokenId);
        assertEq(wrapper.redeemable(tokenId), expectedPayout, "credited real payout after settlement");
    }

    /// @notice L-15 (settleBatch path): same reentry via settleBatch() must also emit nothing.
    function test_L15_settleBatch_reentryEmitsNoStaleSettledEvent() public {
        L15SettleBatchCallbackToken rtoken = new L15SettleBatchCallbackToken();
        (bytes32 swapId, uint256 tokenId) = _wrapPositionInCallbackToken(rtoken);

        rtoken.arm(wrapper, tokenId);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        vm.recordLogs();
        _settleSwap(swapId);
        (uint256 count, uint256 lastAmount) = _countSettledEvents(vm.getRecordedLogs());

        assertFalse(rtoken.armed(), "reentry should have fired");
        assertEq(wrapper.redeemable(tokenId), 0, "credit deferred during settlement");
        assertEq(count, 0, string.concat("stale PositionSettled emitted, amount=", vm.toString(lastAmount)));

        // The next (unlocked) settleBatch() credits and emits the real payout exactly once.
        uint256 expectedPayout = swapCore.settlementPayouts(swapId);
        assertGt(expectedPayout, 0, "payout should be positive");
        uint256[] memory ids = new uint256[](1);
        ids[0] = tokenId;
        vm.expectEmit(true, true, false, true, address(wrapper));
        emit PositionSettled(tokenId, swapId, expectedPayout);
        wrapper.settleBatch(ids);
        assertEq(wrapper.redeemable(tokenId), expectedPayout, "credited real payout after settlement");
    }

    /// @notice The wrapper is not the only settlement route. When a keeper settles through SwapCore
    ///         directly, the token stays uncredited until the wrapper is touched — and the holder's
    ///         next call is often redeem(), not settle(). That auto-credit must still announce the
    ///         settlement, or payout attribution keyed on PositionSettled silently misses it.
    function test_redeemAutoCredit_emitsSettledWhenSettlementBypassedTheWrapper() public {
        // Never armed, so this behaves as a plain 6-decimal settlement token.
        L15SettleCallbackToken tok = new L15SettleCallbackToken();
        (bytes32 swapId, uint256 tokenId) = _wrapPositionInCallbackToken(tok);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId); // third-party/keeper settlement; the wrapper is never called

        assertEq(wrapper.redeemable(tokenId), 0, "not credited until the wrapper is touched");
        uint256 expectedPayout = swapCore.settlementPayouts(swapId);
        assertGt(expectedPayout, 0, "payout should be positive");

        vm.recordLogs();
        vm.prank(buyer1);
        wrapper.redeem(tokenId);
        (uint256 count, uint256 lastAmount) = _countSettledEvents(vm.getRecordedLogs());

        assertEq(count, 1, "redeem()'s auto-credit must emit PositionSettled exactly once");
        assertEq(lastAmount, expectedPayout, "settled amount must be the real payout");
    }

    /// @notice A credit deferred by isLocked() can complete inside redeem() rather than a later
    ///         settle(). The event must follow the credit, not the function it was requested from.
    function test_deferredCredit_completingInRedeem_emitsSettled() public {
        L15SettleCallbackToken rtoken = new L15SettleCallbackToken();
        (bytes32 swapId, uint256 tokenId) = _wrapPositionInCallbackToken(rtoken);

        rtoken.arm(wrapper, tokenId);
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId); // reentrant settle() defers crediting

        assertFalse(rtoken.armed(), "reentry should have fired");
        assertEq(wrapper.redeemable(tokenId), 0, "credit deferred during settlement");

        uint256 expectedPayout = swapCore.settlementPayouts(swapId);
        assertGt(expectedPayout, 0, "payout should be positive");

        vm.recordLogs();
        vm.prank(buyer1);
        wrapper.redeem(tokenId);
        (uint256 count, uint256 lastAmount) = _countSettledEvents(vm.getRecordedLogs());

        assertEq(count, 1, "deferred credit completing in redeem() must emit exactly once");
        assertEq(lastAmount, expectedPayout, "settled amount must be the real payout");
    }

    /// @notice Exactly-once: an already-credited token re-settled must stay silent, so an indexer
    ///         summing PositionSettled cannot double-count a single settlement.
    function test_repeatSettle_doesNotReemitForAnAlreadyCreditedToken() public {
        L15SettleCallbackToken tok = new L15SettleCallbackToken();
        (bytes32 swapId, uint256 tokenId) = _wrapPositionInCallbackToken(tok);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        vm.recordLogs();
        wrapper.settle(tokenId); // settles + credits + emits
        (uint256 firstCount, ) = _countSettledEvents(vm.getRecordedLogs());
        assertEq(firstCount, 1, "first settle must emit once");
        assertEq(wrapper.redeemable(tokenId), swapCore.settlementPayouts(swapId), "credited");

        vm.recordLogs();
        wrapper.settle(tokenId); // repeat on a credited token
        (uint256 repeatCount, ) = _countSettledEvents(vm.getRecordedLogs());
        assertEq(repeatCount, 0, "already-credited token must not re-emit");
    }

    /// @notice The early-exit route credits through the same helper, so it keeps emitting once —
    ///         and only when the credit actually lands.
    function test_exitEarly_emitsSettledExactlyOnce() public {
        L15SettleCallbackToken tok = new L15SettleCallbackToken();
        (, uint256 tokenId) = _wrapPositionInCallbackToken(tok);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        vm.recordLogs();
        vm.prank(buyer1);
        wrapper.exitEarly(tokenId, 0);
        (uint256 count, ) = _countSettledEvents(vm.getRecordedLogs());

        assertEq(count, 1, "exitEarly must emit PositionSettled exactly once");
    }
}
