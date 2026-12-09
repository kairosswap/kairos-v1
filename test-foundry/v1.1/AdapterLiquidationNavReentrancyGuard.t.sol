// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/v1.1/adapters/KairosBuyerAdapter.sol";
import "../../contracts/v1.1/interfaces/morpho/IAdapter.sol";
import "../../contracts/v1.1/interfaces/morpho/IVaultV2.sol";
import "../../contracts/interfaces/Types.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

// ============================================================================
//  H-4 regression: read-only reentrancy of KairosBuyerAdapter.realAssets()
//  during the liquidateSwap settlement window.
//
//  Utils.liquidateSwap (pool-side branch) marks the swap settled, zeroes its
//  collateral fields and mutates pool/bucket state in the EFFECTS phase, then
//  pays the (arbitrary, permissionless) liquidator its bounty via safeTransfer
//  BEFORE the buyer payout leaves SwapCore. With a callback-capable swapToken
//  the liquidator re-enters during that bounty transfer. In that window a
//  tracked, now-settled adapter swap values to escrowedCollateral == 0 (escrow
//  is written only if the buyer transfer fails, which has not run) and its
//  payout has not yet landed in the adapter balance — so realAssets() reads
//  torn-low while the full payout is still inside SwapCore.
//
//  Fix: KairosBuyerAdapter._realAssets() fails closed (revert SwapCoreReentrant)
//  while swapCore.isLocked() — the same defense SwapPositionWrapper already uses.
//  These tests pin: (1) realAssets() reverts inside the window and resolves
//  correctly once the payout lands, (2) the reentrant mint-at-stale-NAV exploit
//  now reverts atomically, and (3) an ordinary liquidation is unaffected.
//
//  Pre-fix, test 1's observer would record realAssets() == 0 with NO revert.
// ============================================================================

/// @notice ERC777-class recipient hook (fires AFTER balances move, opt-in only).
interface ITokensReceivedHook {
    function onTokensReceived(address from, uint256 amount) external;
}

/// @notice ERC20 whose registered recipients get a post-transfer callback (ERC777
///         tokensReceived semantics via OZ v5 `_update`). Plain contracts that never
///         registered (e.g. the adapter) are not called.
contract HookToken is ERC20 {
    mapping(address => bool) public hookEnabled;

    constructor() ERC20("Hook USDC", "hUSDC") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setHook(address who, bool on) external {
        hookEnabled[who] = on;
    }

    function _update(address from, address to, uint256 amount) internal override {
        super._update(from, to, amount);
        if (to != address(0) && hookEnabled[to] && to.code.length > 0) {
            ITokensReceivedHook(to).onTokensReceived(from, amount);
        }
    }
}

/// @notice Minimal VaultV2-style NAV vault: totalAssets = idle balance + live
///         adapter.realAssets(); pro-rata mint/redeem; redemptions pull liquidity
///         back from the adapter (the adapter pre-approves parentVault for this).
contract NavVault is ERC20 {
    using SafeERC20 for IERC20;

    IERC20 public immutable asset;
    IAdapter public adapter;

    constructor(IERC20 _asset) ERC20("NAV Vault Share", "vNAV") {
        asset = _asset;
    }

    function setAdapter(address _adapter) external {
        adapter = IAdapter(_adapter);
    }

    function totalAssets() public view returns (uint256 total) {
        total = asset.balanceOf(address(this));
        if (address(adapter) != address(0)) total += adapter.realAssets();
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        uint256 supply = totalSupply();
        shares = supply == 0 ? assets : Math.mulDiv(assets, supply, totalAssets());
        require(shares > 0, "dust deposit");
        asset.safeTransferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
    }

    function redeem(uint256 shares, address receiver) external returns (uint256 assets) {
        assets = Math.mulDiv(shares, totalAssets(), totalSupply());
        _burn(msg.sender, shares);
        uint256 idle = asset.balanceOf(address(this));
        if (idle < assets) {
            asset.safeTransferFrom(address(adapter), address(this), assets - idle);
        }
        asset.safeTransfer(receiver, assets);
    }

    /// @dev Mirrors VaultV2.allocate: push tokens to the adapter, then call allocate().
    function allocateToAdapter(bytes memory data, uint256 assets) external {
        asset.safeTransfer(address(adapter), assets);
        adapter.allocate(data, assets, IVaultV2.allocate.selector, msg.sender);
    }
}

interface ISwapCoreLiq {
    function liquidateSwap(bytes32 swapId) external;
}

