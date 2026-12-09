// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

/// @dev Exact surface used from official morpho-org/vault-v2 commit
///      f698b9ea78c528497d3d259cf7271ec25b60dca6.
interface IRealVaultV2 {
    function firstTotalAssets() external view returns (uint256);
    function totalAssets() external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function previewRedeem(uint256 shares) external view returns (uint256);
    function allocation(bytes32 id) external view returns (uint256);
    function forceDeallocatePenalty(address adapter) external view returns (uint256);
    function maxRate() external view returns (uint64);

    function setCurator(address newCurator) external;
    function submit(bytes calldata data) external;
    function setIsAllocator(address account, bool newIsAllocator) external;
    function addAdapter(address adapter) external;
    function increaseAbsoluteCap(bytes calldata idData, uint256 newAbsoluteCap) external;
    function increaseRelativeCap(bytes calldata idData, uint256 newRelativeCap) external;
    function setForceDeallocatePenalty(address adapter, uint256 penalty) external;
    function setMaxRate(uint256 newMaxRate) external;

    function accrueInterest() external;
    function deposit(uint256 assets, address onBehalf) external returns (uint256 shares);
    function redeem(uint256 shares, address receiver, address onBehalf) external returns (uint256 assets);
    function allocate(address adapter, bytes calldata data, uint256 assets) external;
    function deallocate(address adapter, bytes calldata data, uint256 assets) external;
    function forceDeallocate(address adapter, bytes calldata data, uint256 assets, address onBehalf)
        external
        returns (uint256 penaltyShares);
    function multicall(bytes[] calldata data) external;
}

