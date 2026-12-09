// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.34;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "../interfaces/morpho/IAdapter.sol";
import "../interfaces/morpho/IVaultV2.sol";
import "../../interfaces/ISwapCore.sol";
import "../../interfaces/Types.sol";

/**
 * @title KairosMarketAdapter
 * @notice Adapter for Morpho Vault V2 to allocate funds to a single Kairos IRS market as LP
 * @dev Implements the IAdapter interface expected by Morpho Vault V2.
 *      Each adapter instance is scoped to exactly one Kairos market (immutable marketId).
 *      Deploy one adapter per (vault, market) pair via KairosMarketAdapterFactory.
 *      This ensures Morpho caps operate at per-market granularity.
 *
 * WARNING: Do NOT set this adapter as the vault's liquidity adapter via
 *          setLiquidityAdapterAndData(). This adapter is incompatible with the
 *          auto-allocate/deallocate path used by VaultV2's enter()/exit() flows.
 *          Calls from that path will revert with NotManualAllocation().
 *          Use manual allocator calls (vault.allocate / vault.deallocate) instead.
 *
 * WHITELIST / PERMISSIONING MODEL (read before whitelisting this adapter):
 *          allocate() supplies with onBehalfOf = address(this), so SwapCore records and
 *          checks the per-market LP whitelist against the ADAPTER — never against the
 *          vault depositor or the allocator that triggered the allocation. The `sender`
 *          forwarded to allocate() is the Morpho allocator (a privileged vault role), not
 *          the end depositor; it is the wrong principal for per-user gating and is
 *          deliberately unused.
 *
 *          Consequence for market owners: whitelisting this adapter via
 *          SwapCore.setMarketLpWhitelist admits the adapter's entire parent vault as the
 *          economic LP. Every current and future depositor of that vault gains pro-rata LP
 *          exposure to the market WITHOUT being individually whitelisted. The market LP
 *          whitelist gates WHICH VAULT is admitted; it cannot gate WHICH DEPOSITORS are.
 *
 *          If a market requires per-depositor LP permissioning (e.g. KYC), enforce it at
 *          the parent vault's deposit boundary — deploy the vault with Morpho V2 gates
 *          (receiveSharesGate / sendAssetsGate restrict depositors; the share gates also
 *          bound share transfers to the approved set) — and verify that gate config before
 *          whitelisting the adapter. Do NOT expect this adapter to enforce it.
 *
 * WARNING: realAssets() cannot poke. Admit this adapter only on markets whose oracles meet
 *          IPokeable's read-invariance contract (interfaces/External.sol); otherwise a
 *          redemption prices shares off the un-poked quote and leaves the remaining holders
 *          marked at the post-poke one.
 *
 * WARNING: realAssets() fails closed, and that freezes the parent vault. On an occupied book it
 *          reads the base-rate oracle for the fair leg and reverts when that quote is unavailable
 *          or stale. Morpho Vault V2 sums every adapter's realAssets() with no try/catch at the
 *          start of deposit, mint, withdraw, redeem and allocate, and in forceDeallocate's penalty
 *          withdraw, so one such market blocks all of them, idle cash and unrelated adapters
 *          included. A lapse in base-ring pokes of about two days is enough (see
 *          docs/vault-adapter-integration.md). The allocator's deallocate() does not accrue, so
 *          it still works on other adapters; on this one it prices the burn off the same
 *          valuation and waits for this market's oracle.
 *
 * WARNING: Allocation cadence can close forceDeallocate. Every allocate() supplies into the
 *          adapter's single LP position, which extends its profit vest (vestEndTimestamp) to
 *          now + lpProfitVestSeconds for every share and, mid-vest, never raises its anchor
 *          (entryPrice). While the share price is above the anchor and the vest is active,
 *          forceDeallocate reverts with E420. Allocating more often than once per vest window therefore keeps
 *          forceDeallocate closed for as long as that cadence continues, and Vault V2's in-kind
 *          redemption guarantee does not hold over that period. A mid-vest deallocate() burns at
 *          the anchor and forfeits the position's in-window gains to the market's other LPs.
 *          To keep forceDeallocate available, allocate only after vestEndTimestamp or while the
 *          position holds no shares; exit with fullAmount=true before re-entering, since a
 *          partial withdrawal leaves residual shares.
 *
 * Key behaviors:
 * - allocate(): Supplies collateral to the assigned Kairos market as LP
 * - deallocate(): Withdraws collateral or sweeps donated funds (action-type routed)
 * - realAssets(): Returns mark-to-market value of the LP position
 *
 * Data encoding for allocate:
 *   abi.encode(bytes32 marketId, uint256 minSharesOut)
 *   Pass minSharesOut=0 to skip slippage check.
 *
 * Data encoding for deallocate:
 *   - actionType 0 (withdraw):
 *     abi.encode(uint8 actionType, bytes32 marketId, uint256 minCollateralOut, bool fullAmount)
 *     or, to bound the LP shares burned, append a uint256 maxSharesToRedeem:
 *     abi.encode(uint8 actionType, bytes32 marketId, uint256 minCollateralOut, bool fullAmount, uint256 maxSharesToRedeem)
 *     Pass minCollateralOut=0 to skip slippage check. Pass fullAmount=false for partial withdrawal.
 *     Full withdrawal (fullAmount=true) requires assets=0 AND maxSharesToRedeem=0. maxSharesToRedeem=0
 *     (or the 4-field encoding) disables the share-burn cap; it is the amount-mode dual of
 *     minCollateralOut and applies only to partial withdrawals (reverts E418 in SwapCore if
 *     exceeded). A nonzero cap with fullAmount=true is rejected (InvalidData) — a full exit
 *     redeems all shares by definition, so a cap there would be meaningless.
 *   - actionType 1 (sweep):
 *     abi.encode(uint8 actionType)
 *     Sweeps adapter's token balance to vault. Only for donated/accidental transfers.
 *
 * Note: When the vault calls forceDeallocate(), it ultimately calls this adapter's
 * deallocate() function. If collateral is locked in active swaps, the withdrawal will
 * revert. This is intentional - locked collateral cannot be withdrawn until swaps settle.
 * The full-withdrawal *encoding* (fullAmount=true, which requires assets=0) and sweep are
 * blocked via forceDeallocate — full-mode charges Morpho's penalty on assets=0, so it would
 * be a zero-penalty exit.
 *
 * Every withdrawal goes through SwapCore.withdrawCollateralWithValuation: one occupied-book
 * valuation prices the burn, runs the forced-exit guards and reports the post-withdraw value
 * (a second scan does not fit the per-transaction gas cap at the occupancy ceiling). On the
 * permissionless forceDeallocate path SwapCore refuses any exit that would hand the market's
 * other LPs value the vault did not choose to give up: E420 (profit-vest cap binding), E421
 * (liquidation gap open) and E422 (the exit would forfeit more of `assets` than the vault's
 * forceDeallocatePenalty on those same `assets`, floored at 1 ppm). The penalty returns to the
 * vault, but VaultV2 books it only as interest at up to maxRate (shared with the fee recipient
 * and later depositors) while the forfeit hits realAssets() at once, so at a maxRate of zero it
 * never repays the depositors who remain. Curators who rely on the penalty should run a nonzero
 * maxRate (docs/vault-adapter-integration.md). Allocator-driven deallocate() is exempt.
 * E420 clears at vest expiry, which allocations
 * can postpone (see the allocation-cadence warning above). A false E421 (cap-bind signal on a
 * solvent bucket) can last up to one swap term; on a market with bucketInterval > swapTerm /
 * leverage it recurs on ordinary flow, keeping forceDeallocate closed, and exits pay a burn
 * discount. Each guard's basis and the reasoning live on VirtualShareLib.withdraw.
 *
 * What is NOT blocked (by design): a permissionless caller CAN force a near-full exit through
 * a *partial* withdrawal sized to just under the position's full value, leaving a share
 * residual so the position is not fully drained. This is the deliberate Morpho V2 depositor
 * escape hatch and is not treated as a bypass: the forceDeallocate penalty is charged on the
 * requested `assets` (see IVaultV2.forceDeallocate — "caller pays penalty"), so a near-full
 * `assets` pays a near-maximal penalty into the vault; leaving a residual does NOT reduce that
 * penalty, because it keys on `assets`, not on the shares burned or the fullAmount flag. The
 * allocator can re-allocate on the next block to undo the forced exit. (If the curator sets the
 * penalty to zero, the near-full partial is itself a zero-cost exit, so the fullAmount=true block
 * above is cosmetic in that config — it prices the exit only when a non-zero penalty is set.)
 * What the exit may forfeit to the market's other LPs is bounded by that same penalty (E422);
 * at zero, the 1 ppm floor admits only rounding.
 *
 * Last-LP edge case: If this adapter holds all LP shares in the market, partial
 * withdrawals can hit two SwapCore branches that violate the exact-amount return:
 *   - lockedCollateral > 0 → SwapCore retains 1 share and returns < assets
 *   - lockedCollateral == 0 → SwapCore sweeps pool.totalCollateral and may return > assets
 * In partial mode, deallocate() reverts with UnexpectedWithdrawalAmount in both cases to
 * preserve the vault's exact-pull invariant and prevent stranded surplus on the adapter.
 * Callers holding all of pool.totalShares should either (a) request at most
 * (totalShares - 1) shares worth, or (b) use fullAmount=true to redeem the entire
 * position. The 1-share residual from the locked-collateral branch self-resolves once
 * all swaps in the market settle.
 *
 * For buyer positions (buySwap/makePayment), use the separate KairosBuyerAdapter.
 *
 * @custom:security realAssets() walks the market's whole occupied book, and VaultV2 reads every
 *                  adapter's realAssets() on each deposit, mint, withdraw, redeem, allocate and
 *                  forceDeallocate penalty. The cost grows with the market's occupancy and sums
 *                  across a vault's Kairos adapters, paid by every depositor, so a busy market
 *                  can push the whole vault past the per-transaction gas cap. Size a vault by the
 *                  sum of its markets' occupancy ceilings (docs/vault-adapter-integration.md);
 *                  MarketAdapterOccupancyGasBudget carries the measured fit points.
 */

