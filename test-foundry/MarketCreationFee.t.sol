// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../contracts/SwapCore.sol";
import "../contracts/Admin.sol";
import "../contracts/lib/Errors.sol";
import "./base/CoreDeployer.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

// Mock ERC20 token with 6 decimals (like USDC)
contract MockUSDC is ERC20 {
    constructor() ERC20("Mock USDC", "mUSDC") {
        _mint(msg.sender, 1000000 * 10 ** 6); // 1M USDC
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

// Mock Oracle for testing — satisfies IRateOracle, IBaseRateOracle, and ICumulativeRateOracle
contract MockOracle {
    int256 private value;
    bool private compoundedQuote;

    function setCompoundedQuote(bool b) external {
        compoundedQuote = b;
    }

    function isCompoundedTenorQuote() external view returns (bool) {
        return compoundedQuote;
    }

    function setValue(uint256 _value) external {
        value = int256(_value);
    }

    function getValue() external view returns (int256) {
        return value;
    }

    function getRate() external view returns (int256, bool) {
        return (value, true);
    }

    function getRateByTenor(uint256) external view returns (int256, bool) {
        return (value, true);
    }

    function getRates(uint256[] calldata tenorSeconds)
        external view returns (int256[] memory rates, bool)
    {
        rates = new int256[](tenorSeconds.length);
        for (uint256 i = 0; i < tenorSeconds.length; i++) {
            rates[i] = value;
        }
        return (rates, true);
    }

    function getCumulativeIndex() external pure returns (uint256, bool) {
        return (1e27, true); // INITIAL_INDEX
    }

    function decimals() external pure returns (uint8) {
        return 18;
    }

    function description() external pure returns (string memory) {
        return "MockOracle";
    }

    function setReferenceRate(int256) external {}
}

contract MarketCreationFeeTest is Test, CoreDeployer {
    SwapCore public swapCore;
    Admin public admin;
    MockUSDC public usdc;
    MockOracle public referenceRateOracle;
    MockOracle public baseSwapRateOracle;
    MockOracle public floatingBaseSwapRateOracle;
    MockOracle public riskPremiumOracle;

    address public owner;
    address public multisig = address(0x999);
    address public marketCreator = address(0x1);
    address public user2 = address(0x2);

    // Market creation parameters
    uint64 constant LIQUIDATION_THRESHOLD = 0.95e18;
    uint32 constant SWAP_TERM = 86400; // 1 day
    uint256 constant UTIL_FEE_SLOPE = 0.01e18;
    uint256 constant KINK_UTILIZATION = 0.9e18;
    uint256 constant MAX_KINK_FEE = 0.05e18;
    uint256 constant EARLY_EXIT_FEE = 0;
    uint256 constant LIQUIDATION_INCENTIVE = 0.01e18;
    uint32 constant NUM_BUCKETS = 25;
    // E729: bucketInterval * MAX_ACTIVE_WINDOWS(6) >= swapTerm, i.e. interval >= 86400/6 = 14400.
    // 4h (14400) satisfies it; NUM_BUCKETS=25 >= 86400/14400 + 1 = 7 (E705) and interval <= term (E704).
    uint32 constant BUCKET_INTERVAL = 14400;

    // Fee constants
    uint256 constant FEE_AMOUNT = 50 * 10 ** 6; // 50 USDC

    event MarketCreationFeeTokenChanged(address oldToken, address newToken);
    event MarketCreationFeeAmountChanged(uint256 oldAmount, uint256 newAmount);
    event MarketCreationFeeQueued(address newToken, uint256 newAmount, uint256 activationTime);
    event MarketCreationFeeCollected(
        bytes32 indexed fixedMarketId,
        bytes32 indexed floatingMarketId,
        address indexed creator,
        address feeToken,
        uint256 feeAmount
    );

    // Allow test contract to receive ETH refunds
    receive() external payable {}

    function setUp() public {
        owner = address(this);

        // Deploy Admin contract
        admin = new Admin(address(0), 0, address(0), 0);

        // Deploy SwapCore logic behind a SwapStore (production topology)
        swapCore = deployCore(address(admin));

        // Deploy mock USDC
        usdc = new MockUSDC();

        // Deploy mock oracles
        referenceRateOracle = new MockOracle();
        baseSwapRateOracle = new MockOracle();
        floatingBaseSwapRateOracle = new MockOracle();
        riskPremiumOracle = new MockOracle();

        // Set oracle values
        referenceRateOracle.setValue(0.05e18); // 5%
        baseSwapRateOracle.setValue(0.05e18); // 5%
        baseSwapRateOracle.setCompoundedQuote(true); // fixed slot: compounded-equivalent (E613)
        floatingBaseSwapRateOracle.setValue(0.05e18); // 5%
        riskPremiumOracle.setValue(0);

        // Set protocol multisig
        admin.setProtocolMultisig(multisig);

        // Mint USDC to market creator
        usdc.mint(marketCreator, 1000 * 10 ** 6); // 1000 USDC
    }

    /// @dev Helper: queue + warp + activate market creation fee
    function _enableFee(address token, uint256 amount) internal {
        admin.queueMarketCreationFee(token, amount);
        vm.warp(block.timestamp + 3 days);
        admin.activateMarketCreationFee();
    }

    // ============ Admin Configuration Tests ============

    function test_DefaultFeeConfiguration() public view {
        assertEq(admin.CREATE_MARKET_FEE_TOKEN(), address(0));
        assertEq(admin.CREATE_MARKET_FEE_AMOUNT(), 0);
    }

    function test_ConstructorSetsFee() public {
        Admin adminWithFee = new Admin(multisig, 0, address(usdc), FEE_AMOUNT);
        assertEq(adminWithFee.CREATE_MARKET_FEE_TOKEN(), address(usdc));
        assertEq(adminWithFee.CREATE_MARKET_FEE_AMOUNT(), FEE_AMOUNT);
    }

    function test_ConstructorRevertWhen_FeeWithoutMultisig() public {
        vm.expectRevert("Multisig not set");
        new Admin(address(0), 0, address(usdc), FEE_AMOUNT);
    }

    function test_QueueMarketCreationFee() public {
        uint256 expectedActivation = block.timestamp + 3 days;
        vm.expectEmit(true, true, true, true);
        emit MarketCreationFeeQueued(address(usdc), FEE_AMOUNT, expectedActivation);
        admin.queueMarketCreationFee(address(usdc), FEE_AMOUNT);

        assertEq(admin.pendingCreateMarketFeeToken(), address(usdc));
        assertEq(admin.pendingCreateMarketFeeAmount(), FEE_AMOUNT);
        assertEq(admin.pendingCreateMarketFeeActivationTime(), expectedActivation);
        // Live values unchanged
        assertEq(admin.CREATE_MARKET_FEE_TOKEN(), address(0));
        assertEq(admin.CREATE_MARKET_FEE_AMOUNT(), 0);
    }

    function test_ActivateMarketCreationFee() public {
        admin.queueMarketCreationFee(address(usdc), FEE_AMOUNT);
        vm.warp(block.timestamp + 3 days);

        vm.expectEmit(true, true, false, true);
        emit MarketCreationFeeTokenChanged(address(0), address(usdc));
        vm.expectEmit(true, false, false, true);
        emit MarketCreationFeeAmountChanged(0, FEE_AMOUNT);
        admin.activateMarketCreationFee();

        assertEq(admin.CREATE_MARKET_FEE_TOKEN(), address(usdc));
        assertEq(admin.CREATE_MARKET_FEE_AMOUNT(), FEE_AMOUNT);
        // Pending values cleared
        assertEq(admin.pendingCreateMarketFeeActivationTime(), 0);
    }

    function test_RevertWhen_ActivateBeforeTimelock() public {
        admin.queueMarketCreationFee(address(usdc), FEE_AMOUNT);
        vm.warp(block.timestamp + 3 days - 1);
        vm.expectRevert("Timelock not elapsed");
        admin.activateMarketCreationFee();
    }

    function test_RevertWhen_ActivateWithNoPending() public {
        vm.expectRevert("No pending market creation fee");
        admin.activateMarketCreationFee();
    }

    function test_RevertWhen_NonOwnerQueues() public {
        vm.prank(user2);
        vm.expectRevert();
        admin.queueMarketCreationFee(address(usdc), FEE_AMOUNT);
    }

    function test_RevertWhen_QueueZeroAmount() public {
        vm.expectRevert("Use disableMarketCreationFee");
        admin.queueMarketCreationFee(address(usdc), 0);
    }

    function test_RevertWhen_QueueWithoutMultisig() public {
        Admin newAdmin = new Admin(address(0), 0, address(0), 0);
        vm.expectRevert("Set multisig first");
        newAdmin.queueMarketCreationFee(address(usdc), FEE_AMOUNT);
    }

    function test_UpdateFeeViaTimelock() public {
        // Set initial fee
        _enableFee(address(usdc), FEE_AMOUNT);

        // Queue update to different amount
        uint256 newAmount = 100 * 10 ** 6;
        MockUSDC newToken = new MockUSDC();
        admin.queueMarketCreationFee(address(newToken), newAmount);
        vm.warp(block.timestamp + 3 days);
        admin.activateMarketCreationFee();

        assertEq(admin.CREATE_MARKET_FEE_TOKEN(), address(newToken));
        assertEq(admin.CREATE_MARKET_FEE_AMOUNT(), newAmount);
    }

    function test_DisableMarketCreationFee() public {
        _enableFee(address(usdc), FEE_AMOUNT);

        vm.expectEmit(true, true, false, true);
        emit MarketCreationFeeTokenChanged(address(usdc), address(0));
        vm.expectEmit(true, false, false, true);
        emit MarketCreationFeeAmountChanged(FEE_AMOUNT, 0);
        admin.disableMarketCreationFee();

        assertEq(admin.CREATE_MARKET_FEE_TOKEN(), address(0));
        assertEq(admin.CREATE_MARKET_FEE_AMOUNT(), 0);
    }

    function test_DisableClearsPending() public {
        admin.queueMarketCreationFee(address(usdc), FEE_AMOUNT);
        admin.disableMarketCreationFee();

        assertEq(admin.pendingCreateMarketFeeActivationTime(), 0);
        assertEq(admin.pendingCreateMarketFeeAmount(), 0);
    }

    // ============ Market Creation Without Fee Tests ============

    function test_CreateMarket_WithoutFeeConfiguration() public {
        // Create market with no fee configured (default state)
        vm.prank(owner);
        (bytes32 fixedId, bytes32 floatingId) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        // Markets should be created successfully
        assertTrue(fixedId != bytes32(0));
        assertTrue(floatingId != bytes32(0));
    }

    function test_CreateMarket_WithZeroAmount() public {
        // Configure token but zero amount
        // No fee configured (amount = 0)

        vm.prank(owner);
        (bytes32 fixedId, bytes32 floatingId) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        // Markets should be created successfully without fee transfer
        assertTrue(fixedId != bytes32(0));
        assertTrue(floatingId != bytes32(0));
    }

    // ============ Market Creation With Fee Tests ============

    function test_CreateMarket_WithFee() public {
        // Configure fee
        _enableFee(address(usdc), FEE_AMOUNT);

        // Give allowance to SwapCore
        vm.prank(marketCreator);
        usdc.approve(address(swapCore), FEE_AMOUNT);

        // Record balances before
        uint256 creatorBalanceBefore = usdc.balanceOf(marketCreator);
        uint256 multisigBalanceBefore = usdc.balanceOf(multisig);

        // Create market
        vm.prank(marketCreator);
        (bytes32 fixedId, bytes32 floatingId) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(usdc), // expectedFeeToken
            FEE_AMOUNT, // maxFeeAmount
            type(uint256).max // deadline
        );

        // Check balances after
        assertEq(usdc.balanceOf(marketCreator), creatorBalanceBefore - FEE_AMOUNT);
        assertEq(usdc.balanceOf(multisig), multisigBalanceBefore + FEE_AMOUNT);

        // Markets should be created
        assertTrue(fixedId != bytes32(0));
        assertTrue(floatingId != bytes32(0));
    }

    function test_CreateMarket_EmitsFeeEvent() public {
        // Configure fee
        _enableFee(address(usdc), FEE_AMOUNT);

        // Give allowance
        vm.prank(marketCreator);
        usdc.approve(address(swapCore), FEE_AMOUNT);

        // Expect event (we can't check the market IDs as they're computed)
        vm.expectEmit(false, false, true, true);
        emit MarketCreationFeeCollected(
            bytes32(0), // Will be replaced with actual
            bytes32(0), // Will be replaced with actual
            marketCreator,
            address(usdc),
            FEE_AMOUNT
        );

        vm.prank(marketCreator);
        swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(usdc), // expectedFeeToken
            FEE_AMOUNT, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    function test_RevertWhen_InsufficientAllowance() public {
        // Configure fee
        _enableFee(address(usdc), FEE_AMOUNT);

        // Don't give allowance
        vm.prank(marketCreator);
        vm.expectRevert();
        swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(usdc), // expectedFeeToken
            FEE_AMOUNT, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    function test_RevertWhen_InsufficientBalance() public {
        // Configure fee
        _enableFee(address(usdc), FEE_AMOUNT);

        // Give allowance but no balance
        vm.prank(user2);
        usdc.approve(address(swapCore), FEE_AMOUNT);

        vm.prank(user2);
        vm.expectRevert();
        swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(usdc), // expectedFeeToken
            FEE_AMOUNT, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    function test_MultipleMarketCreations_DeductFeesCorrectly() public {
        // Configure fee
        _enableFee(address(usdc), FEE_AMOUNT);

        // Give allowance for 3 market creations
        vm.prank(marketCreator);
        usdc.approve(address(swapCore), FEE_AMOUNT * 3);

        uint256 initialBalance = usdc.balanceOf(marketCreator);
        uint256 initialMultisigBalance = usdc.balanceOf(multisig);

        // Create 3 markets (nonce system ensures unique IDs)
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(marketCreator);
            swapCore.createMarket(
                address(referenceRateOracle),
                address(baseSwapRateOracle), // fixedBaseSwapRateOracle
                address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
                address(usdc),
                LIQUIDATION_THRESHOLD,
                SWAP_TERM,
                UTIL_FEE_SLOPE,
                KINK_UTILIZATION,
                MAX_KINK_FEE,
                true,
                EARLY_EXIT_FEE,
                LIQUIDATION_INCENTIVE,
                NUM_BUCKETS,
                BUCKET_INTERVAL,
                address(riskPremiumOracle),
                address(riskPremiumOracle),
                false,
                1, // minCollateral
                Types.RateConvention.Cumulative, // rateConvention
                0, // buyRateLimitWad
                false, // capEarlyExitGain
                address(usdc), // expectedFeeToken
                FEE_AMOUNT, // maxFeeAmount
                type(uint256).max // deadline
            );
        }

        // Check balances
        assertEq(usdc.balanceOf(marketCreator), initialBalance - (FEE_AMOUNT * 3));
        assertEq(usdc.balanceOf(multisig), initialMultisigBalance + (FEE_AMOUNT * 3));
    }

    // ============ Edge Cases ============

    function test_QueueMarketCreationFee_RevertsWhenMultisigNotSet() public {
        Admin newAdmin = new Admin(address(0), 0, address(0), 0);
        vm.expectRevert("Set multisig first");
        newAdmin.queueMarketCreationFee(address(usdc), FEE_AMOUNT);
    }

    function test_FeeChangeRequiresTimelock() public {
        // Configure initial fee
        _enableFee(address(usdc), FEE_AMOUNT);

        // Give allowance
        vm.prank(marketCreator);
        usdc.approve(address(swapCore), 1000 * 10 ** 6);

        // Create first market with initial fee
        uint256 balanceBefore1 = usdc.balanceOf(marketCreator);
        vm.prank(marketCreator);
        swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(usdc), // expectedFeeToken
            FEE_AMOUNT, // maxFeeAmount
            type(uint256).max // deadline
        );
        uint256 balanceAfter1 = usdc.balanceOf(marketCreator);
        assertEq(balanceBefore1 - balanceAfter1, FEE_AMOUNT);

        // Change fee amount via timelock
        uint256 newFeeAmount = 100 * 10 ** 6; // 100 USDC
        admin.queueMarketCreationFee(address(usdc), newFeeAmount);
        vm.warp(block.timestamp + 3 days);
        admin.activateMarketCreationFee();

        // Create second market with new fee (nonce system ensures unique ID)
        uint256 balanceBefore2 = usdc.balanceOf(marketCreator);
        vm.prank(marketCreator);
        swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(usdc), // expectedFeeToken
            newFeeAmount, // maxFeeAmount
            type(uint256).max // deadline
        );
        uint256 balanceAfter2 = usdc.balanceOf(marketCreator);
        assertEq(balanceBefore2 - balanceAfter2, newFeeAmount);
    }

    // ============ ERC20 Fee With Payable (no ETH) Tests ============

    function test_CreateMarket_Erc20Fee_ZeroMsgValue() public {
        // Configure ERC20 fee
        _enableFee(address(usdc), FEE_AMOUNT);

        // Give allowance
        vm.prank(marketCreator);
        usdc.approve(address(swapCore), FEE_AMOUNT);

        // Fund creator with ETH so we can verify none is consumed
        vm.deal(marketCreator, 1 ether);
        uint256 ethBefore = marketCreator.balance;
        uint256 usdcBefore = usdc.balanceOf(marketCreator);
        uint256 multisigUsdcBefore = usdc.balanceOf(multisig);

        // Create market with explicit {value: 0}
        vm.prank(marketCreator);
        (bytes32 fixedId, bytes32 floatingId) = swapCore.createMarket{value: 0}(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(usdc), // expectedFeeToken
            FEE_AMOUNT, // maxFeeAmount
            type(uint256).max // deadline
        );

        // ERC20 fee collected
        assertEq(usdc.balanceOf(marketCreator), usdcBefore - FEE_AMOUNT);
        assertEq(usdc.balanceOf(multisig), multisigUsdcBefore + FEE_AMOUNT);

        // No ETH consumed (gas is free in Foundry tests with vm.prank)
        assertEq(marketCreator.balance, ethBefore);

        // No ETH stuck in contract
        assertEq(address(swapCore).balance, 0);

        assertTrue(fixedId != bytes32(0));
        assertTrue(floatingId != bytes32(0));
    }

    function test_CreateMarket_Erc20Fee_NoValueSent() public {
        // Configure ERC20 fee
        _enableFee(address(usdc), FEE_AMOUNT);

        // Give allowance
        vm.prank(marketCreator);
        usdc.approve(address(swapCore), FEE_AMOUNT);

        uint256 usdcBefore = usdc.balanceOf(marketCreator);

        // Call without any value specifier — confirms payable modifier doesn't break plain calls
        vm.prank(marketCreator);
        (bytes32 fixedId, bytes32 floatingId) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(usdc), // expectedFeeToken
            FEE_AMOUNT, // maxFeeAmount
            type(uint256).max // deadline
        );

        assertEq(usdc.balanceOf(marketCreator), usdcBefore - FEE_AMOUNT);
        assertEq(address(swapCore).balance, 0);
        assertTrue(fixedId != bytes32(0));
        assertTrue(floatingId != bytes32(0));
    }

    function test_CreateMarket_NoFee_NoEth_StillWorks() public {
        // No fee configured (defaults: token=address(0), amount=0)
        // Confirm market creation works with zero fee and zero ETH
        vm.prank(owner);
        (bytes32 fixedId, bytes32 floatingId) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );

        assertEq(address(swapCore).balance, 0);
        assertTrue(fixedId != bytes32(0));
        assertTrue(floatingId != bytes32(0));
    }

    // ============ ETH Fee Tests ============

    function test_CreateMarket_WithEthFee() public {
        // Configure fee with address(0) token = ETH
        uint256 ethFee = 0.01 ether;
        _enableFee(address(0), ethFee);

        // Fund marketCreator with ETH
        vm.deal(marketCreator, 1 ether);

        // Record balances before
        uint256 creatorBalanceBefore = marketCreator.balance;
        uint256 multisigBalanceBefore = multisig.balance;

        // Create market with ETH fee
        vm.prank(marketCreator);
        (bytes32 fixedId, bytes32 floatingId) = swapCore.createMarket{value: ethFee}(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            ethFee, // maxFeeAmount
            type(uint256).max // deadline
        );

        // Check ETH balances
        assertEq(multisig.balance, multisigBalanceBefore + ethFee);
        // Creator balance decreased by at least ethFee (gas also consumed, so use >=)
        assertTrue(creatorBalanceBefore - marketCreator.balance >= ethFee);

        // Markets should be created
        assertTrue(fixedId != bytes32(0));
        assertTrue(floatingId != bytes32(0));
    }

    function test_CreateMarket_WithEthFee_RefundsExcess() public {
        // Configure ETH fee
        uint256 ethFee = 0.01 ether;
        _enableFee(address(0), ethFee);

        // Fund marketCreator with ETH
        vm.deal(marketCreator, 1 ether);

        uint256 excess = 0.05 ether;
        uint256 creatorBalanceBefore = marketCreator.balance;
        uint256 multisigBalanceBefore = multisig.balance;

        // Send more ETH than needed
        vm.prank(marketCreator);
        swapCore.createMarket{value: ethFee + excess}(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            ethFee, // maxFeeAmount
            type(uint256).max // deadline
        );

        // Only the fee amount should go to multisig
        assertEq(multisig.balance, multisigBalanceBefore + ethFee);

        // SwapCore should have no ETH left
        assertEq(address(swapCore).balance, 0);
    }

    function test_RevertWhen_InsufficientEthFee() public {
        // Configure ETH fee
        uint256 ethFee = 0.01 ether;
        _enableFee(address(0), ethFee);

        // Fund marketCreator
        vm.deal(marketCreator, 1 ether);

        // Send less ETH than required
        vm.prank(marketCreator);
        vm.expectRevert(Errors.E150.selector);
        swapCore.createMarket{value: ethFee - 1}(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            ethFee, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    function test_CreateMarket_WithEthFee_EmitsFeeEvent() public {
        // Configure ETH fee
        uint256 ethFee = 0.01 ether;
        _enableFee(address(0), ethFee);

        vm.deal(marketCreator, 1 ether);

        // Expect event with address(0) as feeToken
        vm.expectEmit(false, false, true, true);
        emit MarketCreationFeeCollected(
            bytes32(0),
            bytes32(0),
            marketCreator,
            address(0),
            ethFee
        );

        vm.prank(marketCreator);
        swapCore.createMarket{value: ethFee}(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            ethFee, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    function test_QueueMarketCreationFee_EthFee_RevertsWhenMultisigNotSet() public {
        Admin newAdmin = new Admin(address(0), 0, address(0), 0);
        vm.expectRevert("Set multisig first");
        newAdmin.queueMarketCreationFee(address(0), 0.01 ether);
    }

    function test_CreateMarket_RefundsEthWhenErc20Fee() public {
        // Configure ERC20 fee
        _enableFee(address(usdc), FEE_AMOUNT);

        // Give allowance for ERC20
        vm.prank(marketCreator);
        usdc.approve(address(swapCore), FEE_AMOUNT);

        // Fund with ETH
        vm.deal(marketCreator, 1 ether);
        uint256 creatorEthBefore = marketCreator.balance;

        // Accidentally send ETH with an ERC20 fee — should be refunded
        vm.prank(marketCreator);
        swapCore.createMarket{value: 0.05 ether}(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(usdc), // expectedFeeToken
            FEE_AMOUNT, // maxFeeAmount
            type(uint256).max // deadline
        );

        // No ETH should be stuck in SwapCore
        assertEq(address(swapCore).balance, 0);
    }

    function testFuzz_EthFeeAmount(uint256 ethFee) public {
        // Bound to reasonable ETH values
        ethFee = bound(ethFee, 1, 10 ether);

        // Configure ETH fee
        _enableFee(address(0), ethFee);

        // Fund marketCreator
        vm.deal(marketCreator, ethFee * 2);

        uint256 multisigBalanceBefore = multisig.balance;

        vm.prank(marketCreator);
        swapCore.createMarket{value: ethFee}(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            ethFee, // maxFeeAmount
            type(uint256).max // deadline
        );

        assertEq(multisig.balance, multisigBalanceBefore + ethFee);
        assertEq(address(swapCore).balance, 0);
    }

    // ============ ERC20 Fee Fuzz Test ============

    function testFuzz_FeeAmount(uint256 feeAmount) public {
        // Bound fee amount to reasonable values
        feeAmount = bound(feeAmount, 1, 10000 * 10 ** 6); // 1 to 10000 USDC

        // Configure fee
        _enableFee(address(usdc), feeAmount);

        // Mint enough USDC to market creator
        usdc.mint(marketCreator, feeAmount * 2);

        // Give allowance
        vm.prank(marketCreator);
        usdc.approve(address(swapCore), feeAmount);

        uint256 balanceBefore = usdc.balanceOf(marketCreator);
        uint256 multisigBalanceBefore = usdc.balanceOf(multisig);

        // Create market
        vm.prank(marketCreator);
        swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            true,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle),
            address(riskPremiumOracle),
            false,
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(usdc), // expectedFeeToken
            feeAmount, // maxFeeAmount
            type(uint256).max // deadline
        );

        // Verify exact fee amount was transferred
        assertEq(usdc.balanceOf(marketCreator), balanceBefore - feeAmount);
        assertEq(usdc.balanceOf(multisig), multisigBalanceBefore + feeAmount);
    }

    // ============ Fee Acceptance Guard Tests (L-06) ============

    /// @dev Helper: createMarket with default market params and explicit fee acceptance bounds
    function _createMarketWithFeeBounds(
        address expectedFeeToken,
        uint256 maxFeeAmount,
        uint256 deadline
    ) internal returns (bytes32 fixedId, bytes32 floatingId) {
        (fixedId, floatingId) = swapCore.createMarket(
            address(referenceRateOracle), address(baseSwapRateOracle), address(floatingBaseSwapRateOracle),
            address(usdc), LIQUIDATION_THRESHOLD, SWAP_TERM, UTIL_FEE_SLOPE, KINK_UTILIZATION,
            MAX_KINK_FEE, true, EARLY_EXIT_FEE, LIQUIDATION_INCENTIVE, NUM_BUCKETS, BUCKET_INTERVAL,
            address(riskPremiumOracle), address(riskPremiumOracle), false, 1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            expectedFeeToken, maxFeeAmount, deadline
        );
    }

    function test_RevertWhen_DeadlinePassed() public {
        vm.expectRevert(Errors.E153.selector);
        _createMarketWithFeeBounds(address(0), 0, block.timestamp - 1);
    }

    function test_CreateMarket_AtExactDeadline_Succeeds() public {
        (bytes32 fixedId, ) = _createMarketWithFeeBounds(address(0), 0, block.timestamp);
        assertTrue(fixedId != bytes32(0));
    }

    function test_RevertWhen_FeeTokenMismatch() public {
        _enableFee(address(usdc), FEE_AMOUNT);
        vm.expectRevert(Errors.E154.selector);
        _createMarketWithFeeBounds(address(0), type(uint256).max, block.timestamp);
    }

    function test_RevertWhen_FeeExceedsMax() public {
        _enableFee(address(usdc), FEE_AMOUNT);
        vm.expectRevert(Errors.E155.selector);
        _createMarketWithFeeBounds(address(usdc), FEE_AMOUNT - 1, block.timestamp);
    }

    function test_ZeroFee_IgnoresFeeBounds() public {
        // With no live fee nothing is spent, so stale bounds naming another token are harmless
        (bytes32 fixedId, ) = _createMarketWithFeeBounds(address(usdc), 123, block.timestamp);
        assertTrue(fixedId != bytes32(0));
    }

    function test_StaleCalldata_QueuedFeeActivation_Reverts() public {
        // The L-06 scenario: calldata prepared while no fee is configured
        // (expectedFeeToken = address(0), maxFeeAmount = 0) while the creator holds a
        // standing USDC allowance; a queued fee activates before the tx lands.
        vm.prank(marketCreator);
        usdc.approve(address(swapCore), type(uint256).max);

        _enableFee(address(usdc), FEE_AMOUNT);

        uint256 balanceBefore = usdc.balanceOf(marketCreator);
        vm.prank(marketCreator);
        vm.expectRevert(Errors.E154.selector);
        _createMarketWithFeeBounds(address(0), 0, type(uint256).max);

        // The newly activated fee was not pulled from the standing allowance
        assertEq(usdc.balanceOf(marketCreator), balanceBefore);
    }

    // ============ Reentrancy Protection Tests ============

    function test_CreateMarket_EthFee_ReentrantMultisig_Reverts() public {
        // Deploy a malicious multisig that tries to reenter createMarket on receive
        ReentrantMultisig malicious = new ReentrantMultisig(address(swapCore));

        // Configure ETH fee with malicious multisig (rotate via timelock since bootstrap is already set)
        _enableFee(address(0), 0.1 ether);
        admin.queueProtocolMultisig(address(malicious));
        vm.warp(block.timestamp + 3 days);
        admin.activateProtocolMultisig();

        // Set up the reentrancy attack parameters
        malicious.setAttackParams(
            address(referenceRateOracle),
            address(baseSwapRateOracle),
            address(floatingBaseSwapRateOracle),
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle)
        );

        // Fund the malicious contract with enough ETH for two calls
        vm.deal(address(malicious), 1 ether);

        // The malicious contract is both the fee multisig and the caller. CEI ordering
        // finalizes all state before the ETH fee transfer. The reentrant call from receive()
        // hits nonReentrant and reverts; the fee .call{value} swallows that and foregoes the
        // fee (refunding the caller). The refund then re-enters the malicious receive(), which
        // reverts again, so the refund .call fails and createMarket surfaces E151. Either way
        // the reentrant attack is blocked and the tx reverts.
        vm.expectRevert(Errors.E151.selector);
        malicious.attack();
    }

    function test_CreateMarket_EthRefund_ReentrantOwner_Reverts() public {
        // Deploy a malicious owner that tries to reenter from the ETH refund callback
        ReentrantOwner malicious = new ReentrantOwner(address(swapCore));

        // Configure ETH fee (small fee, owner will overpay to trigger refund)
        _enableFee(address(0), 0.1 ether);

        // Set up the reentrancy attack parameters
        malicious.setAttackParams(
            address(referenceRateOracle),
            address(baseSwapRateOracle),
            address(floatingBaseSwapRateOracle),
            address(usdc),
            LIQUIDATION_THRESHOLD,
            SWAP_TERM,
            UTIL_FEE_SLOPE,
            KINK_UTILIZATION,
            MAX_KINK_FEE,
            EARLY_EXIT_FEE,
            LIQUIDATION_INCENTIVE,
            NUM_BUCKETS,
            BUCKET_INTERVAL,
            address(riskPremiumOracle)
        );

        // Fund the malicious contract
        vm.deal(address(malicious), 1 ether);

        // Attack: overpay to trigger refund, reenter from receive(). CEI ordering
        // ensures all state is finalized before the refund. The reentrant call hits
        // nonReentrant, .call{value} swallows the revert → E151.
        vm.expectRevert(Errors.E151.selector);
        malicious.attack();
    }
}