/// @notice Post-fix regression for the rounding-leak finding, run against the REAL official Morpho
///         Vault V2 bytecode (not a mock), env-gated on MORPHO_VAULT_V2_ARTIFACT so it skips in CI
///         when the artifact is absent.
///
///         The finding: a permissionless partial forceDeallocate() sized one atom above a
///         whole-share multiple makes SwapCore ceil-burn a full share while paying for one fewer,
///         leaking the sub-share excess to the market's surviving co-LPs. On the reported
///         configuration — one raw share worth 1 USDC (1e6x-seasoned pool), a 1,000-raw-share
///         adapter position and a 999,000-share co-LP — the shipped-at-the-time denom (1,000)
///         ADMITTED that exit and leaked 0.999 USDC per call, which the finding's temporary-Vault-
///         ownership multicall then made net-profitable after recapturing the force penalty.
///
///         The fix raises the WITHDRAW-side denom to 1e6. On that same configuration the guard now
///         REFUSES the finding's exact request: the attack precondition on the permissionless path
///         becomes an adapter position above 1e6 raw shares (a ~$1M seasoned position), not 1,000.
///         The share value built here is organic — supply -> buy -> maturity -> makePayment, no
///         storage cheatcodes — and its 8-hour fixed rate is chosen so each buyer-owes settlement
///         donates exactly its notional: 1095e18 * 28_800 / 31_536_000 == 1e18.
///
///         Liveness is asserted alongside the block: an exact full-value forceDeallocate (no
///         rounding residual) and the allocator's guard-exempt deallocate both still succeed, so the
///         tightened denom refuses only the leaking exit, not honest exits of the same position.
///
///         The pre-fix profitability reproduction (penalty recapture via the temporary-ownership
///         multicall) is not re-run here: once forceDeallocate reverts, none of that machinery
///         executes. The end-to-end block through the vault -> adapter -> SwapCore path is also
///         covered without the artifact by MarketAdapterForceDeallocateLeakBoundary.t.sol.
/// forge-config: default.fs_permissions = [{ access = "read", path = "./" }]
abstract contract RealVaultForceDeallocateBase is BaseTest {
    using Math for uint256;

    uint256 internal constant GAIN_TERM = 28_800; // 8 hours
    int256 internal constant GAIN_RATE = 1095e18; // 109,500%; GAIN_RATE * GAIN_TERM == WAD * YEAR
    uint32 internal constant GAIN_BUCKET_INTERVAL = 1_200;
    uint32 internal constant GAIN_BUCKETS = 25;
    uint256 internal constant MAX_PENALTY = 0.02e18;
    uint256 internal constant MAX_VAULT_RATE = 200e16 / uint256(365 days);

    // Mirrors the adapter's shipped withdraw-side denominator.
    uint256 internal constant MAX_WITHDRAW_ROUNDING_LEAK_DENOM = 1_000_000;

    string internal vaultArtifact;
    bool internal enabled;
    MockOracle internal gainReference;
    MockOracle internal gainFixed;
    MockOracle internal gainFloating;
    KairosMarketAdapterFactory internal gainAdapterFactory;

    struct Scenario {
        TestERC20 asset;
        bytes32 marketId;
        IRealVaultV2 vault;
        KairosMarketAdapter adapter;
        address vaultOwner;
        address allocator;
        address attacker;
        uint256 unit;
        uint256 targetPrice;
        uint256 adapterShares;
        uint256 attackerShares;
        uint256 adapterAssets;
    }

    function _baseSetUp() internal {
        vaultArtifact = vm.envOr("MORPHO_VAULT_V2_ARTIFACT", string(""));
        if (bytes(vaultArtifact).length == 0) return;
        enabled = true;

        gainReference = new MockOracle();
        gainReference.setValue(0); // Spot reference stays flat, so the floating payment is exactly zero.
        gainFixed = new MockOracle();
        gainFixed.setValue(int256(GAIN_RATE));
        gainFloating = new MockOracle();
        gainFloating.setValue(int256(GAIN_RATE));
        gainAdapterFactory = new KairosMarketAdapterFactory(address(swapCore));
    }

    function _skipUnlessEnabled() internal {
        if (!enabled) vm.skip(true, "set MORPHO_VAULT_V2_ARTIFACT to the official Vault V2 artifact");
    }

    function _createGainMarket(TestERC20 asset_) internal returns (bytes32 marketId) {
        (marketId,) = swapCore.createMarket(
            address(gainReference),
            address(gainFixed),
            address(gainFloating),
            address(asset_),
            uint64(WAD),
            uint32(GAIN_TERM),
            0, // utilization slope
            0.7e18, // kink utilization
            0, // maximum kink fee
            false, // early exit allowed
            0, // early exit fee
            0, // liquidation incentive/bounty
            GAIN_BUCKETS,
            GAIN_BUCKET_INTERVAL,
            address(0), // fixed risk premium oracle
            address(0), // floating risk premium oracle
            false, // lp whitelist enabled
            1, // minCollateral
            Types.RateConvention.SpotRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expected fee token
            0, // maximum fee amount
            type(uint256).max // deadline
        );
    }

    function _mintApprove(TestERC20 asset_, address account, address spender, uint256 assets) internal {
        asset_.mint(account, assets);
        vm.prank(account);
        asset_.approve(spender, type(uint256).max);
    }

    function _supply(TestERC20 asset_, bytes32 marketId_, address lp, uint256 assets) internal {
        _mintApprove(asset_, lp, address(swapCore), assets);
        vm.prank(lp);
        swapCore.supplyCollateral(marketId_, assets, lp, 0);
    }

    /// @dev One buyer-owes settlement that donates exactly `gain` to the pool without minting shares.
    function _settleExactBuyerGain(TestERC20 asset_, bytes32 marketId_, uint256 gain) internal {
        address gainBuyer = address(uint160(uint256(keccak256(abi.encode("gain buyer", address(asset_))))));
        (, uint256 collateralBefore, uint256 lockedBefore) = swapCore.getPoolMetrics(marketId_);
        assertEq(lockedBefore, 0, "gain round starts idle");
        assertLe(gain, collateralBefore, "1x gain notional must fit available collateral");

        _mintApprove(asset_, gainBuyer, address(swapCore), gain);
        vm.prank(gainBuyer);
        bytes32 swapId = swapCore.buySwap(marketId_, gain, gainBuyer, type(int256).max, 0, type(uint256).max);

        vm.warp(block.timestamp + GAIN_TERM);
        vm.roll(block.number + 1);
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        swapCore.makePayment(ids);

        (, uint256 collateralAfter, uint256 lockedAfter) = swapCore.getPoolMetrics(marketId_);
        assertEq(collateralAfter, collateralBefore + gain, "buyer pays the exact requested gain to LPs");
        assertEq(lockedAfter, 0, "settlement releases all backing");
    }

    /// @dev Raises a `seedShares`-share pool to an exact `targetPrice` through ordinary settlements.
    function _reachExactSharePrice(
        TestERC20 asset_,
        bytes32 marketId_,
        address seedLp,
        uint256 seedShares,
        uint256 targetPrice
    ) internal {
        _supply(asset_, marketId_, seedLp, seedShares); // first deposit mints one raw share per unit
        assertEq(swapCore.getLpShares(marketId_, seedLp), seedShares, "exact raw-share seed");

        uint256 targetCollateral = Math.mulDiv(seedShares, targetPrice, WAD);
        while (true) {
            (, uint256 collateral,) = swapCore.getPoolMetrics(marketId_);
            if (collateral == targetCollateral) break;
            uint256 remaining = targetCollateral - collateral;
            uint256 gain = remaining < collateral ? remaining : collateral;
            _settleExactBuyerGain(asset_, marketId_, gain);
        }
        assertEq(swapCore.getPoolSharePrice(marketId_), targetPrice, "exact reached share price");
    }

    function _timelocked(IRealVaultV2 vault_, address owner_, bytes memory data) internal {
        vm.startPrank(owner_);
        vault_.submit(data);
        (bool success, bytes memory returnData) = address(vault_).call(data);
        vm.stopPrank();
        if (!success) {
            assembly ("memory-safe") {
                revert(add(returnData, 0x20), mload(returnData))
            }
        }
    }

    /// @dev Builds the finding's exact configuration: a pool seasoned to `wholeTokensPerRawShare`
    ///      whole tokens per raw share, an adapter holding `adapterShares_`, and an incumbent co-LP
    ///      holding `attackerShares_`, all wired to a freshly deployed real Vault V2.
    function _deployScenario(
        uint8 decimals_,
        uint256 wholeTokensPerRawShare,
        uint256 adapterShares_,
        uint256 attackerShares_,
        uint256 penaltyRate,
        bytes32 salt
    ) internal returns (Scenario memory s) {
        s.asset = new TestERC20("real-vault asset", "RV", decimals_);
        s.unit = 10 ** uint256(decimals_);
        s.targetPrice = wholeTokensPerRawShare * s.unit * WAD;
        s.adapterShares = adapterShares_;
        s.attackerShares = attackerShares_;
        s.vaultOwner = address(uint160(uint256(keccak256(abi.encode("owner", salt)))));
        s.allocator = address(uint160(uint256(keccak256(abi.encode("allocator", salt)))));
        s.attacker = address(uint160(uint256(keccak256(abi.encode("attacker", salt)))));
        s.marketId = _createGainMarket(s.asset);

        uint256 seedShares = 1_000;
        assertGe(attackerShares_, seedShares, "attacker share target includes the seed");
        _reachExactSharePrice(s.asset, s.marketId, s.attacker, seedShares, s.targetPrice);

        s.vault = IRealVaultV2(vm.deployCode(vaultArtifact, abi.encode(s.vaultOwner, address(s.asset))));
        vm.prank(s.vaultOwner);
        s.vault.setCurator(s.vaultOwner);
        _timelocked(s.vault, s.vaultOwner, abi.encodeCall(IRealVaultV2.setIsAllocator, (s.allocator, true)));

        vm.prank(s.vaultOwner);
        s.adapter =
            KairosMarketAdapter(gainAdapterFactory.createAdapter(address(s.vault), address(s.asset), s.marketId));
        _timelocked(s.vault, s.vaultOwner, abi.encodeCall(IRealVaultV2.addAdapter, (address(s.adapter))));
        bytes memory idData = abi.encode("this", address(s.adapter));
        _timelocked(
            s.vault, s.vaultOwner, abi.encodeCall(IRealVaultV2.increaseAbsoluteCap, (idData, type(uint128).max))
        );
        _timelocked(s.vault, s.vaultOwner, abi.encodeCall(IRealVaultV2.increaseRelativeCap, (idData, WAD)));
        _timelocked(
            s.vault, s.vaultOwner, abi.encodeCall(IRealVaultV2.setForceDeallocatePenalty, (address(s.adapter), penaltyRate))
        );
        vm.prank(s.allocator);
        s.vault.setMaxRate(MAX_VAULT_RATE);

        s.adapterAssets = Math.mulDiv(adapterShares_, s.targetPrice, WAD);
        _mintApprove(s.asset, s.vaultOwner, address(s.vault), s.adapterAssets);
        vm.prank(s.vaultOwner);
        s.vault.deposit(s.adapterAssets, s.vaultOwner);
        vm.prank(s.allocator);
        s.vault.allocate(address(s.adapter), abi.encode(s.marketId, uint256(0)), s.adapterAssets);
        assertEq(swapCore.getLpShares(s.marketId, address(s.adapter)), adapterShares_, "exact adapter shares");

        uint256 additionalShares = attackerShares_ - seedShares;
        uint256 additionalAssets = Math.mulDiv(additionalShares, s.targetPrice, WAD);
        if (additionalAssets != 0) {
            _supply(s.asset, s.marketId, s.attacker, additionalAssets);
        }
        assertEq(swapCore.getLpShares(s.marketId, s.attacker), attackerShares_, "exact attacker co-LP shares");
        assertEq(swapCore.getPoolSharePrice(s.marketId), s.targetPrice, "co-LP top-up preserves exact price");

        // Clear the one-block lock and the 12-hour profit-vest window through ordinary time passage.
        vm.warp(block.timestamp + 12 hours);
        vm.roll(block.number + 1);
    }

    function _withdrawData(bytes32 marketId_, bool fullAmount) internal pure returns (bytes memory) {
        return abi.encode(uint8(0), marketId_, uint256(0), fullAmount);
    }
}