contract KairosMarketAdapter is IAdapter {
    using SafeERC20 for IERC20;

    // ============ Constants ============

    uint256 private constant WAD = 1e18;

    /// @notice Pool share-price floor. MUST match Utils.MIN_SHARE_PRICE in SwapCore.
    /// @dev A pool whose share price sits at this floor has more outstanding shares than its
    ///      collateral can back (the dead-share regime). allocate() refuses such pools.
    ///      Mirrored here as a constant because Utils.MIN_SHARE_PRICE is library-internal.
    uint256 private constant MIN_SHARE_PRICE = 1e12;

    /// @notice Reciprocal of the co-LP share-rounding leak allocate() tolerates, as a fraction of
    ///         `assets`. Allocate is ALLOCATOR-DRIVEN (trusted) and its check keys on the minted share
    ///         COUNT, so a tight bound would refuse small honest allocations on ordinary pools; the
    ///         gating role is the control, so it stays loose at 1/1000. The permissionless withdraw
    ///         twin lives in SwapCore (VirtualShareLib.withdraw: the vault's forceDeallocatePenalty,
    ///         floored at 1 ppm).
    uint256 private constant MAX_ALLOCATE_ROUNDING_LEAK_DENOM = 1_000;

    /// @notice Adapter type identifier for distinguishing LP from Buyer adapters
    string public constant ADAPTER_TYPE = "LP";

    /// @notice Action type for withdraw (deallocate, partial: permissionless, full: allocator/sentinel only) - withdraws LP collateral
    uint8 public constant ACTION_WITHDRAW = 0;

    /// @notice Action type for sweep (deallocate, allocator/sentinel only) - sweeps adapter token balance to vault
    ///         and re-syncs the reported allocation to the exact mark (with assets = 0 it is a pure re-mark).
    ///         Recovered tokens are socialized across all vault depositors via share price.
    ///         Donated tokens are NOT included in _realAssets() (only LP shares are counted),
    ///         so they do not affect allocation accounting or vault share pricing until swept.
    ///         Executes at a zero vault allocation too: with no shares held _reportAllocation
    ///         returns an empty ids array, so VaultV2.deallocateInternal's per-id loop — which
    ///         holds the `caps[id].allocation > 0` check — is skipped entirely.
    uint8 public constant ACTION_SWEEP = 1;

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

    /// @notice The Kairos market this adapter is scoped to
    bytes32 public immutable marketId;

    // ============ State ============

    /// @notice The last position value reported to the vault via `change`.
    /// @dev Kept in sync with the vault's `caps[adapterId].allocation`: every report returns
    ///      `change = newValue - lastReportedAllocation`. An allocate reports the position after the
    ///      mint and a deallocate the position after the burn, each at its own fold's reported-mark bound:
    ///      equal to the exact mark within the netting margin on a netted book, above it by the
    ///      bracket on a bracketed one, never below it (VirtualShareLib.withdraw). A sweep reports
    ///      the exact mark. So the vault's caps, checked against this number, can bind early on a
    ///      bracketed book but never late. A sweep does not unblock a capped top-up: the next
    ///      allocate reports the post-mint bound whatever the allocation held before, so the top-up
    ///      stays blocked until the bracket clears or the curator raises the cap. The NAV Morpho
    ///      accrues on is read from realAssets() and is never stale.
    uint256 public lastReportedAllocation;

    // ============ Errors ============

    error OnlyParentVault();
    error ZeroAmount();
    error InvalidData();
    error InvalidActionType(uint8 actionType);
    error SlippageExceeded();
    error MarketIdMismatch();
    error AllocationOverflow();
    error FullAmountNotAllowedViaForceDeallocate();
    error SweepNotAllowedViaForceDeallocate();
    error NotManualAllocation();
    error UnexpectedWithdrawalAmount(uint256 withdrawn, uint256 expected);
    /// @dev The market's pool was wiped to zero collateral by adverse settlement while LP
    ///      shares remain outstanding. Those shares are worthless but un-burned, so a fresh
    ///      allocation would be priced at the MIN_SHARE_PRICE floor and forced to share its
    ///      collateral with the dead shares. Refuse to allocate; recovery is a deliberate
    ///      manual decision, not something this vault adapter should do unattended.
    error WipedPoolWithDeadShares();
    /// @dev An allocation minted so few LP shares that the floored-mint remainder, donated to the
    ///      market's OTHER LPs, could exceed MAX_ALLOCATE_ROUNDING_LEAK_DENOM of `assets`. SwapCore mints
    ///      floor(assets * WAD / mintPrice) shares for the full `assets` and sweeps the sub-share
    ///      remainder into the pool, lifting every share's price. The adapter's own new shares
    ///      recapture their pro-rata part for the vault; only the co-LP-owned fraction actually
    ///      leaves it. On a normal-sized allocation that remainder is a negligible fraction of
    ///      `assets`, but a coarse allocation (just under a whole-share multiple) into a pool whose
    ///      share price has been seasoned very high can donate up to a co-LP share of one raw-share
    ///      value. allocate() is triggered by the (trusted) vault allocator, not the end depositor,
    ///      and the decoded minSharesOut is a share-COUNT floor that cannot see this value loss (the
    ///      fair quote is itself already floored to the same share count).
    ///
    ///      The test is PRICE-FREE by design. The floored mint discards a remainder
    ///      `R = assets - sharesReceived * mintPrice / WAD` that is strictly below
    ///      `assets / (sharesReceived + 1)`: `sharesReceived = floor(assets * WAD / mintPrice)` gives
    ///      `assets < (sharesReceived + 1) * mintPrice / WAD`, which rearranges to
    ///      `R < assets / (sharesReceived + 1)`. So the co-LP-owned slice of that remainder is below
    ///      `assets * othersShares / ((sharesReceived + 1) * preExistingShares)`. Failing closed on
    ///      that bound needs neither the mint price nor any share price — crucially, it never
    ///      mistakes SwapCore's deliberate mint-vs-fair pricing spread (mints happen at the
    ///      accrued-only UPPER bound, which legitimately exceeds the fair mark when the book
    ///      projects an LP loss) for a rounding leak, so normal active-market allocations are never
    ///      DoS'd. Reject iff `MAX_ALLOCATE_ROUNDING_LEAK_DENOM * othersShares > (sharesReceived + 1) *
    ///      preExistingShares`. Sized allocations (many shares minted), sole-LP pools (othersShares
    ///      == 0) and the 1:1 first deposit all pass. Deposit-side counterpart of SwapCore's E422
    ///      forced-exit leak check, bounded looser because it is allocator-gated, not permissionless.
    error AllocateValueLeak(uint256 sharesReceived, uint256 othersShares);

    // ============ Events ============

    event Allocated(bytes32 indexed marketId, uint256 assets, uint256 sharesReceived);
    event Deallocated(bytes32 indexed marketId, uint256 assets, uint256 sharesBurned);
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
     * @param _marketId The Kairos market this adapter is scoped to
     */
    constructor(address _parentVault, address _swapCore, address _asset, bytes32 _marketId) {
        parentVault = _parentVault;
        swapCore = ISwapCore(_swapCore);
        asset = IERC20(_asset);
        marketId = _marketId;
        // Generate adapter ID matching Morpho's convention
        // This allows caps to be set using idData = abi.encode("this", address(this))
        adapterId = keccak256(abi.encode("this", address(this)));
        // Approve vault to pull tokens on deallocate (VaultV2 uses safeTransferFrom)
        IERC20(_asset).safeIncreaseAllowance(_parentVault, type(uint256).max);
        // Approve SwapCore to pull tokens on allocate (supplyCollateral uses safeTransferFrom)
        IERC20(_asset).safeIncreaseAllowance(_swapCore, type(uint256).max);
    }

    // ============ IAdapter Implementation ============

    /**
     * @notice Allocate assets to a Kairos market
     * @dev Reverts with WipedPoolWithDeadShares if the market pool is priced at the
     *      MIN_SHARE_PRICE floor with outstanding LP shares (poolCollateral * WAD <
     *      poolShares * (MIN_SHARE_PRICE + 1), matching SwapCore's truncated integer share
     *      price). This is a tail state — a pool only reaches it when
     *      adverse settlement (e.g. a corrupted oracle read, or correlated mass expiry in a
     *      thin/high-leverage market) drains its collateral while shares remain un-burned.
     *      SwapCore leaves the shares in place and would price a fresh deposit at the floor, so
     *      the dead shares would capture part of any new collateral. The check is on the
     *      collateral/shares ratio, not collateral == 0, so it cannot be bypassed by seeding
     *      dust collateral (a dust seed mints proportionally many floor-priced shares and the
     *      pool stays at the floor). The adapter refuses rather than letting the vault subsidise
     *      dead shares unattended; reviving such a market is a deliberate manual decision.
     *      Extends the profit vest on the whole position; allocating mid-vest keeps
     *      forceDeallocate closed (see the allocation-cadence warning in the contract docs).
     * @param data ABI-encoded (bytes32 marketId, uint256 minSharesOut). Pass minSharesOut=0 to skip slippage check.
     * @param assets Amount of underlying asset to allocate
     * @param selector Function selector from the vault's external call (must be allocate; reverts for deposit/mint)
     * @param sender Morpho allocator that triggered the allocation — a privileged vault role, NOT the end
     *               depositor. Deliberately unused; per-user LP gating belongs at the vault deposit boundary,
     *               not here. See the WHITELIST / PERMISSIONING MODEL note in the contract-level docs.
     * @return ids Array containing the adapterId
     * @return change Allocation delta: the position after the mint at the supply fold's reported-mark bound,
     *                minus the last report (see lastReportedAllocation)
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

        // data = abi.encode(bytes32 marketId, uint256 minSharesOut)
        // Pass minSharesOut=0 to skip slippage check.
        if (data.length != 64) revert InvalidData();
        (bytes32 decodedMarketId, uint256 minSharesOut) = abi.decode(data, (bytes32, uint256));

        // Enforce market scoping — adapter only operates on its assigned market
        if (decodedMarketId != marketId) revert MarketIdMismatch();

        // Refuse allocation into a pool priced at the dead-share floor. After adverse
        // settlement drains a pool's collateral, its shares are NOT burned — they remain as
        // worthless dead claims. SwapCore only blocks floor-priced deposits while active swaps
        // exist (lockedCollateral > 0); once the pool is idle it accepts a deposit at the
        // MIN_SHARE_PRICE floor, letting the dead shares siphon part of the fresh collateral.
        //
        // Detect the floor from raw pool metrics (a pure storage read — robust even when the
        // reference oracle, whose failure typically causes the wipe, is reverting).
        //
        // Match SwapCore's INTEGER share price exactly. For an idle pool it computes
        //   sharePrice = max(MIN_SHARE_PRICE, floor(poolCollateral * WAD / poolShares))
        // and mints fresh deposits at the floor whenever that equals MIN_SHARE_PRICE, i.e.
        //   floor(poolCollateral * WAD / poolShares) <= MIN_SHARE_PRICE
        //     ⟺ poolCollateral * WAD < poolShares * (MIN_SHARE_PRICE + 1).
        // The strict `<` against (MIN_SHARE_PRICE + 1) is load-bearing: a `<=` against
        // MIN_SHARE_PRICE would miss the truncation band just above the rational boundary, where
        // the floored on-chain price is still MIN_SHARE_PRICE and a deposit would mint at the
        // floor. This form also closes the `poolCollateral == 0` dust-seed bypass — seeding 1 wei
        // mints ~1e6 dead-priced shares, so the pool stays at the floor.
        //
        // An automated vault cannot tell a benign single-wipe from a seeded trap, so it must not
        // allocate here — reviving the market is a deliberate manual action.
        (uint256 poolShares, uint256 poolCollateral, ) = swapCore.getPoolMetrics(marketId);
        if (poolShares > 0 && poolCollateral * WAD < poolShares * (MIN_SHARE_PRICE + 1)) {
            revert WipedPoolWithDeadShares();
        }

        // Get shares before supply
        uint256 sharesBefore = swapCore.getLpShares(marketId, address(this));

        // Vault has already pushed `assets` tokens to this adapter before calling allocate().
        // SwapCore has infinite approval from the constructor, so it can pull directly. The supply
        // also reports the position after the mint off its own fold (see the report below).
        (uint256 sharesReceived, uint256 positionValue) = swapCore.supplyCollateral(marketId, assets, address(this), 0);
        uint256 sharesAfter = sharesBefore + sharesReceived;

        // Slippage protection: revert if fewer shares received than expected
        if (minSharesOut > 0 && sharesReceived < minSharesOut) {
            revert SlippageExceeded();
        }

        // Value-conservation guard (deposit-side twin of SwapCore's E422 check on a permissionless
        // deallocate()). SwapCore mints floor(assets * WAD / mintPrice) shares for the full `assets`
        // and sweeps the sub-share remainder into the pool, lifting every share's price. The
        // adapter's own new shares recapture their pro-rata part for the vault; only the fraction
        // accruing to the market's OTHER LPs actually leaves it. The decoded minSharesOut is a
        // share-COUNT floor and cannot see this value loss — the fair quote is itself already
        // floored to the same count — so a coarse allocation into a pool seasoned to a very high
        // share price can donate up to a co-LP share of one raw-share value.
        //
        // The bound is PRICE-FREE, and deliberately so. The floored mint discards a remainder
        // R = assets - sharesReceived * mintPrice / WAD. Because sharesReceived = floor(assets * WAD /
        // mintPrice) implies assets < (sharesReceived + 1) * mintPrice / WAD, that rearranges to
        // R < assets / (sharesReceived + 1) regardless of the mint price, so the co-LP-owned slice of
        // R is below assets * othersShares / ((sharesReceived + 1) * preExistingShares).
        // Reading no share price is the whole point: SwapCore mints at the accrued-only UPPER bound,
        // which legitimately EXCEEDS the fair mark when the book projects an LP loss. Comparing
        // `assets` to a fair-priced share value would fold that intended pricing spread into the
        // "shortfall" and DoS normal active-market deposits; the share-count bound isolates the
        // pure rounding remainder and never does. Fail closed on the bound:
        //     MAX_ALLOCATE_ROUNDING_LEAK_DENOM * othersShares > (sharesReceived + 1) * preExistingShares.
        // othersShares == 0 (sole LP, incl. the 1:1 first deposit) leaks nothing and passes; a
        // large deposit (many shares minted) passes. Allocator intent does not exempt it — the
        // leaked value is the vault's, owed to its depositors, not the allocator's to forfeit.
        if (sharesReceived != 0) {
            (uint256 poolSharesAfter, , ) = swapCore.getPoolMetrics(marketId);
            uint256 othersShares = poolSharesAfter - sharesAfter;
            if (othersShares != 0) {
                // preExistingShares (= all shares that predate this deposit) is the base the
                // remainder is spread over; it is >= othersShares, so the product never underflows.
                uint256 preExistingShares = poolSharesAfter - sharesReceived;
                if (MAX_ALLOCATE_ROUNDING_LEAK_DENOM * othersShares > (sharesReceived + 1) * preExistingShares) {
                    revert AllocateValueLeak(sharesReceived, othersShares);
                }
            }
        }

        emit Allocated(marketId, assets, sharesReceived);

        // Report the position after the mint at the supply fold's reported-mark bound, so the vault's caps
        // are checked on a re-marked position that never under-states the mark. Reading
        // realAssets() here instead would walk the book a third time in one transaction (the
        // vault's accrual and the supply's fold already did), which does not fit the
        // per-transaction gas cap at the occupancy ceiling.
        (ids, change) = _reportAllocation(positionValue);
    }

    /**
     * @notice Deallocate assets from a Kairos market
     * @dev Will revert if requested amount exceeds available (unlocked) collateral.
     *
     *      Two modes of operation:
     *
     *      **Partial withdrawal** (fullAmount=false, default):
     *      Allocator passes exact `assets` amount. SwapCore returns exactly `assets` tokens.
     *      VaultV2 pulls exactly `assets` from this adapter after deallocate() returns.
     *
     *      **Full withdrawal** (fullAmount=true):
     *      Allocator MUST pass `assets = 0`. SwapCore redeems all LP shares; the realized
     *      amount is non-deterministic (depends on share price, losses, rounding). The adapter
     *      pushes the full `withdrawn` amount to the vault via safeTransfer. The vault's
     *      subsequent pull of 0 is a no-op. Cap accounting is updated via the `change` return.
     *      This avoids the vault's pull reverting when `withdrawn < assets` (loss scenarios).
     *
     * @param data ABI-encoded deallocate parameters (see contract-level docs for encoding per actionType)
     * @param assets Amount of underlying asset the vault will pull. Must be 0 for fullAmount=true and sweep.
     * @param selector Function selector from the vault's external call (must be deallocate or forceDeallocate; reverts for withdraw/redeem)
     * @param sender Original caller (unused)
     * @return ids Array containing the adapterId
     * @return change Mark-to-market allocation delta (newValue - lastReportedAllocation). Usually
     *         negative after a withdrawal, but positive when MtM drift since the last interaction
     *         exceeds the withdrawn amount; on the sweep path it is pure drift, either sign.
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

        if (data.length < 32) revert InvalidData();
        uint8 actionType = abi.decode(data, (uint8));
        uint256 newValue;

        if (actionType == ACTION_WITHDRAW) {
            // Legacy (128 bytes): abi.encode(uint8 actionType, bytes32 marketId, uint256 minCollateralOut, bool fullAmount)
            // Extended (160 bytes): ...as above, plus uint256 maxSharesToRedeem (share-burn cap).
            // Pass minCollateralOut=0 to skip slippage check. Pass fullAmount=false for partial withdrawal.
            // maxSharesToRedeem=0 (or the legacy encoding) disables the share-burn cap; it is the
            // amount-mode dual of minCollateralOut and only binds on partial withdrawals.
            if (data.length != 128 && data.length != 160) revert InvalidData();
            bytes32 decodedMarketId;
            uint256 minCollateralOut;
            bool fullAmount;
            uint256 maxSharesToRedeem;
            if (data.length == 160) {
                (, decodedMarketId, minCollateralOut, fullAmount, maxSharesToRedeem) =
                    abi.decode(data, (uint8, bytes32, uint256, bool, uint256));
            } else {
                (, decodedMarketId, minCollateralOut, fullAmount) =
                    abi.decode(data, (uint8, bytes32, uint256, bool));
            }

            // Enforce market scoping — adapter only operates on its assigned market
            if (decodedMarketId != marketId) revert MarketIdMismatch();

            bool forced = selector == IVaultV2.forceDeallocate.selector;
            // Block fullAmount via permissionless forceDeallocate to prevent penalty bypass
            if (fullAmount && forced) revert FullAmountNotAllowedViaForceDeallocate();

            // Validate: partial requires assets > 0, full requires assets == 0
            if (!fullAmount && assets == 0) revert ZeroAmount();
            if (fullAmount && assets != 0) revert InvalidData();

            // maxSharesToRedeem is a partial-mode (exact-amount) share-burn cap. A full exit
            // redeems all shares by definition, so a cap there is meaningless — reject a nonzero
            // value rather than silently ignore it (avoids a false sense of slippage protection).
            if (fullAmount && maxSharesToRedeem != 0) revert InvalidData();

            // Withdraw from Kairos off ONE occupied-book valuation: it prices the burn, runs the
            // forced-exit guards on the permissionless path (E420-E422, see the contract docs) and
            // reports the position's post-withdraw value for the allocation delta below. The leak
            // a forced exit may hand the market's other LPs is what the forcer pays the vault: its
            // penalty on these same `assets`.
            // Partial (fullAmount=false): pass `assets`, SwapCore returns exactly `assets` tokens.
            // Full (fullAmount=true): pass the `type(uint256).max` sentinel, SwapCore redeems all
            // shares; the realized amount is non-deterministic.
            // Reverts E405 if collateral is locked.
            (uint256 withdrawn, uint256 sharesBurned, uint256 positionValue) = swapCore
                .withdrawCollateralWithValuation(
                    marketId,
                    fullAmount ? type(uint256).max : assets,
                    minCollateralOut,
                    maxSharesToRedeem,
                    forced,
                    forced ? IVaultV2(parentVault).forceDeallocatePenalty(address(this)) : 0
                );
            newValue = positionValue;

            // Partial mode binds the vault's subsequent safeTransferFrom to exactly `assets`.
            // SwapCore's last-LP branches can deviate (retain-1-share returns < assets;
            // no-lock sweep returns pool.totalCollateral, possibly > assets). Either way,
            // a mismatch leaves the vault pulling an amount the withdrawal did not produce and
            // strands tokens on the adapter that _realAssets() does not report until an allocator
            // sweeps them. Fail closed.
            if (!fullAmount && withdrawn != assets) {
                revert UnexpectedWithdrawalAmount(withdrawn, assets);
            }

            // Token transfer strategy depends on withdrawal mode:
            if (fullAmount) {
                // Full withdrawal: adapter pushes realized amount to vault.
                // The vault's subsequent pull of `assets` (= 0) is a no-op.
                // This handles the case where withdrawn < estimate (losses/rounding)
                // without reverting the vault's safeTransferFrom.
                if (withdrawn > 0) {
                    asset.safeTransfer(parentVault, withdrawn);
                }
            }
            // Partial withdrawal: do NOT transfer — VaultV2 pulls exactly `assets`
            // from this adapter via safeTransferFrom after deallocate() returns.
            // The constructor granted the vault infinite approval for this purpose.

            emit Deallocated(marketId, withdrawn, sharesBurned);
        } else if (actionType == ACTION_SWEEP) {
            // data = abi.encode(uint8 actionType) — no additional params
            if (data.length != 32) revert InvalidData();

            // Block sweep via permissionless forceDeallocate
            if (selector == IVaultV2.forceDeallocate.selector) {
                revert SweepNotAllowedViaForceDeallocate();
            }

            // Sweep uses push pattern — vault's safeTransferFrom must be a no-op
            require(assets == 0, "Assets must be zero for sweep");

            // Sweep adapter's token balance to vault. Only for donated/accidental transfers —
            // do NOT use for LP withdrawal proceeds (use ACTION_WITHDRAW instead).
            uint256 swept = asset.balanceOf(address(this));
            if (swept > 0) {
                asset.safeTransfer(parentVault, swept);
            }

            emit Swept(swept);
            newValue = _realAssets();
        } else {
            revert InvalidActionType(actionType);
        }

        // Return the difference between the position's value and the last value reported to the
        // vault. This catches both the withdrawal AND any drift in position value since the last
        // interaction, keeping the vault's caps[id].allocation in sync with the adapter's real
        // position. The withdraw path reports the burn fold's own post-withdraw reported-mark bound; see
        // VirtualShareLib.withdraw for how it relates to _realAssets().
        (ids, change) = _reportAllocation(newValue);
    }

    // ============ View Functions ============

    /**
     * @notice Returns the current mark-to-market value of the LP position
     * @return assets Total value in underlying asset terms
     */
    function realAssets() external view override returns (uint256 assets) {
        return _realAssets();
    }

    /**
     * @notice Returns the LP shares held in a specific market
     * @param _marketId The Kairos market ID (must match this adapter's market)
     */
    function sharesInMarket(bytes32 _marketId) external view returns (uint256) {
        if (_marketId != marketId) revert MarketIdMismatch();
        return swapCore.getLpShares(_marketId, address(this));
    }

    /**
     * @notice Returns the burn-priced value of the adapter's whole position in a specific market
     * @dev    Delegates to `swapCore.getLpValue`, which applies the profit-vest cap
     *         when active. Includes the one share the last-LP guard retains while the
     *         adapter is the sole LP of a pool with locked collateral, so an immediate
     *         full withdrawal can pay one share's value less (and is subject to the
     *         available-collateral guard). Rounds down; `Views.previewWithdraw` gives the
     *         exact payout of a given withdrawal.
     * @param _marketId The Kairos market ID (must match this adapter's market)
     */
    function valueInMarket(bytes32 _marketId) external view returns (uint256) {
        if (_marketId != marketId) revert MarketIdMismatch();
        return swapCore.getLpValue(_marketId, address(this));
    }

    /**
     * @notice Returns the available (unlocked) liquidity in a specific market
     * @param _marketId The Kairos market ID (must match this adapter's market)
     */
    function availableLiquidityInMarket(bytes32 _marketId) external view returns (uint256) {
        if (_marketId != marketId) revert MarketIdMismatch();
        return swapCore.totalLPAvailableCollateral(_marketId);
    }

    // ============ Internal Functions ============

    /// @dev Returns the mark-to-market value of the LP position (used as the adapter's reported NAV
    ///      and for the allocate/deallocate delta calculation).
    ///      Uses SwapCore.getVirtualSharePrice(marketId, Conservative) which virtually settles expired
    ///      unsettled swaps (preventing distorted pricing during the expired-unsettled window) AND
    ///      caps the mark at the accrued-only floor — min(fair, accrued-only). This keeps the
    ///      reported NAV within the immediately-executable liquidation floor: a swap that has
    ///      become pool-side liquidatable but is not yet liquidated is valued on its accrued P&L
    ///      — the same basis as the liquidation trigger — so its still-favourable projected leg
    ///      cannot inflate the vault's redeemable NAV. The floor's slack is bounded by the
    ///      liquidator reward (the trigger fires at netObligation >= backing - reward while
    ///      liquidation removes the full backing) plus bucket-aggregation averaging. Without this
    ///      cap, a Morpho-style vault could serve a redemption from idle cash at the optimistic
    ///      active-bucket mark before liquidation crystallizes the loss, letting a fast
    ///      shareholder exit at an inflated price and socialize the crystallized loss onto the
    ///      remaining shareholders.
    ///      The floor keeps projected *losses* (via the min with the fair price) so loss-making
    ///      positions are not overstated. Projected *gains* are withheld pool-wide whenever the
    ///      book's net projection is positive — not only on liquidation-vulnerable positions —
    ///      which is what guarantees the floor without per-swap liquidation checks; the cost is
    ///      that vault NAV recognizes projected gains only as they accrue (income smoothing on
    ///      top of Morpho's own maxRate cap).
    ///      This conservatism is deliberately scoped to the adapter/vault surface —
    ///      the pool's own getPoolSharePrice and the direct-LP withdrawal path stay on the fair mark,
    ///      so direct-LP economics (deposit/withdraw pricing) are unchanged.
    ///      Note: the underlying view does not call rateIndex.update(). For expired unsettled
    ///      buckets with no recent snapshots, the oracle index is extrapolated from stale data, which may
    ///      cause minor MtM drift. For Cumulative oracles the linear extrapolation underestimates compound
    ///      growth, slightly undervaluing the floating leg. Drift is bounded by bucket collateral and
    ///      corrected at next on-chain interaction (supply/withdraw/settlement).
    ///
    ///      DELIBERATELY NOT profit-vest-capped:
    ///      the vest cap answers "what can this LP realize on an *immediate* exit" — the right
    ///      question for the WITHDRAWAL path (`SwapCore.getLpValue` / `withdrawCollateral`,
    ///      which stay capped), but the WRONG basis for valuing the position as backing for
    ///      *vault* shares. The cap lifts at vest expiry, so it is a withdrawal restriction, not a
    ///      value impairment; mirroring it into NAV under-reported fair value and let new vault
    ///      depositors mint against the temporarily capped NAV, diluting existing holders of
    ///      pre-existing LP profit once the cap lifted.
    ///      Not mirroring the vest cap into NAV removes that deposit-ordering dilution; Morpho's
    ///      own maxRate accrual cap (accrueInterestView) provides the anti-NAV-jump smoothing.
    ///      (The accrued-only liquidation floor described above is a separate cap: it withholds
    ///      unaccrued projected *gains*, not the vest surplus, so it does not reintroduce the
    ///      vest-cap dilution — though it carries a milder analog, since vault depositors mint
    ///      against the accrued-only mark while net projection is positive.)
    ///
    ///      The withheld settlement reserve is deducted here on purpose (NAV stays continuous across
    ///      the early exit or liquidation that books it; surfacing the claim would create a jump a
    ///      depositor could sandwich, and the booking liquidation is permissionless). Consequence: a
    ///      vault deposit made while a reserve is draining mints against the deducted mark and takes
    ///      a share of the pending drip from the incumbent vault shares. That dilution is accepted as
    ///      the cheaper exposure; closing it belongs at the vault's deposit boundary (a
    ///      receiveSharesGate reading ISwapCore.vestingOutstanding), which this adapter cannot hook.
    ///
    ///      Because NAV is not vest-capped (>= the vest-capped immediate-exit value while the cap
    ///      binds), a forced exit during the vest window would realize the capped value and book
    ///      that surplus as a loss. SwapCore refuses that permissionless path (E420) while the cap
    ///      binds, so only the allocator can realize it — and it should not full-exit at a loss
    ///      mid-vest. A full allocator deallocate mid-vest still correctly books the forfeited
    ///      surplus (exiting early genuinely forfeits it).
    function _realAssets() internal view returns (uint256 assets) {
        Types.LpPosition memory pos = swapCore.getLpPosition(marketId, address(this));
        if (pos.shares > 0) {
            uint256 sharePrice = swapCore.getVirtualSharePrice(marketId, Types.PriceMode.Conservative);
            assets = Math.mulDiv(pos.shares, sharePrice, WAD);
        }
    }

    /// @dev Builds the (ids, change) tuple both report sites return to the vault. Two guards keep
    ///      VaultV2.deallocateInternal's `require(caps[id].allocation > 0)` from stranding the
    ///      position. Matches KairosBuyerAdapter._reportAllocation, whose predicate is "a swap is
    ///      still tracked"; here it is "LP shares are still held".
    ///
    ///      - Dust anchor: while shares are still held, a zero revaluation is reported as 1 base
    ///        unit. A partial exit leaving a residual worth under one base unit floors to zero, and
    ///        deallocate is the only channel that can lower the vault's allocation — so the mirror
    ///        would reach zero with exposure outstanding and every later deallocate would revert
    ///        ZeroAllocation. The residual shares could not be burned and tokens landing on the
    ///        adapter could not be swept. Allocate lifts it again, but a curator winding the
    ///        absolute cap to zero during a wind-down (the very situation that produces the dust
    ///        residual) closes that door too, and the position is stranded for good. The anchor
    ///        keeps the reporting channel open for the position's whole lifecycle and releases
    ///        (change = -1) in the same call that burns the last share.
    ///        The 1-unit overstatement is safe on both axes: allocation feeds only the vault's cap
    ///        checks, never share pricing (VaultV2 marks totalAssets to live realAssets()), and it
    ///        errs toward caps binding EARLY, the same direction as every other bound reported
    ///        here. Same species as ERC4626 virtual shares — a dust value that keeps a guard from
    ///        binding in a degenerate state.
    ///
    ///      - Zero-mirror no-op: at a zero mirror with no shares held, nothing the vault accounts
    ///        for is present — only donations, or proceeds of a position already written off. The
    ///        vault rejects any report at zero allocation, so return an EMPTY ids array: its per-id
    ///        loop is skipped, the action (sweep, withdrawal) still commits, and the mirror is left
    ///        untouched so it stays in lockstep. Without this a donation arriving after a clean
    ///        full exit would be unsweepable.
    ///
    ///      Neither guard recovers an adapter that is ALREADY at a zero mirror with shares held:
    ///      the anchor prevents that state, it cannot undo it, and the no-op deliberately does not
    ///      fire while exposure is outstanding (reporting nothing there would desync the mirror).
    ///      Adapters are immutable, so previously deployed ones keep the old behaviour regardless.
    function _reportAllocation(uint256 newValue) internal returns (bytes32[] memory ids, int256 change) {
        bool holdsShares = swapCore.getLpShares(marketId, address(this)) > 0;
        if (lastReportedAllocation == 0 && !holdsShares) {
            return (new bytes32[](0), int256(0));
        }
        if (newValue == 0 && holdsShares) newValue = 1;
        change = _allocationDelta(newValue);
        ids = new bytes32[](1);
        ids[0] = adapterId;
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

}
