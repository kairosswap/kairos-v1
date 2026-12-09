// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.34;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "../interfaces/morpho/IAdapter.sol";
import "../interfaces/morpho/IVaultV2.sol";
import "../../interfaces/ISwapCore.sol";
import "../../interfaces/Types.sol";

/**
 * @title KairosBuyerAdapter
 * @notice Adapter for Morpho Vault V2 to buy interest rate swaps from a single Kairos market
 * @dev Implements the IAdapter interface expected by Morpho Vault V2.
 *      Each adapter instance is scoped to exactly one Kairos market (immutable marketId).
 *      Deploy one adapter per (vault, market) pair via KairosBuyerAdapterFactory.
 *      This ensures Morpho caps operate at per-market granularity.
 *
 * WARNING: Do NOT set this adapter as the vault's liquidity adapter via
 *          setLiquidityAdapterAndData(). This adapter is incompatible with the
 *          auto-allocate/deallocate path used by VaultV2's enter()/exit() flows.
 *          Calls from that path will revert with NotManualAllocation().
 *          Use manual allocator calls (vault.allocate / vault.deallocate) instead.
 *
 * WARNING: realAssets() is a running mark-to-market, not a realizable quote. For live
 *          positions on markets with earlyExitAllowed == false there is no mid-term exit
 *          route, so the per-swap value is accrued-only — fixed vs. floating over elapsed
 *          time at the current reference index. It ignores the still-locked remaining term
 *          and only converges to the settled value at expiry: an adverse remaining-term
 *          reference-index path leaves it above the eventual payout, a beneficial path below
 *          it (the drift is two-sided, not a systematic overstatement). A redeemable vault
 *          that prices shares on idle cash + realAssets() therefore lets an early redeemer
 *          exit against a stale mark and shift the difference to/from the depositors who hold
 *          to expiry. Treat non-early-exit buyer positions as hold-to-maturity exposure:
 *          back share-pricing use cases with early-exit-enabled markets (whose NAV is marked
 *          down to the closeout value, carrying the adverse remaining leg), or do not offer
 *          instant redemption against this adapter.
 *
 *          realAssets() values early-exitable positions before the early-exit fee, and on an
 *          earlyExitGainCapped market before the payout cap, since holding to expiry pays neither
 *          (a fee-bearing mark would step up at expiry, a jump a deposit could be timed around).
 *          So an allocator early exit (ACTION_EARLY_EXIT) realizes less than the mark by what the
 *          pool retains, and the shortfall falls on the depositors still in the vault: a holder who
 *          redeems from idle liquidity ahead of the exit avoids their share. Prefer settling at
 *          expiry, and submit early exits through a private relay so the pending exit cannot be
 *          front-run by a redemption. Permissionless forceDeallocate cannot early exit.
 *
 * WARNING: realAssets() includes each live position's prefunded liquidation bounty until the block
 *          the position becomes buyer-liquidatable, then values it at zero: from that block anyone
 *          can liquidate, paying the bounty to the liquidator and the collateral to the pool. The
 *          step, about the bounty (buyer collateral × liquidationIncentive), is a real change in
 *          realizable value, not a mark error, and is not recognized gradually because the bounty
 *          stays recoverable until the threshold. A holder who redeems from idle liquidity just
 *          before the threshold avoids their share of it, and the remaining depositors bear it.
 *          Monitor positions approaching the threshold: on early-exit markets, exit them
 *          (ACTION_EARLY_EXIT) before they cross; on non-early-exit markets the step is part of
 *          the hold-to-maturity exposure described above.
 *
 * WARNING: realAssets() cannot poke. Admit this adapter only on markets whose oracles meet
 *          IPokeable's read-invariance contract (interfaces/External.sol); otherwise a
 *          redemption prices shares off the un-poked quote and leaves the remaining holders
 *          marked at the post-poke one.
 *
 * WARNING: realAssets() fails closed, and that freezes the parent vault. It reverts when a tracked
 *          swap's reference oracle cannot be read, and on early-exit markets (live swaps marked at
 *          the closeout) when the base-rate quote is stale. Morpho Vault V2 sums every adapter's
 *          realAssets() with no try/catch at the start of deposit, mint, withdraw, redeem and
 *          allocate, and in forceDeallocate's penalty withdraw, so one such market blocks all of
 *          them, idle cash and unrelated adapters included. The allocator's deallocate() does not
 *          accrue, and cleanup (REMOVE_SETTLED, BATCH_REMOVE_SETTLED, MAKE_PAYMENT or EARLY_EXIT on
 *          an already-settled swap, CLAIM_ESCROW) reports cost basis without reading an oracle, so
 *          settled payouts still return to the vault during an outage. Settling a matured swap
 *          still needs a post-maturity reference snapshot, and a live early exit needs the
 *          base-rate quote. A lapse in base-ring pokes is enough to freeze the vault: on a fork
 *          rehearsal the ring was still valid 25h after the last poke, invalid by 50h, and took
 *          about a day to recover once pokes resumed. Alert on missed pokes well inside 48h and keep
 *          markets with fragile oracles in their own vault. The curator's escape, removeAdapter, is
 *          timelocked and takes the adapter's value out of totalAssets until it is re-added.
 *
 * Key behaviors:
 * - allocate(): Buys a swap with assets transferred directly (actionType 1)
 * - deallocate(): Settles payment obligations and releases collateral (actionType 0)
 * - realAssets(): Returns mark-to-market value of all buyer positions
 *
 * Data encoding for allocate:
 *   abi.encode(uint8 actionType, bytes32 marketId, uint256 notional,
 *              int256 rateBound, uint256 maxMarkup, uint256 maxTotalIn)
 *   Pass rateBound=type(int256).max to skip rate slippage check.
 *   Pass maxMarkup=0 to skip markup slippage check.
 *   Pass maxTotalIn=type(uint256).max to skip the total-tokens-pulled cap.
 *   - actionType 1: buySwap(marketId, notional) - buys swap with the given notional amount
 *   - assets parameter = tokens pushed by vault (collateral + fee + optional buffer), NOT the notional
 *
 * Data encoding for deallocate:
 *   - actionType 0: data = abi.encode(uint8 actionType, bytes32 swapId)
 *     makePayment(swapId) - settles swap, collateral returned directly to adapter. Reverts
 *     NotAdapterSwap for a swap the adapter does not own, settled or not, and MarketIdMismatch for
 *     a swap outside marketId (as do actionTypes 2 and 3). An adapter-owned swap in another
 *     market (bought onBehalfOf the adapter or transferred in) is therefore never settled,
 *     exited or claimed through the adapter; its escrow, if any, stays in SwapCore, which only
 *     releases it to the owner or an operator the owner authorized, and the adapter authorizes
 *     none. That value was never vault principal.
 *     Also recovers already-settled tracked swaps: the recorded settlement payout is forwarded to
 *     the vault exactly once (_payoutForwarded). For an untracked settled id it forwards nothing:
 *     the payout was forwarded when the id was untracked, or the swap was never vault-funded
 *     (bought onBehalfOf the adapter, or transferred in) and its proceeds stay in the adapter
 *     balance, counted by realAssets(), until sweep(). Permissionless via forceDeallocate, but a
 *     force caller only gets the payout forward — the tracking prune is reserved for the
 *     allocator/sentinel.
 *   - actionType 2: data = abi.encode(uint8 actionType, bytes32 swapId, uint256 minExitAmount)
 *     exitSwapEarly(swapId, minExitAmount) - exits swap early. Pass minExitAmount=0 to skip
 *     slippage check; otherwise reverts (E552) if buyer payout falls below the bound.
 *     The exit realizes a loss: it pays the market's early-exit fee, which realAssets() leaves
 *     out (see the WARNING above). Derive minExitAmount from a simulation of this deallocate,
 *     not from realAssets(): a bound at the mark sits above the payout by the fee and reverts.
 *     Reverts EarlyExitOnSettledSwap if the swap was settled out-of-band before this call
 *     landed — callers must re-submit as actionType 0 (makePayment) to retrieve proceeds.
 *     Reverts NotAdapterSwap for a swap the adapter does not own.
 *   - actionType 3: data = abi.encode(uint8 actionType, bytes32 swapId)
 *     claimEscrow(swapId) - claims escrowed collateral from SwapCore when settlement transfer failed.
 *     Also works for untracked (ghost) adapter-owned swaps in marketId — the tracking prune is
 *     skipped for ids not in _swapIds, so the claim still lands.
 *   - actionType 4: data = abi.encode(uint8 actionType)
 *     sweep() - sweeps adapter's token balance to vault. Only for donated/accidental transfers.
 *     Reverts (SweepWithSettledSwapsTracked) while a settled swap with no pending escrow is still
 *     tracked — recover settled-swap proceeds via makePayment, claimEscrow or removeSettledSwap
 *     (which prune tracking) instead.
 *   - actionType 5: data = abi.encode(uint8 actionType, bytes32 swapId)
 *     removeSettledSwap(swapId) - forwards a tracked settled swap's unforwarded payout to the
 *     vault, then prunes it from tracking. Reverts if the swap is unsettled, holds escrow, or is
 *     untracked.
 *   - actionType 6: data = abi.encode(uint8 actionType)
 *     batchRemoveSettled() - forwards and prunes ALL tracked settled, zero-escrow swaps in one call.
 *     Gas-efficient way to clear a tail of resolved (e.g. liquidated) swaps: one deallocate and one
 *     transfer instead of one per swap. The cost basis keeps the vault allocation nonzero while
 *     any swap is tracked, so single-swap pruning also works; batch just saves gas.
 *
 * Note: Buyer collateral is supplied directly in buySwap and returned directly on settlement.
 * No separate supplyCollateral/withdrawCollateral calls are needed.
 *
 * Note: This adapter is separate from KairosMarketAdapter which handles LP positions.
 * Keeping LP and buyer actions separate provides cleaner separation of concerns.
 */