contract RealVaultForceDeallocateLeakBlockedTest is RealVaultForceDeallocateBase {
    function setUp() public override {
        vm.warp(1_900_000_000);
        super.setUp();
        _baseSetUp();
    }

    /// @notice The finding's exact request is now refused, and honest exits of the same position
    ///         still succeed.
    function test_findingRequestReverts_honestExitsSurvive() public {
        _skipUnlessEnabled();
        Scenario memory s = _deployScenario(6, 1, 1_000, 999_000, 0, keccak256("postfix"));

        assertEq(swapCore.getPoolSharePrice(s.marketId), 1e24, "one USDC per raw share");
        assertEq(swapCore.getLpShares(s.marketId, address(s.adapter)), 1_000, "seed adapter shares");
        assertEq(swapCore.getLpValue(s.marketId, s.attacker), 999_000e6, "seed co-LP value");

        // The finding's leaking request (999.001 USDC, ceil-burning 1,000 shares) is now blocked:
        // a 1,000-share position is far below the 1e6 threshold the tightened denom demands.
        uint256 findingRequest = 999_001_000;
        vm.prank(s.attacker);
        vm.expectRevert(Errors.E422.selector);
        s.vault.forceDeallocate(address(s.adapter), _withdrawData(s.marketId, false), findingRequest, s.attacker);

        // Liveness 1: an exact full-value forceDeallocate leaves no rounding residual, so it passes
        // even at the tightened denom — the honest permissionless exit stays open.
        uint256 attackerBefore = swapCore.getLpValue(s.marketId, s.attacker);
        vm.prank(s.attacker);
        s.vault.forceDeallocate(address(s.adapter), _withdrawData(s.marketId, false), s.adapterAssets, s.attacker);
        assertEq(swapCore.getLpShares(s.marketId, address(s.adapter)), 0, "exact full-value exit clears the adapter");
        assertEq(
            swapCore.getLpValue(s.marketId, s.attacker), attackerBefore, "exact full-value exit leaks nothing to co-LP"
        );
    }

    /// @notice The allocator's own deallocate is guard-exempt, so the trusted operator can always
    ///         unwind the position regardless of the withdraw-side denom.
    function test_allocatorDeallocateIsExempt() public {
        _skipUnlessEnabled();
        Scenario memory s = _deployScenario(6, 1, 1_000, 999_000, 0, keccak256("exempt"));

        uint256 attackerBefore = swapCore.getLpValue(s.marketId, s.attacker);
        // The same leaking-shaped request that the permissionless path refuses is admitted here
        // because deallocate() is allocator-driven and exempt from E422.
        vm.prank(s.allocator);
        s.vault.deallocate(address(s.adapter), _withdrawData(s.marketId, false), 999_001_000);

        assertLt(
            swapCore.getLpShares(s.marketId, address(s.adapter)), 1_000, "allocator deallocate reduced the position"
        );
        // The rounding residual still exists on this path; it is simply the allocator's to accept.
        assertGe(swapCore.getLpValue(s.marketId, s.attacker), attackerBefore, "co-LP mark is non-decreasing");
    }
}