/// @dev Malicious multisig that reenters createMarket when it receives the ETH fee
contract ReentrantMultisig {
    SwapCore public swapCore;
    bool public attacking;

    address referenceRateOracle;
    address baseSwapRateOracle;
    address floatingBaseOracle;
    address swapToken;
    uint64 leverageMultiplier;
    uint32 swapTerm;
    uint256 utilFeeSlopeWad;
    uint256 kinkUtilization;
    uint256 maxKinkFeeWad;
    uint256 earlyExitFee;
    uint256 liquidationIncentive;
    uint32 numBuckets;
    uint32 bucketInterval;
    address riskPremiumOracle;

    constructor(address _swapCore) {
        swapCore = SwapCore(_swapCore);
    }

    function setAttackParams(
        address _refOracle,
        address _baseOracle,
        address _floatingBaseOracle,
        address _swapToken,
        uint64 _colRatio,
        uint32 _swapTerm,
        uint256 _utilSlope,
        uint256 _kinkUtil,
        uint256 _maxKinkFee,
        uint256 _earlyExitFee,
        uint256 _liqIncentive,
        uint32 _numBuckets,
        uint32 _bucketInterval,
        address _riskOracle
    ) external {
        referenceRateOracle = _refOracle;
        baseSwapRateOracle = _baseOracle;
        floatingBaseOracle = _floatingBaseOracle;
        swapToken = _swapToken;
        leverageMultiplier = _colRatio;
        swapTerm = _swapTerm;
        utilFeeSlopeWad = _utilSlope;
        kinkUtilization = _kinkUtil;
        maxKinkFeeWad = _maxKinkFee;
        earlyExitFee = _earlyExitFee;
        liquidationIncentive = _liqIncentive;
        numBuckets = _numBuckets;
        bucketInterval = _bucketInterval;
        riskPremiumOracle = _riskOracle;
    }

    function attack() external {
        attacking = true;
        swapCore.createMarket{value: 0.1 ether}(
            referenceRateOracle, baseSwapRateOracle, floatingBaseOracle, swapToken,
            leverageMultiplier, swapTerm, utilFeeSlopeWad,
            kinkUtilization, maxKinkFeeWad, true, earlyExitFee,
            liquidationIncentive, numBuckets, bucketInterval,
            riskPremiumOracle, riskPremiumOracle, false, 1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            type(uint256).max, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    // When this contract receives the ETH fee as multisig, reenter createMarket
    receive() external payable {
        if (attacking) {
            attacking = false;
            swapCore.createMarket{value: 0.1 ether}(
                referenceRateOracle, baseSwapRateOracle, floatingBaseOracle, swapToken,
                leverageMultiplier, swapTerm, utilFeeSlopeWad,
                kinkUtilization, maxKinkFeeWad, true, earlyExitFee,
                liquidationIncentive, numBuckets, bucketInterval,
                riskPremiumOracle, riskPremiumOracle, false, 1,
                Types.RateConvention.Cumulative,
                0, // buyRateLimitWad
                false, // capEarlyExitGain
                address(0), // expectedFeeToken
                type(uint256).max, // maxFeeAmount
                type(uint256).max // deadline
            );
        }
    }
}

/// @dev Malicious owner that reenters createMarket when it receives an ETH refund
contract ReentrantOwner {
    SwapCore public swapCore;
    bool public attacking;

    address referenceRateOracle;
    address baseSwapRateOracle;
    address floatingBaseOracle;
    address swapToken;
    uint64 leverageMultiplier;
    uint32 swapTerm;
    uint256 utilFeeSlopeWad;
    uint256 kinkUtilization;
    uint256 maxKinkFeeWad;
    uint256 earlyExitFee;
    uint256 liquidationIncentive;
    uint32 numBuckets;
    uint32 bucketInterval;
    address riskPremiumOracle;

    constructor(address _swapCore) {
        swapCore = SwapCore(_swapCore);
    }

    function setAttackParams(
        address _refOracle,
        address _baseOracle,
        address _floatingBaseOracle,
        address _swapToken,
        uint64 _colRatio,
        uint32 _swapTerm,
        uint256 _utilSlope,
        uint256 _kinkUtil,
        uint256 _maxKinkFee,
        uint256 _earlyExitFee,
        uint256 _liqIncentive,
        uint32 _numBuckets,
        uint32 _bucketInterval,
        address _riskOracle
    ) external {
        referenceRateOracle = _refOracle;
        baseSwapRateOracle = _baseOracle;
        floatingBaseOracle = _floatingBaseOracle;
        swapToken = _swapToken;
        leverageMultiplier = _colRatio;
        swapTerm = _swapTerm;
        utilFeeSlopeWad = _utilSlope;
        kinkUtilization = _kinkUtil;
        maxKinkFeeWad = _maxKinkFee;
        earlyExitFee = _earlyExitFee;
        liquidationIncentive = _liqIncentive;
        numBuckets = _numBuckets;
        bucketInterval = _bucketInterval;
        riskPremiumOracle = _riskOracle;
    }

    function attack() external {
        attacking = true;
        // Overpay (0.5 ether when fee is 0.1 ether) to trigger refund
        swapCore.createMarket{value: 0.5 ether}(
            referenceRateOracle, baseSwapRateOracle, floatingBaseOracle, swapToken,
            leverageMultiplier, swapTerm, utilFeeSlopeWad,
            kinkUtilization, maxKinkFeeWad, true, earlyExitFee,
            liquidationIncentive, numBuckets, bucketInterval,
            riskPremiumOracle, riskPremiumOracle, false, 1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            type(uint256).max, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    // When this contract receives the ETH refund, reenter createMarket
    receive() external payable {
        if (attacking) {
            attacking = false;
            swapCore.createMarket{value: 0.1 ether}(
                referenceRateOracle, baseSwapRateOracle, floatingBaseOracle, swapToken,
                leverageMultiplier, swapTerm, utilFeeSlopeWad,
                kinkUtilization, maxKinkFeeWad, true, earlyExitFee,
                liquidationIncentive, numBuckets, bucketInterval,
                riskPremiumOracle, riskPremiumOracle, false, 1,
                Types.RateConvention.Cumulative,
                0, // buyRateLimitWad
                false, // capEarlyExitGain
                address(0), // expectedFeeToken
                type(uint256).max, // maxFeeAmount
                type(uint256).max // deadline
            );
        }
    }
}