contract KairosBuyerAdapter is IAdapter {
    using SafeERC20 for IERC20;

    // ============ Constants ============

    /// @notice Adapter type identifier for distinguishing Buyer from LP adapters
    string public constant ADAPTER_TYPE = "BUYER";

    /// @notice Action type for buySwap (allocate, allocator only) - transfers collateral and buys in one step
    uint8 public constant ACTION_BUY_SWAP = 1;

    /// @notice Action type for makePayment (deallocate) - settles live swaps and forwards the payout
    ///         of already-settled ones (both permissionless); the already-settled subpath's tracking
    ///         prune is allocator/sentinel-only, so via forceDeallocate it forwards but does not prune
    uint8 public constant ACTION_MAKE_PAYMENT = 0;

    /// @notice Action type for earlyExit (deallocate, allocator/sentinel only) - exits swap early,
    ///         realizing the early-exit fee as a vault loss (realAssets() excludes it)
    uint8 public constant ACTION_EARLY_EXIT = 2;

    /// @notice Action type for claimEscrow (deallocate, permissionless) - claims escrowed collateral from SwapCore
    uint8 public constant ACTION_CLAIM_ESCROW = 3;

    /// @notice Action type for sweep (deallocate, allocator/sentinel only) - sweeps adapter token balance to vault.
    ///         Recovered tokens are socialized across all vault depositors via share price.
    ///         Note: donated tokens are included in _realAssets() via balanceOf, so share pricing
    ///         counts them before the sweep; they never enter the cost-basis allocation.
    ///         At zero vault allocation _reportAllocation reports empty ids, so a sweep of donated
    ///         tokens still forwards them rather than reverting on VaultV2's zero-allocation guard.
    uint8 public constant ACTION_SWEEP = 4;

    /// @notice Action type for removeSettledSwap (deallocate, allocator/sentinel only) - forwards a
    ///         settled swap's unforwarded payout to the vault, then prunes it from tracking
    uint8 public constant ACTION_REMOVE_SETTLED = 5;

    /// @notice Action type for batchRemoveSettled (deallocate, allocator/sentinel only) - forwards
    ///         and prunes ALL settled, zero-escrow swaps in a single call. Gas optimization over
    ///         pruning one per deallocate; both are safe — the cost basis keeps the vault allocation
    ///         nonzero while any swap is tracked, so cleanup never trips VaultV2's ZeroAllocation
    ///         guard.
    uint8 public constant ACTION_BATCH_REMOVE_SETTLED = 6;

    // ============ Immutables ============

    /// @notice The Morpho Vault V2 that owns this adapter
    address public immutable parentVault;

    /// @notice The Kairos SwapCore contract
    ISwapCore public immutable swapCore;

    /// @notice The underlying asset (e.g., USDC)
    IERC20 public immutable asset;

    /// @notice The adapter's unique identifier for caps
    /// @dev Computed as keccak256(abi.encode("this", address(this)))
    bytes32 public immutable adapterId;

    /// @notice Maximum number of simultaneously tracked swaps
    /// @dev Bounds realAssets() gas cost. Curator-configurable at deploy time.
    uint256 public immutable maxTrackedSwaps;

    /// @notice The Kairos market this adapter is scoped to
    bytes32 public immutable marketId;

    // ============ State ============

    /// @notice Current total number of tracked swaps
    uint256 public totalTrackedSwaps;

    /// @notice The last allocation reported to the vault via `change`: the outstanding cost basis.
    /// @dev Kept in sync with the vault's `caps[adapterId].allocation`.
    ///      On each allocate/deallocate, `change = totalCostBasis - lastReportedAllocation`
    ///      so the vault's caps read what the allocator has spent on swaps still tracked.
    uint256 public lastReportedAllocation;

    /// @notice Sum of _costBasis over tracked swaps — the allocation the vault's caps check.
    /// @dev Spend, not value: a mark falls as a swap loses, so a mark-based allocation would free
    ///      cap for more spending on positions already losing. Value reaches share pricing through
    ///      realAssets() instead.
    uint256 public totalCostBasis;

    /// @notice Tokens each tracked swap consumed at buy (collateral + protocol fee + liquidation
    ///         bounty), held until the swap is pruned from tracking.
    mapping(bytes32 => uint256) private _costBasis;

    /// @notice Tracked swap IDs
    bytes32[] private _swapIds;

    /// @notice Index of each swap ID within the array (for O(1) removal)
    mapping(bytes32 => uint256) private _swapIdIndex;

    /// @notice Swaps whose settlement payout has been forwarded to the vault.
    /// @dev SwapCore.settlementPayouts is a permanent record (never zeroed), and the settled-swap
    ///      handler and the prune actions forward it out of the adapter's general balance (via
    ///      _takeSettledPayout) — this marker makes that forward exactly-once across repeat calls
    ///      and call orderings. Also set by the settle/early-exit actions, whose balance-delta
    ///      forward already includes the payout. Swept proceeds of swaps the vault never funded do
    ///      not set it; such ids are untracked, and untracked ids never forward.
    mapping(bytes32 => bool) private _payoutForwarded;

    // ============ Errors ============

    error OnlyParentVault();
    error ZeroAmount();
    error InvalidData();
    error InvalidActionType(uint8 actionType);
    error EarlyExitNotAllowedViaForceDeallocate();
    error EarlyExitOnSettledSwap();
    error SweepNotAllowedViaForceDeallocate();
    error SweepWithSettledSwapsTracked();
    error RemoveSettledNotAllowedViaForceDeallocate();
    error SwapCapExceeded(uint256 current, uint256 max);
    error MarketIdMismatch();
    error AllocationOverflow();
    error NotManualAllocation();
    error SwapCoreReentrant();
    error NotAdapterSwap();

    // ============ Events ============

    event SwapBought(bytes32 indexed marketId, bytes32 indexed swapId, uint256 notionalAmount, uint256 tokensConsumed, uint256 collateralAllocated);
    event PaymentMade(bytes32 indexed swapId, uint256 collateralReleased);
    event SwapRemoved(bytes32 indexed marketId, bytes32 indexed swapId);
    event Swept(uint256 amount);

    // ============ Modifiers ============

    modifier onlyParentVault() {
        if (msg.sender != parentVault) revert OnlyParentVault();
        _;
    }

    // ============ Constructor ============

    /**
     * @param _parentVault The Morpho Vault V2 address
     * @param _swapCore The Kairos SwapCore contract address
     * @param _asset The underlying asset (must match vault's asset)
     * @param _maxTrackedSwaps Maximum number of simultaneously tracked swaps
     * @param _marketId The Kairos market this adapter is scoped to
     */
    constructor(address _parentVault, address _swapCore, address _asset, uint256 _maxTrackedSwaps, bytes32 _marketId) {
        parentVault = _parentVault;
        swapCore = ISwapCore(_swapCore);
        asset = IERC20(_asset);
        maxTrackedSwaps = _maxTrackedSwaps;
        marketId = _marketId;
        // Generate adapter ID matching Morpho's convention
        adapterId = keccak256(abi.encode("this", address(this)));
        // Approve vault to pull tokens (VaultV2 uses safeTransferFrom after deallocate)
        IERC20(_asset).safeIncreaseAllowance(_parentVault, type(uint256).max);
        // Approve SwapCore to pull collateral on buySwap
        IERC20(_asset).safeIncreaseAllowance(_swapCore, type(uint256).max);
    }

    // ============ IAdapter Implementation ============

    /**
     * @notice Perform a buyer action in the assigned Kairos market using vault funds
     * @dev Maps to IAdapter.allocate() - buys a swap with direct collateral transfer
     * @param data ABI-encoded (uint8 actionType, bytes32 marketId, uint256 notional, int256 rateBound, uint256 maxMarkup,
     *   uint256 maxTotalIn).
     *   Pass rateBound=type(int256).max to skip rate slippage check. Pass maxMarkup=0 to skip markup check.
     *   Pass maxTotalIn=type(uint256).max to skip the total-tokens-pulled cap.
     *   - actionType 1: buySwap - buys swap with the given notional amount
     * @param assets Tokens pushed by the vault (collateral + fee + buffer), NOT the notional.
     * @param selector Function selector from the vault's external call (must be allocate; reverts for deposit/mint)
     * @param sender Original caller (unused)
     * @return ids Array containing the adapterId
     * @return change Cost-basis allocation delta (totalCostBasis - lastReportedAllocation): this
     *         buy's tokensConsumed (see `_reportAllocation`)
     */
    function allocate(
        bytes memory data,
        uint256 assets,
        bytes4 selector,
        address sender
    ) external override onlyParentVault returns (bytes32[] memory ids, int256 change) {
        // Block liquidity adapter path (auto-allocate during deposit/mint).
        // Only manual vault.allocate() calls are supported.
        if (selector != IVaultV2.allocate.selector) {
            revert NotManualAllocation();
        }
        sender;

        if (assets == 0) revert ZeroAmount();

        // data = abi.encode(uint8 actionType, bytes32 marketId, uint256 notional,
        //                   int256 rateBound, uint256 maxMarkup, uint256 maxTotalIn)
        // Pass rateBound=type(int256).max to skip rate slippage check.
        // Pass maxMarkup=0 to skip markup slippage check.
        // Pass maxTotalIn=type(uint256).max to skip the total-tokens-pulled cap.
        if (data.length != 192) revert InvalidData();
        (
            uint8 actionType,
            bytes32 decodedMarketId,
            uint256 notional,
            int256 rateBound,
            uint256 maxMarkup,
            uint256 maxTotalIn
        ) = abi.decode(data, (uint8, bytes32, uint256, int256, uint256, uint256));

        // Enforce market scoping — adapter only operates on its assigned market
        if (decodedMarketId != marketId) revert MarketIdMismatch();

        if (actionType == ACTION_BUY_SWAP) {
            if (notional == 0) revert ZeroAmount();

            // Enforce swap cap before buying
            if (totalTrackedSwaps >= maxTrackedSwaps) {
                revert SwapCapExceeded(totalTrackedSwaps, maxTrackedSwaps);
            }

            // Vault has already pushed `assets` tokens (collateral + fee + buffer) to this adapter.
            // SwapCore has infinite approval from the constructor.
            uint256 balanceBefore = asset.balanceOf(address(this));

            // Buy swap — notional decoded from data, not from assets
            bytes32 swapId = swapCore.buySwap(
                marketId,
                notional,
                address(this),
                rateBound,
                maxMarkup,
                maxTotalIn
            );

            // Store swapId for internal tracking
            _swapIdIndex[swapId] = _swapIds.length;
            _swapIds.push(swapId);
            totalTrackedSwaps++;

            // Calculate total tokens consumed (collateral + protocol fee + liquidation bounty)
            uint256 balanceAfter = asset.balanceOf(address(this));
            uint256 tokensConsumed = balanceBefore - balanceAfter;
            _costBasis[swapId] = tokensConsumed;
            totalCostBasis += tokensConsumed;

            // Return excess buffer to vault
            uint256 excess = assets - tokensConsumed;
            if (excess > 0) {
                asset.safeTransfer(parentVault, excess);
            }

            // Read on-position collateral for event logging
            (,,,, uint256 collateralBalance,,,,,,,,,) = swapCore.swapPositions(swapId);

            emit SwapBought(marketId, swapId, notional, tokensConsumed, collateralBalance);

            // change = tokensConsumed: the vault checks its caps against what this buy spent.
            (ids, change) = _reportAllocation();
        } else {
            revert InvalidActionType(actionType);
        }
    }

    /**
     * @notice Perform a buyer deallocate action in the assigned Kairos market
     * @dev Maps to IAdapter.deallocate() - settles swaps and pushes proceeds to vault.
     *
     *      IMPORTANT: The allocator MUST pass `assets = 0` for buyer deallocate operations.
     *      Settlement payouts are non-deterministic (depend on oracle rates at settlement time),
     *      so the adapter cannot guarantee a specific amount. The adapter pushes settlement
     *      proceeds to the vault directly, and VaultV2's subsequent safeTransferFrom of 0
     *      is a no-op. Cap accounting is updated via the `change` return value.
     *
     * @param data ABI-encoded action data (see contract-level docs for encoding per actionType)
     * @param assets Must be 0 — settlement amount is non-deterministic
     * @param selector Function selector from the vault's external call (must be deallocate or forceDeallocate; reverts for withdraw/redeem)
     * @param sender Original caller (unused)
     * @return ids Array containing the adapterId, or EMPTY when the vault allocation mirror is
     *         zero with nothing tracked (see `_reportAllocation`)
     * @return change Cost-basis allocation delta (totalCostBasis - lastReportedAllocation): minus
     *         the cost of every swap the action pruned
     */
    function deallocate(
        bytes memory data,
        uint256 assets,
        bytes4 selector,
        address sender
    ) external override onlyParentVault returns (bytes32[] memory ids, int256 change) {
        // Block liquidity adapter path (auto-deallocate during withdraw/redeem).
        // Only manual vault.deallocate() and vault.forceDeallocate() are supported.
        if (
            selector != IVaultV2.deallocate.selector
                && selector != IVaultV2.forceDeallocate.selector
        ) {
            revert NotManualAllocation();
        }
        sender;

        // All buyer deallocate paths use the push pattern (adapter pushes proceeds to vault
        // via safeTransfer and reports via `change`). Invariant: the vault's subsequent
        // safeTransferFrom must be a no-op, so callers must pass assets == 0.
        require(assets == 0, "Assets must be zero for buyer deallocate");

        if (data.length < 32) revert InvalidData();
        uint8 actionType = abi.decode(data, (uint8));

        // Block early exit via permissionless forceDeallocate BEFORE the already-settled
        // handler, so the guard cannot be bypassed for settled swaps.
        if (actionType == ACTION_EARLY_EXIT && selector == IVaultV2.forceDeallocate.selector) {
            revert EarlyExitNotAllowedViaForceDeallocate();
        }

        // Per-action data length validation: sweep and batchRemoveSettled use only actionType
        // (32 bytes), early exit encodes (uint8, bytes32, uint256) = 96 bytes for the slippage
        // bound, all other actions encode (uint8, bytes32) = 64 bytes.
        if (actionType == ACTION_SWEEP || actionType == ACTION_BATCH_REMOVE_SETTLED) {
            if (data.length != 32) revert InvalidData();
        } else if (actionType == ACTION_EARLY_EXIT) {
            if (data.length != 96) revert InvalidData();
        } else {
            if (data.length != 64) revert InvalidData();
        }

        // Handle already-settled swaps gracefully for makePayment:
        // If a third party called swapCore.makePayment() directly (permissionless), the swap
        // is already settled and proceeds sit in this adapter. Forward them to the vault
        // and clean up tracking instead of trying to settle a second time.
        // For ACTION_EARLY_EXIT we reject instead: the realized settlement payout uses
        // expiry-time floating index and no early-exit fee, so it is a different operation
        // than the early exit the allocator requested and minExitAmount is not a meaningful
        // bound on it. Callers must re-submit as ACTION_MAKE_PAYMENT to retrieve proceeds.
        // Do NOT prune the swap if escrow remains — realAssets() must keep counting it.
        if (actionType == ACTION_MAKE_PAYMENT || actionType == ACTION_EARLY_EXIT) {
            (, bytes32 sid) = abi.decode(data, (uint8, bytes32));
            (bytes32 swapMarketId, address swapOwner, bool settled, , , , , , , , , , ,) = swapCore.swapPositions(sid);
            // Anyone can open a swap for the adapter in any market (buySwap's onBehalfOf). Acting on
            // one outside marketId would run that market's token, possibly callback-capable, inside
            // the vault's deallocate.
            if (swapMarketId != marketId) revert MarketIdMismatch();
            // Settling a swap the adapter does not own pays its owner, so the adapter would forward
            // nothing and emit PaymentMade for someone else's swap. Ownership is final once settled
            // (SwapCore refuses to transfer a settled position).
            if (swapOwner != address(this)) revert NotAdapterSwap();
            if (settled) {
                if (actionType == ACTION_EARLY_EXIT) revert EarlyExitOnSettledSwap();

                // Block permissionless PRUNING of a settled position via forceDeallocate — same
                // policy as ACTION_REMOVE_SETTLED / ACTION_BATCH_REMOVE_SETTLED. Left open, a
                // third party could reshape the tracked set, and the cost basis it holds against
                // the vault's caps, outside the allocator's control. Discretionary pruning must be
                // driven by the allocator/sentinel.
                //
                // The payout FORWARD below is not restricted: it moves an already-recorded amount
                // out of this adapter and INTO the vault, is capped at settlementPayouts(sid), and
                // is idempotent via _payoutForwarded. Gating it too would have meant that a third
                // party settling an expired adapter-owned swap directly in SwapCore (makePayment is
                // permissionless by design) could strand the proceeds here until an allocator or
                // sentinel acts — removing the depositor's own recovery route right after the
                // economic operation completed. Scope the restriction to the mutation, not the
                // whole branch. Escrow recovery (ACTION_CLAIM_ESCROW) is exempt for the same
                // reason, and its prune fires solely for a swap the claim itself fully resolved.
                bool mayPrune = selector != IVaultV2.forceDeallocate.selector;

                // Only a tracked swap forwards. Every path that untracks a swap forwards its payout
                // first, so an untracked settled id is either already forwarded or a swap the vault
                // never funded (bought onBehalfOf this adapter, or transferred in). The latter's
                // proceeds may already have been swept without setting its marker, so forwarding its
                // recorded payout would draw on another swap's. They stay in balance, counted by
                // realAssets(), until ACTION_SWEEP.
                uint256 escrowed = swapCore.escrowedCollateral(sid);
                uint256 forwarded = _isTracked(sid) ? _takeSettledPayout(sid) : 0;
                if (forwarded > 0) {
                    asset.safeTransfer(parentVault, forwarded);
                }
                // Only prune if no escrowed amount remains — otherwise realAssets()
                // must continue to include this swap's receivable in NAV. A settled swap left
                // tracked by the force path values to escrowedCollateral (0 after a successful
                // payout), so it contributes nothing to NAV until the allocator prunes it via
                // ACTION_REMOVE_SETTLED / ACTION_BATCH_REMOVE_SETTLED.
                if (mayPrune && escrowed == 0) {
                    _removeSwapId(sid);
                }
                emit PaymentMade(sid, forwarded);

                // Releases the swap's cost basis if it was pruned above.
                (ids, change) = _reportAllocation();
                return (ids, change);
            }
        }

        if (actionType == ACTION_MAKE_PAYMENT) {
            (, bytes32 swapId) = abi.decode(data, (uint8, bytes32));

            // Get balance before payment
            uint256 balanceBefore = asset.balanceOf(address(this));

            // Settle the swap - collateral is now transferred directly to this adapter
            bytes32[] memory swapIds = new bytes32[](1);
            swapIds[0] = swapId;
            swapCore.makePayment(swapIds);

            // Get balance after payment
            uint256 balanceAfter = asset.balanceOf(address(this));

            // Calculate actual received amount
            uint256 received = balanceAfter > balanceBefore ? balanceAfter - balanceBefore : 0;

            // Transfer any received funds to vault. The balance delta includes the swap's
            // settlement payout — mark it forwarded so the settled-swap handler above never
            // re-forwards it from the general balance on a later call.
            _payoutForwarded[swapId] = true;
            if (received > 0) {
                asset.safeTransfer(parentVault, received);
            }

            // Only prune if no escrowed amount remains (transfer to adapter may have failed).
            uint256 escrowed = swapCore.escrowedCollateral(swapId);
            if (escrowed == 0) {
                _removeSwapId(swapId);
            }

            emit PaymentMade(swapId, received);
        } else if (actionType == ACTION_EARLY_EXIT) {
            // forceDeallocate guard is enforced above (before the already-settled handler)
            (, bytes32 swapId, uint256 minExitAmount) = abi.decode(data, (uint8, bytes32, uint256));

            // Get balance before early exit
            uint256 balanceBefore = asset.balanceOf(address(this));

            // Exit swap early via ExitRequest tuple. minExitAmount is passed through to SwapCore,
            // which enforces the slippage bound (E552) against settlementPayouts + escrowedCollateral.
            // Pass 0 to opt out of the check.
            Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
            requests[0] = Types.ExitRequest(swapId, minExitAmount);
            swapCore.exitSwapEarly(requests, address(this));

            // Get balance after early exit
            uint256 balanceAfter = asset.balanceOf(address(this));

            // Calculate actual received amount
            uint256 received = balanceAfter > balanceBefore ? balanceAfter - balanceBefore : 0;

            // Transfer any received funds to vault. Early exit settles the swap and writes
            // settlementPayouts; the balance delta forwarded here includes it, so mark it
            // forwarded for the settled-swap handler's exactly-once check.
            _payoutForwarded[swapId] = true;
            if (received > 0) {
                asset.safeTransfer(parentVault, received);
            }

            // Only prune if no escrowed amount remains (transfer to adapter may have failed).
            uint256 escrowed = swapCore.escrowedCollateral(swapId);
            if (escrowed == 0) {
                _removeSwapId(swapId);
            }

            emit PaymentMade(swapId, received);
        } else if (actionType == ACTION_CLAIM_ESCROW) {
            (, bytes32 swapId) = abi.decode(data, (uint8, bytes32));
            // Same market scoping as the settle/early-exit handler above.
            (bytes32 swapMarketId, , , , , , , , , , , , ,) = swapCore.swapPositions(swapId);
            if (swapMarketId != marketId) revert MarketIdMismatch();

            // Claim escrowed collateral from SwapCore and forward what arrived. The return value is
            // SwapCore's escrow record, not asset received: forwarding it would spend another swap's
            // payout held in this balance (see _takeSettledPayout).
            uint256 balanceBefore = asset.balanceOf(address(this));
            swapCore.claimEscrow(swapId);
            uint256 balanceAfter = asset.balanceOf(address(this));
            uint256 claimed = balanceAfter > balanceBefore ? balanceAfter - balanceBefore : 0;
            if (claimed > 0) {
                asset.safeTransfer(parentVault, claimed);
            }

            // Prune if fully resolved (both payout and escrow cleared).
            uint256 payout = swapCore.settlementPayouts(swapId);
            if (payout == 0) {
                _removeSwapId(swapId);
            }

            emit PaymentMade(swapId, claimed);
            // Falls through to common revaluation below
        } else if (actionType == ACTION_SWEEP) {
            // Block sweep via permissionless forceDeallocate to prevent extracting
            // funds that should go through proper action types (makePayment, claimEscrow).
            if (selector == IVaultV2.forceDeallocate.selector) {
                revert SweepNotAllowedViaForceDeallocate();
            }

            // Refuse to sweep while any settled swap is still tracked. Sweeping its payout (escrow
            // cleared, payout already in balance) would leave the stale id holding its tracking
            // slot and its cost basis with nothing behind it. Settled-swap proceeds must be
            // recovered via makePayment/claimEscrow/removeSettledSwap, which forward and prune;
            // sweep is only for donated/accidental transfers. This guard is also what keeps every
            // tracked settled swap's payout in balance for _takeSettledPayout. Proceeds of swaps the vault
            // never funded are swept as donations without setting their marker, which is safe
            // because the settled handler never forwards an untracked id.
            uint256 trackedLength = _swapIds.length;
            for (uint256 i; i < trackedLength; ) {
                bytes32 sid = _swapIds[i];
                (, , bool settled, , , , , , , , , , ,) = swapCore.swapPositions(sid);
                if (settled && swapCore.escrowedCollateral(sid) == 0) {
                    revert SweepWithSettledSwapsTracked();
                }
                unchecked { ++i; }
            }

            uint256 swept = asset.balanceOf(address(this));
            if (swept > 0) {
                asset.safeTransfer(parentVault, swept);
            }

            emit Swept(swept);
        } else if (actionType == ACTION_REMOVE_SETTLED) {
            // Block via permissionless forceDeallocate to prevent malicious pruning of tracked positions
            if (selector == IVaultV2.forceDeallocate.selector) {
                revert RemoveSettledNotAllowedViaForceDeallocate();
            }

            (, bytes32 swapId) = abi.decode(data, (uint8, bytes32));

            // Only prune swaps that SwapCore has marked as settled and have no pending escrow.
            // Claim escrow via ACTION_CLAIM_ESCROW before removing. Unlike the recovery
            // actions, an explicit prune request for an untracked id is a caller error —
            // fail loudly rather than no-op in _removeSwapId.
            (, , bool settled, , , , , , , , , , ,) = swapCore.swapPositions(swapId);
            require(settled, "swap not settled");
            require(swapCore.escrowedCollateral(swapId) == 0, "escrow pending");
            require(_isTracked(swapId), "swap not tracked");

            // Forward before untracking: the settled handler never forwards an untracked id.
            uint256 forwarded = _takeSettledPayout(swapId);
            if (forwarded > 0) {
                asset.safeTransfer(parentVault, forwarded);
                emit PaymentMade(swapId, forwarded);
            }
            _removeSwapId(swapId);
            // Falls through to common revaluation below
        } else if (actionType == ACTION_BATCH_REMOVE_SETTLED) {
            // Block via permissionless forceDeallocate to prevent malicious pruning of tracked positions
            // (same policy as ACTION_REMOVE_SETTLED).
            if (selector == IVaultV2.forceDeallocate.selector) {
                revert RemoveSettledNotAllowedViaForceDeallocate();
            }

            // Forward and prune every settled, zero-escrow swap (e.g. settled out of band or
            // liquidated) in a single call, as ACTION_REMOVE_SETTLED does one at a time. Gas
            // optimization only: the cost basis keeps the vault allocation nonzero while any swap
            // is tracked, so one-at-a-time pruning commits too. Payouts are
            // summed into one transfer.
            //
            // Iterate back-to-front so _removeSwapId's swap-and-pop only ever relocates an
            // already-scanned id into a slot we've passed — never skipping an unscanned one.
            // Settled swaps that still hold escrow are deliberately left tracked: realAssets() must
            // keep counting their receivable until ACTION_CLAIM_ESCROW resolves them.
            uint256 forwarded;
            for (uint256 i = _swapIds.length; i > 0; ) {
                unchecked { --i; }
                bytes32 sid = _swapIds[i];
                (, , bool settled, , , , , , , , , , ,) = swapCore.swapPositions(sid);
                if (settled && swapCore.escrowedCollateral(sid) == 0) {
                    uint256 payout = _takeSettledPayout(sid);
                    if (payout > 0) {
                        forwarded += payout;
                        emit PaymentMade(sid, payout);
                    }
                    _removeSwapId(sid);
                }
            }
            if (forwarded > 0) {
                asset.safeTransfer(parentVault, forwarded);
            }
            // Falls through to common revaluation below
        } else {
            revert InvalidActionType(actionType);
        }

        // Report the outstanding cost basis: the action's prunes release their swaps' cost
        // (empty-ids no-op once truly empty — see _reportAllocation).
        (ids, change) = _reportAllocation();
    }

    // ============ View Functions ============

    /**
     * @notice Returns the current mark-to-market value of all buyer positions
     * @dev Per-swap valuation delegates to SwapCore.getBuyerSettlementValue. For live swaps on
     *      early-exit markets this is the min of the accrued mark and the closeout value
     *      before the early-exit fee; for live swaps on non-early-exit markets it is accrued-only — a running MtM
     *      that ignores the locked remaining term and can drift either side of the eventual
     *      payout until expiry. See the contract-level WARNING before pricing redeemable vault
     *      shares on this value. For freshest oracle data, call updateMarketRateIndex first.
     *
     *      SCOPE: this sums only adapter-originated swaps (those in _swapIds) plus the adapter's
     *      token balance. SwapCore.buySwap() lets any payer set onBehalfOf to this adapter, so a
     *      third party can fund a swap owned by the adapter that allocate() never recorded. Such
     *      a "ghost" position is omitted while live and only enters NAV once its settlement
     *      proceeds land in this adapter's balance (counted via balanceOf above) — directly, or
     *      via ACTION_CLAIM_ESCROW if the settlement transfer failed into escrow. The effect is a
     *      transient, self-healing understatement of an externally-funded donation — it never
     *      reduces vault principal — but realAssets() is therefore not a faithful snapshot of all
     *      adapter-owned positions mid-term. Do not treat _swapIds / totalTrackedSwaps as the
     *      complete set of swaps SwapCore reports as owned by this adapter.
     *
     *      Reverts SwapCoreReentrant() if called while SwapCore is mid-call (swapCore.isLocked()):
     *      settlement/liquidation marks a swap settled and mutates pool state before its payout
     *      leaves SwapCore, so NAV read from a token-transfer callback in that window would be torn.
     *      See _realAssets().
     * @return assets Total value in underlying asset terms
     */
    function realAssets() external view override returns (uint256 assets) {
        return _realAssets();
    }

    /**
     * @notice Returns the buyer's swap IDs for the given market
     * @param _marketId The Kairos market ID (must match this adapter's market)
     */
    function getSwapIdsInMarket(bytes32 _marketId) external view returns (bytes32[] memory) {
        if (_marketId != marketId) revert MarketIdMismatch();
        return _swapIds;
    }

    /**
     * @notice Returns all tracked swap IDs
     */
    function getSwapIds() external view returns (bytes32[] memory) {
        return _swapIds;
    }

    /**
     * @notice Returns the total collateral held in buyer positions
     * @param _marketId The Kairos market ID (must match this adapter's market)
     */
    function collateralInMarket(bytes32 _marketId) external view returns (uint256 total) {
        if (_marketId != marketId) revert MarketIdMismatch();
        uint256 length = _swapIds.length;
        for (uint256 i; i < length; ) {
            (, , bool settled, , uint256 collateralBalance, , , , , , , , , uint256 liquidationBounty) = swapCore.swapPositions(_swapIds[i]);

            if (!settled) {
                total += collateralBalance + liquidationBounty;
            }
            unchecked { ++i; }
        }
    }

    // ============ Internal Functions ============

    /// @dev Returns mark-to-market value of all buyer positions (realAssets(); the cap allocation is
    ///      the cost basis instead, see _reportAllocation).
    ///      Per-swap valuation is delegated to SwapCore.getBuyerSettlementValue, which applies,
    ///      for live early-exitable swaps, the more conservative of the liquidation-aware accrued
    ///      value and the fee-free early-exit closeout value (so an adverse remaining-term
    ///      base-rate move marks NAV down); the exact settlement-equivalent value (collateral +
    ///      bounty + pool-side receipt) for expired unsettled swaps; and escrowed collateral for
    ///      settled-but-unpruned swaps. Successful payouts land in this
    ///      adapter's token balance (already counted by balanceOf above), so a single call per
    ///      swap covers every state — no separate swapPositions struct read.
    ///      Note: the underlying view does not call rateIndex.update(). Expired unsettled
    ///      swaps are valued settle-consistently: their expiry index resolves from stored
    ///      snapshots or a virtual append of a live oracle read (the value a same-tx
    ///      makePayment realizes), reverting E450 — like settlement inside the grace
    ///      period — only when neither is available.
    function _realAssets() internal view returns (uint256 assets) {
        // Read-only reentrancy guard. SwapCore settles a swap (swap.settled = true), zeroes its
        // collateral fields and mutates pool/bucket aggregates in the EFFECTS phase, then makes its
        // external token transfers LAST. During liquidateSwap the arbitrary liquidator is paid its
        // bounty (Utils.liquidateSwap) BEFORE the buyer payout leaves SwapCore, so a callback-capable
        // swapToken (ERC777-class) lets that liquidator re-enter here mid-transfer. In that window a
        // tracked, now-settled swap values to escrowedCollateral == 0 (escrow is written only if the
        // buyer transfer fails, which has not run yet) and its payout has not yet landed in this
        // adapter's balance — so NAV reads torn-low even though the full payout is still inside
        // SwapCore. A VaultV2 pricing shares on idle + realAssets() would let the re-entering party
        // mint at that stale-low mark and redeem once the payout lands, draining honest depositors and
        // breaking INV-ADAPTER-NAV-HOLD-TO-MATURITY. Fail closed while SwapCore is mid-call — the same
        // isLocked() defense SwapPositionWrapper uses. Callback-capable swap tokens are documented
        // unsupported (SCOPE_ASSUMPTIONS.md §ERC20 Swap Tokens); the guard is retained as
        // defense-in-depth. Legitimate reads never hit this: the vault reads NAV outside any
        // SwapCore call. _reportAllocation applies the same guard to the allocation report.
        if (swapCore.isLocked()) revert SwapCoreReentrant();

        // Include any tokens held by the adapter (e.g. from external settlement via makePayment)
        assets = asset.balanceOf(address(this));

        uint256 length = _swapIds.length;
        for (uint256 j; j < length; ) {
            assets += swapCore.getBuyerSettlementValue(_swapIds[j]);
            unchecked { ++j; }
        }
    }

    /// @dev Computes allocation delta with safe int256 bounds check.
    ///      Unlike Morpho markets, Kairos markets have no architectural cap on total supply,
    ///      so we explicitly guard against uint256→int256 overflow.
    function _allocationDelta(uint256 newValue) internal returns (int256 change) {
        uint256 oldValue = lastReportedAllocation;
        if (newValue > uint256(type(int256).max) || oldValue > uint256(type(int256).max)) {
            revert AllocationOverflow();
        }
        change = int256(newValue) - int256(oldValue);
        lastReportedAllocation = newValue;
    }

    /// @dev Builds the (ids, change) tuple every allocate and deallocate path returns to the vault.
    ///      The allocation is totalCostBasis: what the allocator spent on swaps still tracked,
    ///      released only when a swap is pruned. Allocation feeds only the vault's cap checks, never
    ///      share pricing (VaultV2 marks totalAssets to live realAssets()). Two guards keep
    ///      VaultV2.deallocateInternal's `require(_caps.allocation > 0)` from stranding adapter state:
    ///      - Dust anchor: a tracked swap always carries a nonzero cost (every buy pulls collateral,
    ///        and minCollateral > 0), so the allocation stays nonzero while anything is tracked and
    ///        drops to zero in the call that prunes the last swap. The 1-unit floor only backs that
    ///        invariant up: deallocate is the only channel that can decrease the allocation, and an
    ///        allocation at zero with a swap tracked could never be reported again.
    ///      - Zero-mirror no-op: at a zero mirror nothing is tracked, so only value the vault never
    ///        accounted for can be present — ghost-swap proceeds or donations. The vault rejects any
    ///        report at zero allocation, so return an EMPTY ids array: the per-id loop is skipped,
    ///        the action (escrow claim / sweep / proceeds forwarding) still commits, and the mirror
    ///        is left untouched so it stays in lockstep with the vault. Verified against Morpho
    ///        VaultV2 (main): deallocateInternal performs no non-empty / id-match validation on the
    ///        returned ids, so an empty array is a safe no-op; forceDeallocate routes through the
    ///        same function.
    ///      Reverts SwapCoreReentrant() while SwapCore is mid-call, as _realAssets() does: a report
    ///      from a token-transfer callback would commit a forward of a payout that has not landed.
    function _reportAllocation() internal returns (bytes32[] memory ids, int256 change) {
        // lastReportedAllocation mirrors the vault's caps[adapterId].allocation
        if (lastReportedAllocation == 0 && _swapIds.length == 0) {
            return (new bytes32[](0), int256(0));
        }
        if (swapCore.isLocked()) revert SwapCoreReentrant();
        uint256 newValue = totalCostBasis;
        if (newValue == 0 && _swapIds.length > 0) newValue = 1;
        change = _allocationDelta(newValue);
        ids = new bytes32[](1);
        ids[0] = adapterId;
    }

    /// @dev Marks a settled swap's recorded payout forwarded and returns the amount the caller
    ///      must transfer to the vault, or 0 if it was already forwarded. SwapCore never zeroes
    ///      settlementPayouts, so the marker is what makes the forward exactly-once.
    ///      Callers must pass a TRACKED settled id. Invariant: a tracked settled swap's unforwarded
    ///      payout is still held in this adapter's balance — it arrived at settlement, ACTION_SWEEP
    ///      refuses while such a swap is tracked, and every other outflow is the current action's
    ///      own balance delta. An untracked id has no such guarantee, and forwarding it could pay
    ///      out another swap's proceeds.
    function _takeSettledPayout(bytes32 swapId) internal returns (uint256 payout) {
        if (_payoutForwarded[swapId]) return 0;
        _payoutForwarded[swapId] = true;
        payout = swapCore.settlementPayouts(swapId);
    }

    /// @dev True if swapId currently occupies a slot in _swapIds.
    function _isTracked(bytes32 swapId) internal view returns (bool) {
        return _swapIds.length > 0 && _swapIds[_swapIdIndex[swapId]] == swapId;
    }

    /**
     * @dev Removes a swapId from _swapIds via swap-and-pop. No-op for untracked ids:
     *      recovery actions (settle, early exit, escrow claim) legitimately resolve
     *      adapter-owned swaps that were never tracked — ghosts, bought by a third party
     *      with onBehalfOf = adapter or transferred in — or already pruned via
     *      ACTION_REMOVE_SETTLED, and must commit rather than revert for them.
     *      ACTION_REMOVE_SETTLED, where an untracked id is a caller error, checks
     *      tracking explicitly before calling.
     */
    function _removeSwapId(bytes32 swapId) internal {
        if (!_isTracked(swapId)) return;
        uint256 index = _swapIdIndex[swapId];
        uint256 lastIndex = _swapIds.length - 1;
        if (index != lastIndex) {
            bytes32 lastSwap = _swapIds[lastIndex];
            _swapIds[index] = lastSwap;
            _swapIdIndex[lastSwap] = index;
        }
        _swapIds.pop();
        delete _swapIdIndex[swapId];
        totalTrackedSwaps--;
        // Every path that resolves a swap (settle, early exit, escrow claim, prune) ends here.
        totalCostBasis -= _costBasis[swapId];
        delete _costBasis[swapId];
        emit SwapRemoved(marketId, swapId);
    }
}