/// @notice Liquidates the adapter's swap and, inside the bounty-transfer callback,
///         either OBSERVES adapter.realAssets() (mode 0, swallows any revert so the
///         liquidation still completes) or ATTACKS by depositing at the torn NAV
///         (mode 1, which now reverts and unwinds the whole liquidation).
contract ReentrantActor is ITokensReceivedHook {
    ISwapCoreLiq public immutable core;
    HookToken public immutable token;
    NavVault public immutable vault;
    IAdapter public immutable adapter;

    uint8 public mode; // 0 = observe, 1 = deposit-attack
    bool public armed;
    uint256 public depositSize;

    // Observation output (mode 0)
    bool public sawRevert;
    bytes4 public revertSelector;
    uint256 public observed;

    constructor(address _core, address _token, address _vault, address _adapter) {
        core = ISwapCoreLiq(_core);
        token = HookToken(_token);
        vault = NavVault(_vault);
        adapter = IAdapter(_adapter);
    }

    function liquidate(bytes32 swapId, uint8 _mode, uint256 _depositSize) external {
        mode = _mode;
        depositSize = _depositSize;
        if (_mode == 1) token.approve(address(vault), type(uint256).max);
        armed = true;
        core.liquidateSwap(swapId);
        armed = false;
    }

    function onTokensReceived(address, uint256) external override {
        if (!armed) return;
        armed = false; // one-shot: only the bounty-transfer window is the attack surface
        if (mode == 0) {
            // Torn-read probe: does NOT propagate, so the liquidation completes.
            try adapter.realAssets() returns (uint256 v) {
                observed = v;
                sawRevert = false;
            } catch (bytes memory reason) {
                sawRevert = true;
                revertSelector = reason.length >= 4 ? bytes4(reason) : bytes4(0);
            }
        } else {
            // Exploit: mint shares while NAV reads torn-low. Post-fix this reverts.
            vault.deposit(depositSize, address(this));
        }
    }

    function finish() external returns (uint256 assetsOut) {
        uint256 sh = vault.balanceOf(address(this));
        if (sh > 0) assetsOut = vault.redeem(sh, address(this));
    }
}

