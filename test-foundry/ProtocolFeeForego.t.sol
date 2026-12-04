// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { Errors } from "../contracts/lib/Errors.sol";

/// @notice Reverts ETH it receives — stand-in for a multisig that cannot accept native fees.
contract EthRejector {
    receive() external payable {
        revert("no eth");
    }
}

/// @notice Fee-on-transfer token (2% tax) — recipient receives less than the amount transferred.
contract FeeOnTransferToken is ERC20 {
    uint256 public constant FEE_BPS = 200; // 2%

    constructor() ERC20("FoT", "FoT") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from == address(0) || to == address(0)) {
            super._update(from, to, value); // mint/burn: no fee
        } else {
            uint256 fee = (value * FEE_BPS) / 10_000;
            super._update(from, to, value - fee); // recipient gets less
            super._update(from, address(0), fee); // burn the tax
        }
    }
}

/// @title ProtocolFeeForegoTest
/// @notice Covers the forego-on-failure protocol-fee delivery (I-05): protocol fees and
///         market-creation fees are delivered to the multisig on the happy path, but if the
///         multisig can't receive them (e.g. blacklist / ETH rejection) the fee is foregone —
///         refunded to the payer — rather than reverting the user's swap / market creation.
contract ProtocolFeeForegoTest is BaseTest {
    event ProtocolFeeForegone(bytes32 indexed marketId, address indexed payer, uint256 amount);
    event MarketCreationFeeForegone(
        bytes32 indexed fixedMarketId,
        bytes32 indexed floatingMarketId,
        address indexed creator,
        address feeToken,
        uint256 feeAmount
    );

    address public multisig;

    // Fee acceptance bounds passed to createMarket by the helpers below. Cached in storage
    // (set by _setMarketCreationFee) instead of read from Admin inside the helpers, so a
    // vm.expectRevert armed just before a helper call still targets createMarket itself.
    address internal acceptedFeeToken;
    uint256 internal acceptedFeeAmount;

    // Receive ETH refunds (createMarket native-fee forego refunds to the caller).
    receive() external payable {}

    function setUp() public override {
        super.setUp();
        multisig = makeAddr("multisig");
        vm.deal(address(this), 1 ether); // fund native-fee createMarket calls
    }

    // ── Helpers ─────────────────────────────────────────────────────────

    function _setProtocolFeeRate(uint256 rate) internal {
        admin.setProtocolMultisig(multisig);
        admin.queueProtocolFeeRate(rate);
        vm.warp(block.timestamp + 3 days);
        admin.activateProtocolFeeRate();
    }

    function _setMarketCreationFee(address feeToken, uint256 amount) internal {
        admin.queueMarketCreationFee(feeToken, amount);
        vm.warp(block.timestamp + 3 days);
        admin.activateMarketCreationFee();
        acceptedFeeToken = feeToken;
        acceptedFeeAmount = amount;
    }

    /// @notice Make every `token.transfer(to, *)` return false (simulates a blacklisted recipient).
    function _blockTransfersTo(address to) internal {
        vm.mockCall(address(token), abi.encodeWithSelector(IERC20.transfer.selector, to), abi.encode(false));
    }

    function _createDefaultMarket() internal returns (bytes32 fixedId, bytes32 floatingId) {
        (fixedId, floatingId) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(token),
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
            acceptedFeeToken, // expectedFeeToken (accept whatever the test configured)
            acceptedFeeAmount, // maxFeeAmount
            block.timestamp // deadline
        );
    }

    function _createDefaultMarketWithValue(uint256 value) internal returns (bytes32 fixedId, bytes32 floatingId) {
        (fixedId, floatingId) = swapCore.createMarket{ value: value }(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(token),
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
            acceptedFeeToken, // expectedFeeToken (accept whatever the test configured)
            acceptedFeeAmount, // maxFeeAmount
            block.timestamp // deadline
        );
    }

    /// @notice Asserts the recorded logs hold exactly one MarketCreationFeeForegone carrying the
    ///         full paired scope (both market ids + fee denomination), and that the generic
    ///         ProtocolFeeForegone was NOT reused for the creation fee.
    function _assertCreationFeeForegone(
        bytes32 fixedId,
        bytes32 floatingId,
        address creator,
        address feeToken,
        uint256 feeAmount
    ) internal view {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 foregoneSig = keccak256("MarketCreationFeeForegone(bytes32,bytes32,address,address,uint256)");
        bytes32 genericSig = keccak256("ProtocolFeeForegone(bytes32,address,uint256)");

        uint256 found;
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != genericSig, "generic ProtocolFeeForegone must not be reused");
            if (logs[i].topics[0] != foregoneSig) continue;
            found++;
            assertEq(logs[i].emitter, address(swapCore), "emitted by SwapCore");
            assertEq(logs[i].topics[1], fixedId, "fixedMarketId");
            assertEq(logs[i].topics[2], floatingId, "floatingMarketId");
            assertEq(address(uint160(uint256(logs[i].topics[3]))), creator, "creator");
            (address loggedToken, uint256 loggedAmount) = abi.decode(logs[i].data, (address, uint256));
            assertEq(loggedToken, feeToken, "feeToken");
            assertEq(loggedAmount, feeAmount, "feeAmount");
        }
        assertEq(found, 1, "exactly one MarketCreationFeeForegone");
    }

    function _expectedFee(uint256 notional, uint256 feeRate) internal pure returns (uint256) {
        return (notional * feeRate * DEFAULT_SWAP_TERM) / (SECONDS_IN_YEAR * WAD);
    }

    // ══════════════════════════════════════════════════════════════════════
    // buySwap — protocol fee
    // ══════════════════════════════════════════════════════════════════════

    function test_BuySwap_FeeDeliveredOnHappyPath() public {
        uint256 feeRate = 0.01e18;
        _setProtocolFeeRate(feeRate);
        uint256 notional = 1000e6;
        _supplyCollateral(lp1, fixedMarketId, 5000e6);

        uint256 multisigBefore = token.balanceOf(multisig);
        _buySwap(buyer1, fixedMarketId, notional);

        assertEq(token.balanceOf(multisig) - multisigBefore, _expectedFee(notional, feeRate), "multisig receives fee");
    }

    /// @notice The forego path refunds exactly the protocol fee to the payer (snapshot/revert
    ///         compares the same swap with and without a receivable multisig).
    function test_BuySwap_ForegoRefundsExactlyTheProtocolFeeToPayer() public {
        uint256 feeRate = 0.01e18;
        _setProtocolFeeRate(feeRate);
        uint256 notional = 1000e6;
        _supplyCollateral(lp1, fixedMarketId, 5000e6);
        uint256 expectedFee = _expectedFee(notional, feeRate);

        token.mint(buyer1, notional);
        vm.prank(buyer1);
        token.approve(address(swapCore), notional);

        uint256 snap = vm.snapshotState();

        // Happy path: multisig receives the fee.
        vm.prank(buyer1);
        swapCore.buySwap(fixedMarketId, notional, buyer1, type(int256).max, 0, type(uint256).max);
        uint256 spendHappy = notional - token.balanceOf(buyer1);
        uint256 multisigHappy = token.balanceOf(multisig);

        vm.revertToState(snap);

        // Forego path: multisig blocked → fee refunded to the buyer.
        _blockTransfersTo(multisig);
        vm.prank(buyer1);
        swapCore.buySwap(fixedMarketId, notional, buyer1, type(int256).max, 0, type(uint256).max);
        uint256 spendForego = notional - token.balanceOf(buyer1);

        assertEq(multisigHappy, expectedFee, "happy: multisig receives the fee");
        assertEq(token.balanceOf(multisig), 0, "forego: multisig receives nothing");
        assertEq(spendHappy - spendForego, expectedFee, "forego refunds exactly the protocol fee to the payer");
    }

    function test_BuySwap_ForegoEmitsEventAndDoesNotRevert() public {
        uint256 feeRate = 0.01e18;
        _setProtocolFeeRate(feeRate);
        uint256 notional = 1000e6;
        _supplyCollateral(lp1, fixedMarketId, 5000e6);
        uint256 expectedFee = _expectedFee(notional, feeRate);

        token.mint(buyer1, notional);
        vm.prank(buyer1);
        token.approve(address(swapCore), notional);

        _blockTransfersTo(multisig);

        // Forego event fires under SwapCore (payer = buyer1, amount = expectedFee); marketId not checked.
        vm.expectEmit(false, true, false, true, address(swapCore));
        emit ProtocolFeeForegone(bytes32(0), buyer1, expectedFee);
        vm.prank(buyer1);
        swapCore.buySwap(fixedMarketId, notional, buyer1, type(int256).max, 0, type(uint256).max);
    }

    function test_BuySwap_CreatorDeliveredWhileProtocolForegone() public {
        uint256 feeRate = 0.01e18;
        uint256 creatorShare = 0.10e18; // 10%
        _setProtocolFeeRate(feeRate);
        admin.queueCreatorFeeShare(creatorShare);
        vm.warp(block.timestamp + 3 days);
        admin.activateCreatorFeeShare();

        address marketCreator = address(this); // owns fixedMarketId from BaseTest setUp
        uint256 notional = 1000e6;
        _supplyCollateral(lp1, fixedMarketId, 5000e6);

        uint256 totalFee = _expectedFee(notional, feeRate);
        uint256 creatorAmount = (totalFee * creatorShare) / WAD;

        _blockTransfersTo(multisig); // only the protocol share (to multisig) is blocked

        uint256 creatorBefore = token.balanceOf(marketCreator);
        _buySwap(buyer1, fixedMarketId, notional);

        // Creator share delivered normally; protocol share foregone (multisig gets nothing).
        assertEq(token.balanceOf(marketCreator) - creatorBefore, creatorAmount, "creator share delivered");
        assertEq(token.balanceOf(multisig), 0, "protocol share not delivered to multisig");
    }

    // ══════════════════════════════════════════════════════════════════════
    // createMarket — ERC20 creation fee
    // ══════════════════════════════════════════════════════════════════════

    function test_CreateMarket_Erc20Fee_DeliveredOnHappyPath() public {
        uint256 feeAmount = 100e6;
        admin.setProtocolMultisig(multisig);
        _setMarketCreationFee(address(token), feeAmount);

        token.mint(address(this), feeAmount);
        token.approve(address(swapCore), feeAmount);

        uint256 multisigBefore = token.balanceOf(multisig);
        _createDefaultMarket();

        assertEq(token.balanceOf(multisig) - multisigBefore, feeAmount, "multisig receives creation fee");
    }

    function test_CreateMarket_Erc20Fee_ForegoneWhenMultisigBlocked() public {
        uint256 feeAmount = 100e6;
        admin.setProtocolMultisig(multisig);
        _setMarketCreationFee(address(token), feeAmount);

        token.mint(address(this), feeAmount);
        token.approve(address(swapCore), feeAmount);
        uint256 creatorBefore = token.balanceOf(address(this));

        _blockTransfersTo(multisig);

        vm.recordLogs();
        (bytes32 fixedId, bytes32 floatingId) = _createDefaultMarket(); // must not revert
        _assertCreationFeeForegone(fixedId, floatingId, address(this), address(token), feeAmount);

        // Creator was pulled then refunded (net zero); multisig got nothing.
        assertEq(token.balanceOf(address(this)), creatorBefore, "creator refunded the foregone fee");
        assertEq(token.balanceOf(multisig), 0, "multisig receives nothing");
    }

    /// @notice A non-standard (fee-on-transfer) fee token delivers less than feeAmount on the pull,
    ///         so createMarket fails closed with E152 rather than making up the difference from
    ///         SwapCore's other holdings of that token.
    function test_CreateMarket_Erc20Fee_RevertsForFeeOnTransferToken() public {
        FeeOnTransferToken fot = new FeeOnTransferToken();
        uint256 feeAmount = 100e6;
        admin.setProtocolMultisig(multisig);
        _setMarketCreationFee(address(fot), feeAmount);

        fot.mint(address(this), feeAmount);
        fot.approve(address(swapCore), feeAmount);

        vm.expectRevert(Errors.E152.selector);
        _createDefaultMarket();
    }

    // ══════════════════════════════════════════════════════════════════════
    // createMarket — native ETH creation fee
    // ══════════════════════════════════════════════════════════════════════

    function test_CreateMarket_NativeFee_DeliveredOnHappyPath() public {
        uint256 feeAmount = 0.01 ether;
        admin.setProtocolMultisig(multisig);
        _setMarketCreationFee(address(0), feeAmount);

        uint256 multisigBefore = multisig.balance;
        _createDefaultMarketWithValue(feeAmount);

        assertEq(multisig.balance - multisigBefore, feeAmount, "multisig receives ETH fee");
    }

    function test_CreateMarket_NativeFee_ForegoneWhenMultisigRejectsEth() public {
        uint256 feeAmount = 0.01 ether;
        address rejector = address(new EthRejector());
        admin.setProtocolMultisig(rejector);
        _setMarketCreationFee(address(0), feeAmount);

        uint256 selfBefore = address(this).balance;

        vm.recordLogs();
        (bytes32 fixedId, bytes32 floatingId) = _createDefaultMarketWithValue(feeAmount); // must not revert
        _assertCreationFeeForegone(fixedId, floatingId, address(this), address(0), feeAmount);

        // Native fee refunded to the creator; rejector got nothing.
        assertEq(address(this).balance, selfBefore, "creator refunded the foregone ETH fee");
        assertEq(rejector.balance, 0, "rejector receives nothing");
    }
}
