// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { SwapStore } from "../contracts/SwapStore.sol";
import { SwapStoreGovernor } from "../contracts/SwapStoreGovernor.sol";
import { SwapCoreHarness } from "./base/SwapCoreHarness.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @notice V2 logic module with a marker function, proving new code goes live post-upgrade.
contract SwapCoreHarnessV2 is SwapCoreHarness {
    constructor(address admin_) SwapCoreHarness(admin_) {}

    function implVersion() external pure returns (uint256) {
        return 2;
    }
}

/// @notice ERC20 whose transferFrom probes the core mid-call: records `isLocked()` and the
///         revert data of a reentrant `supplyCollateral` attempt, then completes the transfer.
contract ReentrantProbeToken is ERC20 {
    SwapCore public target;
    bytes32 public probeMarketId;
    bool public probeArmed;
    bool public sawLockedDuringCall;
    bool public innerCallSucceeded;
    bytes public innerRevertData;

    constructor() ERC20("Reentrant Probe", "REPR") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function arm(SwapCore target_, bytes32 marketId_) external {
        target = target_;
        probeMarketId = marketId_;
        probeArmed = true;
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        if (probeArmed) {
            probeArmed = false;
            sawLockedDuringCall = target.isLocked();
            try target.supplyCollateral(probeMarketId, 1, from, 0) {
                innerCallSucceeded = true;
            } catch (bytes memory data) {
                innerRevertData = data;
            }
        }
        return super.transferFrom(from, to, amount);
    }
}