contract AdapterLiquidationNavReentrancyGuardTest is BaseTest {
    HookToken internal htok;
    NavVault internal vault;
    KairosBuyerAdapter internal adapter;

    bytes32 internal hookFixedMarketId;

    uint256 internal constant LP_SUPPLY = 5_000_000e6;
    uint256 internal constant HONEST_DEPOSIT = 3_000e6;
    uint256 internal constant NOTIONAL = 10_000_000e6;
    uint256 internal constant ATTACK_DEPOSIT = 200_000e6;

    function setUp() public override {
        super.setUp();

        // ERC777-class swap token and a market pair over it (default oracles — not an
        // oracle finding). Same argument layout as BaseTest's default market.
        htok = new HookToken();
        (hookFixedMarketId, ) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle),
            address(floatingBaseSwapRateOracle),
            address(htok),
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

        // LP backs the fixed market.
        htok.mint(lp1, LP_SUPPLY);
        vm.prank(lp1);
        htok.approve(address(swapCore), LP_SUPPLY);
        vm.prank(lp1);
        swapCore.supplyCollateral(hookFixedMarketId, LP_SUPPLY, lp1, 0);

        // Age the seeded liquidity past the utilization-fee EMA window so swaps
        // price it as seasoned incumbent liquidity.
        _advanceTime(1 hours + 1);
        vm.roll(block.number + 1);

        // Vault + real KairosBuyerAdapter scoped to the hook-token fixed market.
        vault = new NavVault(IERC20(address(htok)));
        adapter = new KairosBuyerAdapter(address(vault), address(swapCore), address(htok), 50, hookFixedMarketId);
        vault.setAdapter(address(adapter));
    }

    // ── Helpers ─────────────────────────────────────────────────────────────

    /// @notice Seed the vault and buy a swap through the adapter so it is tracked.
    function _openTrackedSwap() internal returns (bytes32 swapId) {
        htok.mint(address(this), HONEST_DEPOSIT);
        IERC20(address(htok)).approve(address(vault), HONEST_DEPOSIT);
        vault.deposit(HONEST_DEPOSIT, address(this));

        bytes memory allocData = abi.encode(
            uint8(1), // ACTION_BUY_SWAP
            hookFixedMarketId,
            NOTIONAL,
            type(int256).max, // rateBound: skip
            uint256(0), // maxMarkup: skip
            type(uint256).max // maxTotalIn: skip
        );
        vault.allocateToAdapter(allocData, IERC20(address(htok)).balanceOf(address(vault)));
        swapId = adapter.getSwapIds()[0];
    }

    /// @notice Drive the reference rate up so the BUY_FIXED swap becomes pool-side
    ///         liquidatable (buyer receives floating >> pays fixed), mirroring the
    ///         committed liquidation suite. Not an oracle finding.
    function _makePoolSideLiquidatable() internal {
        uint256 t0 = block.timestamp;
        vm.warp(t0 + (uint256(DEFAULT_SWAP_TERM) * 3) / 4);
        referenceRateOracle.setValue(DEFAULT_REF_RATE * 50); // 5% -> 250%
        swapCore.updateMarketRateIndex(hookFixedMarketId);
    }

    // ── Test 1: torn read is blocked (fail-closed), resolves after payout ────

    /// @notice The core regression. An observer that reads adapter.realAssets() from
    ///         inside the liquidator-bounty transfer window now hits the guard and
    ///         reverts with SwapCoreReentrant() (pre-fix it silently returned 0 while
    ///         the full payout was still inside SwapCore). The liquidation itself still
    ///         completes, and once the payout lands realAssets() reports it correctly.
    function test_realAssets_revertsInsideLiquidationWindow_resolvesAfter() public {
        bytes32 swapId = _openTrackedSwap();

        uint256 navBefore = adapter.realAssets(); // read outside any lock: works
        assertGt(navBefore, 0, "adapter NAV must be nonzero while the swap is live");

        _makePoolSideLiquidatable();

        ReentrantActor obs = new ReentrantActor(address(swapCore), address(htok), address(vault), address(adapter));
        htok.setHook(address(obs), true);

        obs.liquidate(swapId, 0, 0); // observe mode — swallows the revert, liquidation completes

        // The guard fired inside the window with the precise error.
        assertTrue(obs.sawRevert(), "realAssets() must revert inside the bounty-transfer window");
        assertEq(
            obs.revertSelector(),
            KairosBuyerAdapter.SwapCoreReentrant.selector,
            "revert must be the read-only reentrancy guard, not an unrelated error"
        );
        assertEq(obs.observed(), 0, "observer captured no torn value (call reverted, never returned)");

        // Liquidation completed: swap settled and the buyer payout landed in the adapter.
        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "swap is settled after liquidation");
        assertGt(IERC20(address(htok)).balanceOf(address(adapter)), 0, "buyer payout landed in the adapter");

        // NAV, read after SwapCore released its guard, reports the realized payout.
        uint256 navAfter = adapter.realAssets();
        assertGt(navAfter, navBefore, "NAV reflects the realized payout once the lock is released");
    }

    // ── Test 2: the reentrant mint-at-stale-NAV exploit is neutralized ───────

    /// @notice End-to-end: an attacker who liquidates and, inside the bounty callback,
    ///         deposits into the NAV-priced vault at the torn mark can no longer do so.
    ///         The vault's totalAssets() -> adapter.realAssets() reverts under the guard,
    ///         which unwinds the deposit and the entire liquidation atomically. No shares
    ///         are minted at a stale price; honest depositors are untouched.
    function test_reentrantNavMint_isBlocked() public {
        bytes32 swapId = _openTrackedSwap();
        _makePoolSideLiquidatable();

        ReentrantActor attacker =
            new ReentrantActor(address(swapCore), address(htok), address(vault), address(adapter));
        htok.setHook(address(attacker), true);
        htok.mint(address(attacker), ATTACK_DEPOSIT);

        uint256 honestSharesBefore = vault.balanceOf(address(this));

        // The whole liquidation reverts because realAssets() fails closed mid-window.
        // The guard's custom error bubbles raw through SafeERC20's bounty transfer, so we
        // assert the precise selector — this also proves the revert is the guard, not a
        // "swap not liquidatable" (E507) false positive.
        vm.expectRevert(KairosBuyerAdapter.SwapCoreReentrant.selector);
        attacker.liquidate(swapId, 1, ATTACK_DEPOSIT);

        // Nothing moved: the attacker minted no shares and holds no vault position,
        // and the honest depositor's stake is intact.
        assertEq(vault.balanceOf(address(attacker)), 0, "attacker minted no vault shares");
        assertEq(vault.balanceOf(address(this)), honestSharesBefore, "honest depositor's shares unchanged");
        assertEq(attacker.finish(), 0, "attacker has nothing to redeem");

        // The swap is still live and can be liquidated normally by an honest liquidator.
        (, , , bool settled) = _getSwapState(swapId);
        assertFalse(settled, "swap remains unsettled after the reverted exploit");
    }

    // ── Test 3: ordinary liquidation is unaffected by the guard ──────────────

    /// @notice A liquidator with no NAV-reading callback liquidates the adapter's swap
    ///         normally; the buyer payout is delivered to the adapter and NAV reads it.
    ///         Proves the guard adds no regression to honest, non-reentrant liquidations.
    function test_normalLiquidation_unaffected() public {
        bytes32 swapId = _openTrackedSwap();
        uint256 navBefore = adapter.realAssets();
        _makePoolSideLiquidatable();

        // Plain EOA liquidator, no token hook registered.
        uint256 adapterBalBefore = IERC20(address(htok)).balanceOf(address(adapter));
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);

        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "swap settled by ordinary liquidation");
        assertGt(
            IERC20(address(htok)).balanceOf(address(adapter)),
            adapterBalBefore,
            "adapter received the buyer payout"
        );

        // NAV (read outside any SwapCore call) works and reflects the payout.
        uint256 navAfter = adapter.realAssets();
        assertGt(navAfter, navBefore, "NAV updated to the realized payout");
    }
}
