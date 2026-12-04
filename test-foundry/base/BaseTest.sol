// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../../contracts/SwapCore.sol";
import "./SwapCoreHarness.sol";
import "./CoreDeployer.sol";
import "../../contracts/Admin.sol";
import "../../contracts/lib/SwapFormulas.sol";
import "../mocks/MockOracle.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Simple ERC20 with unrestricted minting for testing
contract TestERC20 is ERC20 {
    uint8 private _dec;

    constructor(string memory name_, string memory symbol_, uint8 decimals_) ERC20(name_, symbol_) {
        _dec = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @title BaseTest
/// @notice Shared base contract for all Kairos Foundry tests.
///         Deploys the full protocol stack and provides helper functions.
abstract contract BaseTest is Test, CoreDeployer {
    // ── Constants ──────────────────────────────────────────────────────
    uint256 internal constant WAD = 1e18;
    uint256 internal constant SECONDS_IN_YEAR = 31536000;

    // Default market parameters
    uint64 internal constant DEFAULT_LIQ_THRESHOLD = 0.95e18;
    uint32 internal constant DEFAULT_SWAP_TERM = 86400; // 1 day
    uint256 internal constant DEFAULT_UTIL_SLOPE = 0.01e18; // 1%
    uint256 internal constant DEFAULT_KINK_UTIL = 0.7e18; // 70%
    uint256 internal constant DEFAULT_MAX_KINK_FEE = 0.05e18; // 5%
    uint256 internal constant DEFAULT_EARLY_EXIT_FEE = 0.01e18; // 1%
    uint256 internal constant DEFAULT_LIQ_INCENTIVE = 0.05e18; // 5%
    uint32 internal constant DEFAULT_NUM_BUCKETS = 25;
    uint32 internal constant DEFAULT_BUCKET_INTERVAL = 14400; // 4 hours (>= term/MAX_ACTIVE_WINDOWS = 86400/6 = 14400, E729 DoS floor)
    int256 internal constant DEFAULT_BASE_RATE = 0.05e18; // 5%
    int256 internal constant DEFAULT_REF_RATE = 0.05e18; // 5%
    int256 internal constant DEFAULT_RISK_PREMIUM = 0.001e18; // 0.1%

    // ── Core contracts ────────────────────────────────────────────────
    SwapCore public swapCore;
    Admin public admin;

    // ── Oracles ───────────────────────────────────────────────────────
    MockOracle public referenceRateOracle;
    /// @dev Fixed-side base oracle — attests a compounded-equivalent quote, as the
    ///      creation gate requires for the BUY_FIXED slot of a Cumulative market (E613).
    MockOracle public baseSwapRateOracle;
    /// @dev Floating-side base oracle — un-bumped attestation (default), as the creation
    ///      gate requires for the BUY_FLOATING slot (E614). Same default rate as the fixed
    ///      side; tests that move base rates mid-test must set the side they exercise.
    MockOracle public floatingBaseSwapRateOracle;
    MockOracle public riskPremiumOracle;

    // ── Token ─────────────────────────────────────────────────────────
    TestERC20 public token; // 6 decimals (USDC-like)

    // ── Market IDs ────────────────────────────────────────────────────
    bytes32 public fixedMarketId;
    bytes32 public floatingMarketId;

    // ── Actors ────────────────────────────────────────────────────────
    address public lp1;
    address public lp2;
    address public lp3;
    address public buyer1;
    address public buyer2;
    address public buyer3;
    address public liquidator;

    // ── Setup ─────────────────────────────────────────────────────────

    function setUp() public virtual {
        // Create actor addresses
        lp1 = makeAddr("lp1");
        lp2 = makeAddr("lp2");
        lp3 = makeAddr("lp3");
        buyer1 = makeAddr("buyer1");
        buyer2 = makeAddr("buyer2");
        buyer3 = makeAddr("buyer3");
        liquidator = makeAddr("liquidator");

        // Deploy core contracts (test contract is owner of all). The harness logic sits
        // behind a SwapStore (production topology); `swapCore` is the store address.
        admin = new Admin(address(0), 0, address(0), 0);
        swapCore = deployCoreHarness(address(admin));

        // Deploy oracles and set default rates
        referenceRateOracle = new MockOracle();
        baseSwapRateOracle = new MockOracle();
        floatingBaseSwapRateOracle = new MockOracle();
        riskPremiumOracle = new MockOracle();

        referenceRateOracle.setValue(DEFAULT_REF_RATE);
        baseSwapRateOracle.setValue(DEFAULT_BASE_RATE);
        baseSwapRateOracle.setCompoundedQuote(true);
        floatingBaseSwapRateOracle.setValue(DEFAULT_BASE_RATE);
        riskPremiumOracle.setValue(DEFAULT_RISK_PREMIUM);

        // Deploy test token (6 decimals like USDC)
        token = new TestERC20("Test USDC", "tUSDC", 6);

        // Create default market pair (test contract is owner, so it can create markets).
        (fixedMarketId, floatingMarketId) = swapCore.createMarket(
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
            address(riskPremiumOracle), // fixed risk premium oracle
            address(riskPremiumOracle), // floating risk premium oracle
            false, // lpWhitelistEnabled
            1, // minCollateral
            Types.RateConvention.Cumulative, // rateConvention
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    // ── Helpers ────────────────────────────────────────────────────────

    /// @notice Mint tokens to `user` and approve SwapCore to spend them
    function _mintAndApprove(address user, uint256 amount) internal {
        token.mint(user, amount);
        vm.prank(user);
        token.approve(address(swapCore), amount);
    }

    /// @notice LP supplies collateral to a market
    function _supplyCollateral(address lp, bytes32 marketId, uint256 amount) internal {
        _mintAndApprove(lp, amount);
        vm.prank(lp);
        swapCore.supplyCollateral(marketId, amount, lp, 0);
    }

    /// @notice Buyer buys a swap, auto-calculating and minting required collateral
    function _buySwap(address buyer, bytes32 marketId, uint256 notional) internal returns (bytes32 swapId) {
        // Over-approve: mint a generous amount to cover collateral + protocol fee.
        // In practice the contract pulls exactly what it needs.
        uint256 generous = notional; // notional itself is usually far more than the collateral needed
        _mintAndApprove(buyer, generous);
        vm.prank(buyer);
        swapId = swapCore.buySwap(marketId, notional, buyer, type(int256).max, 0, type(uint256).max);
    }

    /// @notice Advance block.timestamp by `secs` seconds
    function _advanceTime(uint256 secs) internal {
        vm.warp(block.timestamp + secs);
    }

    /// @notice Advance time (MockOracle auto-projects cumulative index via elapsed time)
    /// @dev With the auto-projecting MockOracle, getCumulativeIndex() automatically
    ///      computes the projected value based on elapsed time and the current rate.
    ///      No explicit index update needed — matches old rateIndex.update() behavior.
    function _advanceTimeAndIndex(uint256 secs) internal {
        _advanceTime(secs);
    }

    /// @notice Update an oracle rate
    function _setOracleRate(MockOracle oracle, int256 rate) internal {
        oracle.setValue(rate);
    }

    /// @notice Read a bucket through the harness (`buckets` is internal in production SwapCore).
    ///         Only valid on the BaseTest-deployed instance; tests that redeploy a plain SwapCore
    ///         cannot use it.
    function _bucketAt(bytes32 marketId, uint256 bucketId) internal view returns (Types.Bucket memory) {
        return SwapCoreHarness(address(swapCore)).bucketAt(marketId, bucketId);
    }

    /// @notice Settle a single swap via makePayment
    function _settleSwap(bytes32 swapId) internal {
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        swapCore.makePayment(ids);
    }

    /// @notice Get pool metrics for a market
    function _getPoolMetrics(
        bytes32 marketId
    ) internal view returns (uint256 totalShares, uint256 totalCollateral, uint256 lockedCollateral) {
        return swapCore.getPoolMetrics(marketId);
    }

    /// @notice Get key swap position fields without destructuring all fields
    function _getSwapState(
        bytes32 swapId
    )
        internal
        view
        returns (uint256 collateralBalance, uint256 notionalAmount, uint256 poolCollateralBacking, bool settled)
    {
        (
            ,
            ,
            // 0: marketId
            // 1: userAddress
            settled, // 2
            ,
            // 3: isEarlyExit
            collateralBalance, // 4
            notionalAmount, // 5
            ,
            ,
            ,
            ,
            // 6: baseRate
            // 7: swapRate
            // 8: entryTimestamp
            // 9: entryFloatingIndex
            poolCollateralBacking, // 10
            // 11: utilFee
            // 12: riskPremium
            ,
            ,
            // 13: liquidationBounty
        ) = swapCore.swapPositions(swapId);
    }
}