/// @title SwapStoreTest
/// @notice Governance + delegatecall-semantics coverage for the SwapStore / SwapStoreGovernor
///         pair. The regular protocol suite already runs entirely through the store via
///         BaseTest/CoreDeployer; this file covers what is specific to the store itself:
///         upgrade lifecycle, one-way renounce, storage/funds persistence across an upgrade,
///         selector-collision and storage-purity guards, and proxy edge semantics.
contract SwapStoreTest is BaseTest {
    /// @dev Standard ERC-1967 implementation slot.
    bytes32 internal constant ERC1967_IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    // Mirrors of governor/store events for expectEmit.
    event ImplementationQueued(address indexed newImplementation, uint256 activationTime);
    event ImplementationActivated(
        address indexed oldImplementation,
        address indexed newImplementation,
        uint256 generation
    );
    event ImplementationCancelled(address indexed cancelledImplementation);
    event RenounceUpgradabilityQueued(uint256 activationTime);
    event RenounceUpgradabilityCancelled();
    event UpgradabilityRenounced();
    event OwnershipTransferQueued(address indexed newOwner, uint256 activationTime);
    event OwnershipTransferCancelled();
    event GuardianTransferred(address indexed oldGuardian, address indexed newGuardian);
    event GuardianRetired();

    SwapStore internal store;
    address internal implV1;

    function setUp() public override {
        super.setUp();
        store = coreGovernor.store();
        implV1 = store.kairosImplementation();
    }

    function _deployV2() internal returns (SwapCoreHarnessV2) {
        return new SwapCoreHarnessV2(address(admin));
    }

    function _queueAndActivate(address newImpl) internal {
        coreGovernor.queueImplementation(newImpl);
        // Absolute warp target: `vm.warp(block.timestamp + x)` twice in one frame is unsafe
        // under via-IR CSE (see project lessons).
        vm.warp(coreGovernor.pendingImplementationActivation());
        coreGovernor.activateImplementation();
    }

    // ────────────────────────────────────────────────────────────────────────
    // Wiring
    // ────────────────────────────────────────────────────────────────────────

    function test_initialWiring() public view {
        assertEq(store.KAIROS_GOVERNOR(), address(coreGovernor));
        assertEq(address(coreGovernor.store()), address(swapCore));
        assertEq(store.kairosImplementation(), implV1);
        assertEq(
            address(uint160(uint256(vm.load(address(store), ERC1967_IMPL_SLOT)))),
            implV1,
            "ERC1967 slot mismatch"
        );
        assertEq(coreGovernor.owner(), address(this));
        assertEq(coreGovernor.guardian(), address(this));
        assertFalse(coreGovernor.upgradabilityRenounced());
        assertEq(coreGovernor.implementationGeneration(), 1);
        assertEq(coreGovernor.ACTIVATION_WINDOW(), 14 days);
        // The `admin` immutable lives in logic bytecode and reads correctly via delegatecall.
        assertEq(address(swapCore.admin()), address(admin));
    }

    /// @notice The release number is readable through the store (docs/UPGRADE_SAFETY.md item 6). Bump
    ///         this with SwapCore.CORE_VERSION on every logic release.
    function test_coreVersionReadsThroughStore() public view {
        assertEq(swapCore.CORE_VERSION(), 2);
    }

    // ────────────────────────────────────────────────────────────────────────
    // Upgrade lifecycle
    // ────────────────────────────────────────────────────────────────────────

    function test_queueAndActivateImplementation() public {
        SwapCoreHarnessV2 v2 = _deployV2();

        uint256 eta = block.timestamp + coreGovernor.IMPLEMENTATION_TIMELOCK();
        vm.expectEmit(true, false, false, true, address(coreGovernor));
        emit ImplementationQueued(address(v2), eta);
        coreGovernor.queueImplementation(address(v2));

        assertEq(coreGovernor.pendingImplementation(), address(v2));
        assertEq(coreGovernor.pendingImplementationActivation(), eta);

        vm.warp(eta);
        vm.expectEmit(true, true, false, true, address(coreGovernor));
        emit ImplementationActivated(implV1, address(v2), 2);
        coreGovernor.activateImplementation();

        assertEq(store.kairosImplementation(), address(v2));
        assertEq(coreGovernor.pendingImplementation(), address(0));
        assertEq(coreGovernor.pendingImplementationActivation(), 0);
        // New code is live at the store address; generation ticked.
        assertEq(SwapCoreHarnessV2(address(swapCore)).implVersion(), 2);
        assertEq(coreGovernor.implementationGeneration(), 2);
    }

    function test_activateBeforeTimelockReverts() public {
        SwapCoreHarnessV2 v2 = _deployV2();
        coreGovernor.queueImplementation(address(v2));
        uint256 eta = coreGovernor.pendingImplementationActivation();
        vm.warp(eta - 1);
        vm.expectRevert(abi.encodeWithSelector(SwapStoreGovernor.TimelockNotElapsed.selector, eta));
        coreGovernor.activateImplementation();
    }

    function test_cancelPendingImplementation() public {
        SwapCoreHarnessV2 v2 = _deployV2();
        coreGovernor.queueImplementation(address(v2));
        vm.expectEmit(true, false, false, true, address(coreGovernor));
        emit ImplementationCancelled(address(v2));
        coreGovernor.cancelPendingImplementation();
        assertEq(coreGovernor.pendingImplementation(), address(0));
        assertEq(coreGovernor.pendingImplementationActivation(), 0);
        // Nothing to activate anymore.
        vm.expectRevert(SwapStoreGovernor.NoPendingChange.selector);
        coreGovernor.activateImplementation();
    }

    function test_queueValidationReverts() public {
        // Zero address.
        vm.expectRevert(SwapStoreGovernor.ZeroAddress.selector);
        coreGovernor.queueImplementation(address(0));

        // Current implementation.
        vm.expectRevert(SwapStoreGovernor.SameImplementation.selector);
        coreGovernor.queueImplementation(implV1);

        // The store itself (would delegatecall-loop).
        vm.expectRevert(SwapStoreGovernor.SameImplementation.selector);
        coreGovernor.queueImplementation(address(store));

        // EOA / no code.
        vm.expectRevert(SwapStoreGovernor.ImplementationUnhealthy.selector);
        coreGovernor.queueImplementation(makeAddr("eoa"));

        // Queue-while-pending.
        SwapCoreHarnessV2 v2 = _deployV2();
        coreGovernor.queueImplementation(address(v2));
        SwapCoreHarnessV2 v2b = _deployV2();
        vm.expectRevert(SwapStoreGovernor.ChangeAlreadyPending.selector);
        coreGovernor.queueImplementation(address(v2b));
    }

    function test_adminPinningRejectsForeignAdmin() public {
        Admin otherAdmin = new Admin(address(0), 0, address(0), 0);
        SwapCoreHarnessV2 foreign = new SwapCoreHarnessV2(address(otherAdmin));
        vm.expectRevert(
            abi.encodeWithSelector(SwapStoreGovernor.AdminMismatch.selector, address(admin), address(otherAdmin))
        );
        coreGovernor.queueImplementation(address(foreign));
    }

    function test_activateRevalidatesCandidate() public {
        SwapCoreHarnessV2 v2 = _deployV2();
        coreGovernor.queueImplementation(address(v2));
        vm.warp(block.timestamp + coreGovernor.IMPLEMENTATION_TIMELOCK());

        // Candidate bricked between queue and activate (code removed).
        vm.etch(address(v2), "");
        vm.expectRevert(SwapStoreGovernor.ImplementationUnhealthy.selector);
        coreGovernor.activateImplementation();

        // Candidate swapped for one bound to a foreign Admin (immutables live in code,
        // so etching foreign bytecode changes admin()).
        Admin otherAdmin = new Admin(address(0), 0, address(0), 0);
        SwapCoreHarnessV2 foreign = new SwapCoreHarnessV2(address(otherAdmin));
        vm.etch(address(v2), address(foreign).code);
        vm.expectRevert(
            abi.encodeWithSelector(SwapStoreGovernor.AdminMismatch.selector, address(admin), address(otherAdmin))
        );
        coreGovernor.activateImplementation();
    }

    function test_upgradeLeversAreOwnerOnly() public {
        SwapCoreHarnessV2 v2 = _deployV2();
        address rando = makeAddr("rando");

        vm.startPrank(rando);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, rando));
        coreGovernor.queueImplementation(address(v2));
        // Cancels are owner-or-guardian; a random address fails the combined gate.
        vm.expectRevert(SwapStoreGovernor.NotOwnerOrGuardian.selector);
        coreGovernor.cancelPendingImplementation();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, rando));
        coreGovernor.activateImplementation();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, rando));
        coreGovernor.queueRenounceUpgradability();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, rando));
        coreGovernor.activateRenounceUpgradability();
        vm.expectRevert(SwapStoreGovernor.NotOwnerOrGuardian.selector);
        coreGovernor.cancelRenounceUpgradability();
        vm.expectRevert(SwapStoreGovernor.NotOwnerOrGuardian.selector);
        coreGovernor.cancelOwnershipTransfer();
        vm.stopPrank();
    }

    function test_storeUpgradeIsGovernorOnly() public {
        SwapCoreHarnessV2 v2 = _deployV2();
        // Even the governance owner cannot bypass the governor.
        vm.expectRevert(SwapStore.NotGovernor.selector);
        store.kairosUpgradeTo(address(v2));
        vm.prank(makeAddr("rando"));
        vm.expectRevert(SwapStore.NotGovernor.selector);
        store.kairosUpgradeTo(address(v2));
    }

    // ────────────────────────────────────────────────────────────────────────
    // Renounce (one-way)
    // ────────────────────────────────────────────────────────────────────────

    function _renounce() internal {
        coreGovernor.queueRenounceUpgradability();
        vm.warp(coreGovernor.pendingRenouncementActivation());
        coreGovernor.activateRenounceUpgradability();
    }

    function test_renounceLifecycle() public {
        uint256 eta = block.timestamp + coreGovernor.IMPLEMENTATION_TIMELOCK();
        vm.expectEmit(false, false, false, true, address(coreGovernor));
        emit RenounceUpgradabilityQueued(eta);
        coreGovernor.queueRenounceUpgradability();

        // Cancellable before activation.
        vm.expectEmit(false, false, false, true, address(coreGovernor));
        emit RenounceUpgradabilityCancelled();
        coreGovernor.cancelRenounceUpgradability();
        assertEq(coreGovernor.pendingRenouncementActivation(), 0);

        // Re-queue; timelock enforced.
        coreGovernor.queueRenounceUpgradability();
        vm.expectRevert(
            abi.encodeWithSelector(
                SwapStoreGovernor.TimelockNotElapsed.selector,
                coreGovernor.pendingRenouncementActivation()
            )
        );
        coreGovernor.activateRenounceUpgradability();

        vm.warp(coreGovernor.pendingRenouncementActivation());
        vm.expectEmit(false, false, false, true, address(coreGovernor));
        emit UpgradabilityRenounced();
        coreGovernor.activateRenounceUpgradability();
        assertTrue(coreGovernor.upgradabilityRenounced());
    }

    function test_renouncedBlocksAllUpgradePaths() public {
        _renounce();
        SwapCoreHarnessV2 v2 = _deployV2();

        vm.expectRevert(SwapStoreGovernor.Renounced.selector);
        coreGovernor.queueImplementation(address(v2));
        vm.expectRevert(SwapStoreGovernor.Renounced.selector);
        coreGovernor.activateImplementation();
        vm.expectRevert(SwapStoreGovernor.Renounced.selector);
        coreGovernor.cancelPendingImplementation();
        vm.expectRevert(SwapStoreGovernor.AlreadyRenounced.selector);
        coreGovernor.queueRenounceUpgradability();
        vm.expectRevert(SwapStoreGovernor.AlreadyRenounced.selector);
        coreGovernor.activateRenounceUpgradability();
        vm.expectRevert(SwapStoreGovernor.AlreadyRenounced.selector);
        coreGovernor.cancelRenounceUpgradability();

        // Pointer provably frozen: the store's only authority refuses forever.
        assertEq(store.kairosImplementation(), implV1);
        vm.expectRevert(SwapStore.NotGovernor.selector);
        store.kairosUpgradeTo(address(v2));
    }

    function test_renounceStrandsPendingImplementation() public {
        SwapCoreHarnessV2 v2 = _deployV2();
        coreGovernor.queueImplementation(address(v2));
        coreGovernor.queueRenounceUpgradability();
        vm.warp(block.timestamp + coreGovernor.IMPLEMENTATION_TIMELOCK());

        vm.expectEmit(true, false, false, true, address(coreGovernor));
        emit ImplementationCancelled(address(v2));
        vm.expectEmit(false, false, false, true, address(coreGovernor));
        emit UpgradabilityRenounced();
        coreGovernor.activateRenounceUpgradability();

        assertEq(coreGovernor.pendingImplementation(), address(0));
        assertEq(coreGovernor.pendingImplementationActivation(), 0);
        assertEq(store.kairosImplementation(), implV1);
        // A stranded (never-activated) change does not tick the generation.
        assertEq(coreGovernor.implementationGeneration(), 1);
    }

    // ────────────────────────────────────────────────────────────────────────
    // Storage + funds persistence across an upgrade (the money test)
    // ────────────────────────────────────────────────────────────────────────

    function test_stateAndFundsSurviveUpgrade() public {
        // Open real positions on impl v1.
        _supplyCollateral(lp1, fixedMarketId, 100_000e6);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 500_000e6);

        uint256 storeBalance = token.balanceOf(address(swapCore));
        (uint256 shares, uint256 totalCollateral, uint256 lockedCollateral) = _getPoolMetrics(fixedMarketId);
        (uint256 collateralBalance, uint256 notionalAmount, uint256 poolBacking, bool settled) = _getSwapState(swapId);
        uint256 lpShares = swapCore.getLpShares(fixedMarketId, lp1);
        Types.Bucket memory bucketBefore = _bucketAt(fixedMarketId, _entryBucketId(swapId));
        assertGt(storeBalance, 0);
        assertGt(lockedCollateral, 0);
        assertFalse(settled);

        // Upgrade (3-day timelock elapses while the swap is mid-term/expired — markets never quiesce).
        SwapCoreHarnessV2 v2 = _deployV2();
        _queueAndActivate(address(v2));
        assertEq(SwapCoreHarnessV2(address(swapCore)).implVersion(), 2);

        // Every recorded value survives byte-identically at the store address.
        assertEq(token.balanceOf(address(swapCore)), storeBalance);
        (uint256 shares2, uint256 totalCollateral2, uint256 lockedCollateral2) = _getPoolMetrics(fixedMarketId);
        assertEq(shares2, shares);
        assertEq(totalCollateral2, totalCollateral);
        assertEq(lockedCollateral2, lockedCollateral);
        (uint256 collateralBalance2, uint256 notionalAmount2, uint256 poolBacking2, bool settled2) = _getSwapState(
            swapId
        );
        assertEq(collateralBalance2, collateralBalance);
        assertEq(notionalAmount2, notionalAmount);
        assertEq(poolBacking2, poolBacking);
        assertFalse(settled2);
        assertEq(swapCore.getLpShares(fixedMarketId, lp1), lpShares);
        Types.Bucket memory bucketAfter = _bucketAt(fixedMarketId, _entryBucketId(swapId));
        assertEq(keccak256(abi.encode(bucketAfter)), keccak256(abi.encode(bucketBefore)));

        // The position opened on v1 settles correctly on v2.
        uint256 buyerBefore = token.balanceOf(buyer1);
        _settleSwap(swapId);
        (, , , bool settledFinal) = _getSwapState(swapId);
        assertTrue(settledFinal);
        uint256 payout = swapCore.settlementPayouts(swapId);
        assertEq(token.balanceOf(buyer1), buyerBefore + payout);
    }

    /// @dev Bucket id of a swap's entry bucket on the BaseTest default market
    ///      (`(entryTimestamp / bucketInterval) % numBuckets`, see SwapCore.buySwap docs).
    function _entryBucketId(bytes32 swapId) internal view returns (uint256) {
        // swapPositions tuple position 8 = entryTimestamp (see BaseTest._getSwapState map).
        (, , , , , , , , uint256 entryTimestamp, , , , , ) = swapCore.swapPositions(swapId);
        return (entryTimestamp / DEFAULT_BUCKET_INTERVAL) % DEFAULT_NUM_BUCKETS;
    }

    // ────────────────────────────────────────────────────────────────────────
    // Differential: monolithic SwapCore vs store-fronted SwapCore
    // ────────────────────────────────────────────────────────────────────────

    function test_differentialLifecycleMatchesMonolith() public {
        // Fresh, identical stacks: one bare logic contract used directly, one behind a store.
        Admin monoAdmin = new Admin(address(0), 0, address(0), 0);
        SwapCoreHarness mono = new SwapCoreHarness(address(monoAdmin));
        Admin storeAdmin = new Admin(address(0), 0, address(0), 0);
        SwapCoreHarness fronted = deployCoreHarness(address(storeAdmin));

        TestERC20 tokenA = new TestERC20("Mono USDC", "mUSDC", 6);
        TestERC20 tokenB = new TestERC20("Store USDC", "sUSDC", 6);

        bytes32 monoMarket = _createDefaultMarket(mono, address(tokenA));
        bytes32 storeMarket = _createDefaultMarket(fronted, address(tokenB));

        address lp = makeAddr("diff-lp");
        address buyer = makeAddr("diff-buyer");

        _fundAndSupply(mono, tokenA, monoMarket, lp, 100_000e6);
        _fundAndSupply(fronted, tokenB, storeMarket, lp, 100_000e6);

        bytes32 monoSwap = _fundAndBuy(mono, tokenA, monoMarket, buyer, 500_000e6);
        bytes32 storeSwap = _fundAndBuy(fronted, tokenB, storeMarket, buyer, 500_000e6);

        vm.warp(block.timestamp + DEFAULT_SWAP_TERM + 1);

        bytes32[] memory ids = new bytes32[](1);
        ids[0] = monoSwap;
        mono.makePayment(ids);
        ids[0] = storeSwap;
        fronted.makePayment(ids);

        // Identical outcomes: payouts, buyer balances, pool metrics, custody balances.
        assertEq(fronted.settlementPayouts(storeSwap), mono.settlementPayouts(monoSwap));
        assertEq(tokenB.balanceOf(buyer), tokenA.balanceOf(buyer));
        (uint256 s1, uint256 t1, uint256 l1) = mono.getPoolMetrics(monoMarket);
        (uint256 s2, uint256 t2, uint256 l2) = fronted.getPoolMetrics(storeMarket);
        assertEq(s2, s1);
        assertEq(t2, t1);
        assertEq(l2, l1);
        assertEq(tokenB.balanceOf(address(fronted)), tokenA.balanceOf(address(mono)));
    }

    function _createDefaultMarket(SwapCore core, address tok) internal returns (bytes32 fixedId) {
        (fixedId, ) = core.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle),
            address(floatingBaseSwapRateOracle),
            tok,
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
            address(0),
            0,
            type(uint256).max
        );
    }

    function _fundAndSupply(SwapCore core, TestERC20 tok, bytes32 marketId, address lp, uint256 amount) internal {
        tok.mint(lp, amount);
        vm.startPrank(lp);
        tok.approve(address(core), amount);
        core.supplyCollateral(marketId, amount, lp, 0);
        vm.stopPrank();
    }

    function _fundAndBuy(
        SwapCore core,
        TestERC20 tok,
        bytes32 marketId,
        address buyer,
        uint256 notional
    ) internal returns (bytes32 swapId) {
        tok.mint(buyer, notional);
        vm.startPrank(buyer);
        tok.approve(address(core), notional);
        swapId = core.buySwap(marketId, notional, buyer, type(int256).max, 0, type(uint256).max);
        vm.stopPrank();
    }

    // ────────────────────────────────────────────────────────────────────────
    // Selector-collision + storage-purity guards
    // ────────────────────────────────────────────────────────────────────────

    /// @notice The store's own external functions shadow their selectors for ALL callers.
    ///         Assert none of them collides with any function on the logic ABI — current
    ///         SwapCore, the test harnesses, and (by construction of this test reading
    ///         freshly-built artifacts) any future version compiled into this repo.
    function test_storeSelectorsDoNotShadowCoreAbi() public view {
        bytes4[3] memory storeSelectors = [
            SwapStore.kairosUpgradeTo.selector,
            SwapStore.kairosImplementation.selector,
            bytes4(keccak256("KAIROS_GOVERNOR()"))
        ];
        string[3] memory artifacts = [
            "out/SwapCore.sol/SwapCore.json",
            "out/SwapCoreHarness.sol/SwapCoreHarness.json",
            "out/SwapStore.t.sol/SwapCoreHarnessV2.json"
        ];
        for (uint256 a = 0; a < artifacts.length; a++) {
            string memory json = vm.readFile(artifacts[a]);
            string[] memory sigs = vm.parseJsonKeys(json, ".methodIdentifiers");
            for (uint256 i = 0; i < sigs.length; i++) {
                bytes4 coreSelector = bytes4(keccak256(bytes(sigs[i])));
                for (uint256 j = 0; j < storeSelectors.length; j++) {
                    assertTrue(
                        coreSelector != storeSelectors[j],
                        string.concat("store selector shadows core function: ", sigs[i])
                    );
                }
            }
        }
    }

    /// @notice The store must never declare ordinary storage: after a full lifecycle its
    ///         low slots contain only SwapCore-semantic values and the ERC1967 slot still
    ///         holds the implementation.
    function test_storeStoragePurity() public {
        _supplyCollateral(lp1, fixedMarketId, 100_000e6);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 500_000e6);
        vm.warp(block.timestamp + DEFAULT_SWAP_TERM + 1);
        _settleSwap(swapId);

        // Slot 0 = ReentrancyGuard._status, at rest either 0 (never entered) or 1 (NOT_ENTERED).
        uint256 status = uint256(vm.load(address(store), bytes32(uint256(0))));
        assertTrue(status <= 1, "slot0 not a valid _status");
        assertFalse(swapCore.isLocked());

        // Slot 3 = allMarketIds length (after _status / isAuthorized / markets).
        uint256 marketCount = uint256(vm.load(address(store), bytes32(uint256(3))));
        assertEq(marketCount, swapCore.getAllMarketIds().length);

        // ERC1967 slot still holds the implementation.
        assertEq(address(uint160(uint256(vm.load(address(store), ERC1967_IMPL_SLOT)))), implV1);
    }

    // ────────────────────────────────────────────────────────────────────────
    // Proxy edge semantics
    // ────────────────────────────────────────────────────────────────────────

    function test_plainEthSendReverts() public {
        vm.deal(address(this), 1 ether);
        (bool ok, ) = address(swapCore).call{ value: 1 ether }("");
        assertFalse(ok, "plain ETH send must revert (no receive())");
        assertEq(address(swapCore).balance, 0);
    }

    function test_firstGuardedCallFromVirginStore() public {
        // A brand-new store has _status = 0 (never initialized). The first nonReentrant
        // entrypoint (createMarket in the deploy flow) must behave exactly like NOT_ENTERED.
        Admin freshAdmin = new Admin(address(0), 0, address(0), 0);
        SwapCoreHarness fresh = deployCoreHarness(address(freshAdmin));
        assertEq(uint256(vm.load(address(coreGovernor.store()), bytes32(uint256(0)))), 0);
        assertFalse(fresh.isLocked());
        _createDefaultMarket(fresh, address(new TestERC20("Fresh", "FRSH", 6)));
    }

    function test_reentrancyGuardThroughStore() public {
        // Market whose token re-enters supplyCollateral mid-transferFrom.
        ReentrantProbeToken probe = new ReentrantProbeToken();
        bytes32 probeMarket = _createDefaultMarket(swapCore, address(probe));

        address lp = makeAddr("probe-lp");
        probe.mint(lp, 10_000e6);
        vm.prank(lp);
        probe.approve(address(swapCore), type(uint256).max);

        probe.arm(swapCore, probeMarket);
        vm.prank(lp);
        swapCore.supplyCollateral(probeMarket, 10_000e6, lp, 0);

        // Mid-call the guard was held at the store address...
        assertTrue(probe.sawLockedDuringCall(), "isLocked() false during guarded call");
        // ...and the reentrant attempt was rejected by the guard.
        assertFalse(probe.innerCallSucceeded(), "reentrant call must not succeed");
        assertEq(bytes4(probe.innerRevertData()), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        // Guard released after the call.
        assertFalse(swapCore.isLocked());
    }

    // ────────────────────────────────────────────────────────────────────────
    // Governor ownership (Admin.sol 7-day timelock pattern)
    // ────────────────────────────────────────────────────────────────────────

    function test_ownershipTransferTimelock() public {
        address newOwner = makeAddr("new-owner");
        uint256 eta = block.timestamp + coreGovernor.OWNERSHIP_TIMELOCK();

        vm.expectEmit(true, false, false, true, address(coreGovernor));
        emit OwnershipTransferQueued(newOwner, eta);
        coreGovernor.transferOwnership(newOwner);

        // Accept blocked until the 7-day timelock elapses.
        vm.prank(newOwner);
        vm.expectRevert(abi.encodeWithSelector(SwapStoreGovernor.TimelockNotElapsed.selector, eta));
        coreGovernor.acceptOwnership();

        vm.warp(eta);
        vm.prank(newOwner);
        coreGovernor.acceptOwnership();
        assertEq(coreGovernor.owner(), newOwner);
        assertEq(coreGovernor.pendingOwnerActivationTime(), 0);
    }

    function test_ownershipTransferCancel() public {
        address newOwner = makeAddr("new-owner");
        coreGovernor.transferOwnership(newOwner);
        vm.expectEmit(false, false, false, true, address(coreGovernor));
        emit OwnershipTransferCancelled();
        coreGovernor.cancelOwnershipTransfer();
        assertEq(coreGovernor.pendingOwnerActivationTime(), 0);
        // Stale accept path is dead.
        vm.warp(block.timestamp + coreGovernor.OWNERSHIP_TIMELOCK());
        vm.prank(newOwner);
        vm.expectRevert(SwapStoreGovernor.NoPendingTransfer.selector);
        coreGovernor.acceptOwnership();
    }

    function test_acceptWithoutPendingReverts() public {
        vm.expectRevert(SwapStoreGovernor.NoPendingTransfer.selector);
        coreGovernor.acceptOwnership();
    }

    function test_renounceOwnershipDisabled() public {
        vm.expectRevert(SwapStoreGovernor.RenounceOwnershipDisabled.selector);
        coreGovernor.renounceOwnership();
    }

    function test_transferOwnershipToZeroReverts() public {
        vm.expectRevert(SwapStoreGovernor.ZeroAddress.selector);
        coreGovernor.transferOwnership(address(0));
    }

    // ────────────────────────────────────────────────────────────────────────
    // Activation windows (eta + 14 days, then stale — cancel and re-queue)
    // ────────────────────────────────────────────────────────────────────────

    function test_activationWindowBoundary() public {
        SwapCoreHarnessV2 v2 = _deployV2();
        coreGovernor.queueImplementation(address(v2));
        uint256 eta = coreGovernor.pendingImplementationActivation();
        // Valid at the exact window end.
        vm.warp(eta + coreGovernor.ACTIVATION_WINDOW());
        coreGovernor.activateImplementation();
        assertEq(store.kairosImplementation(), address(v2));
    }

    function test_staleImplementationMustBeRequeued() public {
        SwapCoreHarnessV2 v2 = _deployV2();
        coreGovernor.queueImplementation(address(v2));
        uint256 eta = coreGovernor.pendingImplementationActivation();
        uint256 windowEnd = eta + coreGovernor.ACTIVATION_WINDOW();
        vm.warp(windowEnd + 1);

        // Stale: activation refused...
        vm.expectRevert(abi.encodeWithSelector(SwapStoreGovernor.ActivationWindowExpired.selector, windowEnd));
        coreGovernor.activateImplementation();
        // ...and the stale queue still occupies the slot until cancelled.
        SwapCoreHarnessV2 v2b = _deployV2();
        vm.expectRevert(SwapStoreGovernor.ChangeAlreadyPending.selector);
        coreGovernor.queueImplementation(address(v2b));

        // Cancel → re-queue → activate restarts the public clock and works.
        coreGovernor.cancelPendingImplementation();
        coreGovernor.queueImplementation(address(v2b));
        vm.warp(coreGovernor.pendingImplementationActivation());
        coreGovernor.activateImplementation();
        assertEq(store.kairosImplementation(), address(v2b));
    }

    function test_staleRenouncementMustBeRequeued() public {
        coreGovernor.queueRenounceUpgradability();
        uint256 eta = coreGovernor.pendingRenouncementActivation();
        uint256 windowEnd = eta + coreGovernor.ACTIVATION_WINDOW();
        vm.warp(windowEnd + 1);
        vm.expectRevert(abi.encodeWithSelector(SwapStoreGovernor.ActivationWindowExpired.selector, windowEnd));
        coreGovernor.activateRenounceUpgradability();
        assertFalse(coreGovernor.upgradabilityRenounced());

        coreGovernor.cancelRenounceUpgradability();
        coreGovernor.queueRenounceUpgradability();
        vm.warp(coreGovernor.pendingRenouncementActivation());
        coreGovernor.activateRenounceUpgradability();
        assertTrue(coreGovernor.upgradabilityRenounced());
    }

    function test_staleOwnershipTransferCannotBeAccepted() public {
        address newOwner = makeAddr("late-owner");
        coreGovernor.transferOwnership(newOwner);
        uint256 eta = coreGovernor.pendingOwnerActivationTime();
        uint256 windowEnd = eta + coreGovernor.ACTIVATION_WINDOW();
        vm.warp(windowEnd + 1);
        vm.prank(newOwner);
        vm.expectRevert(abi.encodeWithSelector(SwapStoreGovernor.ActivationWindowExpired.selector, windowEnd));
        coreGovernor.acceptOwnership();
        assertEq(coreGovernor.owner(), address(this));
    }

    // ────────────────────────────────────────────────────────────────────────
    // Guardian veto (cancel-only, self-transferable, retired on renounce)
    // ────────────────────────────────────────────────────────────────────────

    address internal g = makeAddr("guardian");

    /// @dev Governor whose guardian is a DISTINCT key from the owner (the test contract),
    ///      so guardian-only and owner-only gates are actually distinguishable.
    function _deployGuardedGovernor() internal returns (SwapStoreGovernor gov) {
        Admin freshAdmin = new Admin(address(0), 0, address(0), 0);
        gov = new SwapStoreGovernor(address(new SwapCoreHarness(address(freshAdmin))), address(this), g);
    }

    function test_constructorRejectsZeroGuardian() public {
        Admin freshAdmin = new Admin(address(0), 0, address(0), 0);
        address impl = address(new SwapCoreHarness(address(freshAdmin)));
        vm.expectRevert(SwapStoreGovernor.ZeroAddress.selector);
        new SwapStoreGovernor(impl, address(this), address(0));
    }

    function test_guardianCancelsPendingImplementation() public {
        SwapStoreGovernor gov = _deployGuardedGovernor();
        SwapCoreHarnessV2 v2 = new SwapCoreHarnessV2(address(SwapCore(address(gov.store())).admin()));
        gov.queueImplementation(address(v2));

        vm.prank(g);
        vm.expectEmit(true, false, false, true, address(gov));
        emit ImplementationCancelled(address(v2));
        gov.cancelPendingImplementation();
        assertEq(gov.pendingImplementation(), address(0));
        assertEq(gov.pendingImplementationActivation(), 0);
    }

    function test_guardianCancelsRenouncement() public {
        SwapStoreGovernor gov = _deployGuardedGovernor();
        gov.queueRenounceUpgradability();
        vm.prank(g);
        vm.expectEmit(false, false, false, true, address(gov));
        emit RenounceUpgradabilityCancelled();
        gov.cancelRenounceUpgradability();
        assertEq(gov.pendingRenouncementActivation(), 0);
    }

    function test_guardianCancelsOwnershipTransfer() public {
        SwapStoreGovernor gov = _deployGuardedGovernor();
        address newOwner = makeAddr("queued-owner");
        gov.transferOwnership(newOwner);
        uint256 eta = gov.pendingOwnerActivationTime();

        vm.prank(g);
        vm.expectEmit(false, false, false, true, address(gov));
        emit OwnershipTransferCancelled();
        gov.cancelOwnershipTransfer();
        assertEq(gov.pendingOwnerActivationTime(), 0);

        // The stale Ownable2Step pendingOwner is inert: acceptance is gated on the
        // zeroed activation time before Ownable2Step is ever reached.
        vm.warp(eta);
        vm.prank(newOwner);
        vm.expectRevert(SwapStoreGovernor.NoPendingTransfer.selector);
        gov.acceptOwnership();
        assertEq(gov.owner(), address(this));
    }

    function test_guardianCannotQueueActivateOrRenounce() public {
        SwapStoreGovernor gov = _deployGuardedGovernor();
        SwapCoreHarnessV2 v2 = new SwapCoreHarnessV2(address(SwapCore(address(gov.store())).admin()));

        vm.startPrank(g);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, g));
        gov.queueImplementation(address(v2));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, g));
        gov.activateImplementation();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, g));
        gov.queueRenounceUpgradability();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, g));
        gov.activateRenounceUpgradability();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, g));
        gov.transferOwnership(g);
        vm.stopPrank();
    }

    function test_transferGuardian() public {
        SwapStoreGovernor gov = _deployGuardedGovernor();
        address g2 = makeAddr("guardian-2");

        // Owner is not the guardian here and cannot touch the role.
        vm.expectRevert(SwapStoreGovernor.NotGuardian.selector);
        gov.transferGuardian(g2);

        vm.prank(g);
        vm.expectRevert(SwapStoreGovernor.ZeroAddress.selector);
        gov.transferGuardian(address(0));

        vm.prank(g);
        vm.expectEmit(true, true, false, true, address(gov));
        emit GuardianTransferred(g, g2);
        gov.transferGuardian(g2);
        assertEq(gov.guardian(), g2);

        // Old guardian lost the veto; new guardian holds it.
        gov.queueRenounceUpgradability();
        vm.prank(g);
        vm.expectRevert(SwapStoreGovernor.NotOwnerOrGuardian.selector);
        gov.cancelRenounceUpgradability();
        vm.prank(g2);
        gov.cancelRenounceUpgradability();
    }

    function test_guardianRetiredOnRenounce() public {
        SwapStoreGovernor gov = _deployGuardedGovernor();
        gov.queueRenounceUpgradability();
        vm.warp(gov.pendingRenouncementActivation());
        vm.expectEmit(false, false, false, true, address(gov));
        emit GuardianRetired();
        gov.activateRenounceUpgradability();

        assertEq(gov.guardian(), address(0));
        // The ex-guardian holds nothing: no role transfer, no cancels.
        vm.prank(g);
        vm.expectRevert(SwapStoreGovernor.NotGuardian.selector);
        gov.transferGuardian(g);
        vm.prank(g);
        vm.expectRevert(SwapStoreGovernor.NotOwnerOrGuardian.selector);
        gov.cancelOwnershipTransfer();
    }
}
