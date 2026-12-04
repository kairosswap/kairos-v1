// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { Types } from "../interfaces/Types.sol";

/**
 * @title SwapEvents
 * @notice Event definitions for the SwapCore contract
 * @dev Inherited by SwapCore to keep event declarations in a single file
 */
contract SwapEvents {
    event MarketCreated(
        bytes32 indexed marketId,
        address indexed creator,
        address referenceRateOracle,
        address baseSwapRateOracle,
        address indexed swapToken,
        uint64 leverageMultiplier,
        uint32 swapTerm,
        Types.RateType rateType,
        bytes32 correspondingMarketId
    );

    /// @dev `sharePrice` is the burn mark returned by `VirtualShareLib.quoteDeposit` as `anchorPrice`
    ///      (vesting-deducted; the leg `poolMintAndAnchorPrices` also returns); `mintPrice` is the
    ///      same call's undeducted mint leg, and is what the shares were actually minted at
    ///      (amount/sharesMinted). `mintPrice >= sharePrice`
    ///      is pinned by MintBurnPriceTable.t.sol. The two are equal in several ordinary states, so a
    ///      gap between them is not by itself a signal — see that suite for the per-regime table.
    event CollateralSupplied(
        bytes32 indexed marketId,
        address indexed onBehalfOf,
        address caller,
        uint256 amount,
        uint256 sharesMinted,
        uint256 sharePrice,
        uint256 mintPrice,
        uint256 entryPrice,
        uint64 vestEndTimestamp
    );

    event CollateralTokenWithdrawn(
        bytes32 indexed marketId,
        address indexed onBehalfOf,
        address caller,
        address receiver,
        uint256 amount,
        uint256 sharesRedeemed,
        uint256 sharePrice,
        bool capApplied
    );

    /// @dev Emitted when an early exit diverts a NAV crystallization into the market's vesting
    ///      reserve, so the settlement jump can't be captured JIT. No tokens move: `amount` stays in
    ///      pool.totalCollateral. The withholding is applied by `VirtualShareLib.deductVesting`,
    ///      whose only consumers are `computeVirtualSharePrice`, `poolSharePrice`, and the burn legs
    ///      of the fused fold (the anchor price of `poolMintAndAnchorPrices` / `quoteDeposit` and
    ///      the position values `withdraw` and `quoteDeposit` report) — the mint leg and every other
    ///      read are undeducted. `amount` is what was actually booked, which `_bookVesting` clamps to the
    ///      un-withheld collateral. It decays to zero by `dripEnd`; a later crystallization re-bases
    ///      the schedule, so this event's `dripEnd` can be superseded.
    event EarlyExitValueVested(
        bytes32 indexed marketId,
        bytes32 indexed swapId,
        uint256 amount,
        uint64 dripEnd
    );

    /// @dev Emitted when a buyer-side liquidation diverts a NAV crystallization into the market's
    ///      vesting reserve. The forced settlement realizes the full buyer collateral into the pool,
    ///      beyond the swap's fair mark; `amount` is that excess as actually booked. No tokens move —
    ///      see EarlyExitValueVested for which reads the withholding reaches, the booking clamp, and
    ///      the re-basing caveat. Decays to zero by `dripEnd` (the swap's original expiry, or the
    ///      later horizon when blending with a live reserve).
    event LiquidationValueVested(
        bytes32 indexed marketId,
        bytes32 indexed swapId,
        uint256 amount,
        uint64 dripEnd
    );

    /// @dev Emitted whenever a market's live buy-rate limit changes: a nonzero createMarket value, an
    ///      immediate set (tightening, enabling, or re-setting the live value, which cancels a queued
    ///      loosening), and the promotion of a queued loosening at or after its eta (lazily, by the
    ///      next buy or setter call on the market). 0 = disabled. See Types.BuyRateLimit.
    event BuyRateLimitSet(bytes32 indexed marketId, uint64 maxWad);

    /// @dev Emitted when a looser buy-rate limit (0 = disabled) is queued. It is live from `eta`; the
    ///      promotion emits BuyRateLimitSet, unless superseded by a later Set or Queued.
    event BuyRateLimitQueued(bytes32 indexed marketId, uint64 maxWad, uint64 eta);

    /// @dev Emitted once per side at createMarket when the early-exit payout cap is on; absent means
    ///      off. Immutable. See SwapCore.earlyExitGainCapped.
    event EarlyExitGainCapped(bytes32 indexed marketId);

    /// @dev Emitted when `_bookVesting`'s solvency clamp withheld less than the full crystallization
    ///      jump (pool underwater, `totalCollateral < live` reserve). `clipped` is the unwithheld
    ///      shortfall, which stays in pool NAV; `booked` is the portion that entered the reserve. No
    ///      tokens move — observational only, and the sole event when the jump is fully clipped
    ///      (`booked == 0`, no *Vested event fires).
    event SettlementVestingClipped(
        bytes32 indexed marketId,
        bytes32 indexed swapId,
        uint256 clipped,
        uint256 booked,
        bool isLiquidation
    );

    event SwapCreated(
        bytes32 indexed marketId,
        bytes32 indexed swapId,
        address indexed onBehalfOf,
        address caller,
        uint256 notionalAmount,
        uint256 buyerCollateral,
        uint256 poolCollateralBacking,
        int256 swapRate,
        int256 baseRate,
        uint256 entryTimestamp,
        uint256 entryFloatingIndex,
        uint256 utilFee,
        uint256 riskPremium,
        uint32 swapTerm,
        uint8 rateType,
        uint256 protocolFee,
        uint256 liquidationBounty
    );

    /// @notice Emitted when a swap is closed (normal expiry, early exit, or liquidation).
    /// @dev `floatingPayment` / `fixedPayment` are an UNSIGNED, PARTIAL leg breakdown kept for
    ///      display only — they are NOT a complete realized-closeout decomposition:
    ///        - They carry magnitude only (the sign of a leg, possible under negative rates, is dropped).
    ///        - For early exits they reflect the ELAPSED accrued legs only; the projected remaining-term
    ///          component that can drive `amountSettled` is folded into `amountSettled`, not these fields.
    ///        - They are emitted as 0 for liquidations.
    ///      Do NOT compute `fixedPayment - floatingPayment` to recover realized PnL. For the realized
    ///      transfer use `netSettlement` (signed) or `amountSettled` + `netRecipient`; for the signed
    ///      realized rate use `floatingRate`.
    ///
    ///      `lpCollateralReleased` is the GROSS locked LP backing cleared for the swap — it equals the
    ///      `pool.lockedCollateral` reduction, NOT the net collateral LPs retain. When the pool pays out
    ///      (`netRecipient == 1`) the payout is funded from this backing: net LP retention is
    ///      `lpCollateralReleased - amountSettled - liquidatorReward` (for a pool-side liquidation the
    ///      liquidator reward also comes out of it, leaving LPs zero).
    ///      `buyerCollateralReleased` is what was actually TRANSFERRED to the buyer, so 0 does NOT imply
    ///      escrow. It is 0 in three distinct cases: every buyer-side liquidation (a real total loss);
    ///      a zero entitlement — collateral fully consumed with nothing left to return, which at normal
    ///      expiry additionally requires `liquidationIncentive == 0`, since a prefunded bounty is always
    ///      returned at expiry (so this is not a routine state); and a transfer that failed and was
    ///      escrowed instead (see `BuyerTransferFailed` / `escrowedCollateral`). Only the third is
    ///      recoverable, so round-trip P&L computed as `buyerCollateralReleased - buyerCollateral`
    ///      understates a blacklisted recipient until they claim, while reading the same 0 correctly
    ///      for a liquidated buyer.
    /// @param netSettlement Signed realized net settlement transfer from the buyer's perspective, in swap
    ///        token decimals: positive = net tokens paid to the buyer (pool → buyer), negative = net tokens
    ///        taken from the buyer (buyer → pool), 0 = no net transfer. Magnitude equals `amountSettled`;
    ///        the sign is `netRecipient`. Defined for every closure type, so consumers can reconstruct the
    ///        realized closeout without (mis)decomposing the leg fields above.
    /// @param liquidatorReward Tokens actually transferred to the liquidator, in swap token decimals.
    ///        0 for non-liquidation closures (at normal expiry the prefunded bounty is returned to the
    ///        buyer, not paid out). BUYER-SIDE liquidation: the prefunded `liquidationBounty` (funded by
    ///        the buyer at entry, never part of `amountSettled`). POOL-SIDE liquidation: the incentive
    ///        carved out of the gross LP backing, i.e. `lpCollateralReleased - amountSettled` — the pool's
    ///        gross outflow is `amountSettled + liquidatorReward`.
    event SwapClosed(
        bytes32 indexed marketId,
        bytes32 indexed swapId,
        address indexed onBehalfOf,
        address caller,
        uint8 closureType, // 0 = expired, 1 = earlyExit, 2 = liquidated
        uint256 buyerCollateralReleased, // 0 when nothing was transferred: buyer-side liquidation, zero entitlement, or an escrowed payout — see notice above
        uint256 lpCollateralReleased, // GROSS locked backing cleared (== pool.lockedCollateral reduction), not net LP retention — see notice above
        uint256 amountSettled,
        uint256 totalPaymentsMade,
        uint8 netRecipient, // 0 = LP receives, 1 = buyer receives
        uint256 floatingPayment, // UNSIGNED accrued-leg magnitude; partial/display-only — see notice above
        uint256 fixedPayment, // UNSIGNED accrued-leg magnitude; partial/display-only — see notice above
        uint256 earlyExitFee, // early exit only, else 0. Buyer owes: the fee actually retained, may be < configured (even 0) when collateral-capped. Buyer owed (netRecipient == 1): the fee retained, backing-capped; on an earlyExitGainCapped market, the whole forfeited net, backing-capped — amountSettled is 0 and the buyer receives only what they posted
        int256 floatingRate, // annualized floating rate realized over the period (WAD, 1e18 = 100%, can be negative)
        int256 netSettlement, // signed realized net transfer (buyer perspective); = ±amountSettled per netRecipient
        uint256 liquidatorReward // paid to the liquidator; 0 unless closureType == 2 — see param doc above
    );

    event PoolCollateralZeroed(bytes32 indexed marketId);

    event MarketOwnershipTransferStarted(bytes32 indexed marketId, address indexed currentOwner, address indexed newOwner);
    event MarketOwnerChanged(bytes32 indexed marketId, address newOwner);
    event MarketLpWhitelistUpdated(bytes32 indexed marketId, address indexed lp, bool isWhitelisted);

    // Admin Controls
    // NOTE: there is no protocol-wide admin/pause control surface. SwapCore is ownerless;
    // protocol-level changes live in Admin.sol and emit that contract's own events.
    event MarketAdminChange(bytes32 indexed marketId, string controlType, bool isPaused);

    // Liquidation
    /// @dev `collateralTransferred` is the liquidated side's GROSS pre-liquidation collateral, not the
    ///      amount any single party received.
    ///      BUYER-SIDE: the full `swap.collateralBalance`, all of which moves to the pool. The bounty is
    ///      paid separately to the liquidator and is not included; nothing is returned to the buyer.
    ///      POOL-SIDE: the gross `poolCollateralBacking`, of which the buyer is credited
    ///      `backing - liquidatorReward` (credited, not necessarily transferred — it can escrow). On
    ///      this path ONLY, the buyer also gets its own collateral and bounty back; neither is part of
    ///      this figure.
    event SwapLiquidated(
        bytes32 indexed marketId,
        bytes32 indexed swapId,
        address indexed liquidatedParty,
        bool buyerLiquidated,
        bool poolLiquidated,
        uint256 collateralTransferred,
        address liquidator
    );

    event SwapTransferred(
        bytes32 indexed swapId,
        address indexed previousOwner,
        address indexed newOwner,
        address caller
    );

    // Protocol fee events
    /// @dev `feeAmount` is NET of any creator share actually delivered (a failed creator transfer
    ///      leaves it gross and emits no `CreatorFeeCollected`), so summing the two reconstructs the
    ///      gross fee without double-counting. Caveat: when the protocol share itself cannot be
    ///      delivered it is refunded to the payer and `ProtocolFeeForegone` fires INSTEAD — this event
    ///      is not emitted at all — so a reconstruction must include that third event.
    event ProtocolFeeCollected(bytes32 indexed marketId, address indexed buyer, uint256 feeAmount);
    event CreatorFeeCollected(bytes32 indexed marketId, address indexed creator, uint256 feeAmount);

    // Protocol/creation fee waived because the multisig could not receive it (e.g. blacklist).
    // The fee is refunded to the payer rather than reverting the operation.
    event ProtocolFeeForegone(bytes32 indexed marketId, address indexed payer, uint256 amount);

    // Market creation fee event
    event MarketCreationFeeCollected(
        bytes32 indexed fixedMarketId,
        bytes32 indexed floatingMarketId,
        address indexed creator,
        address feeToken,
        uint256 feeAmount
    );

    // Market creation fee waived because the multisig could not receive it (e.g. blacklist,
    // ETH rejection). The fee is refunded to the creator rather than reverting market creation.
    // Mirrors MarketCreationFeeCollected's scope: both paired markets and the fee denomination.
    event MarketCreationFeeForegone(
        bytes32 indexed fixedMarketId,
        bytes32 indexed floatingMarketId,
        address indexed creator,
        address feeToken,
        uint256 feeAmount
    );

    // Authorization
    event AuthorizationSet(address indexed authorizer, address indexed authorized, bool isAuthorized);

    // Transfer failures — buyer collateral escrowed for later claim
    event BuyerTransferFailed(bytes32 indexed swapId, address indexed recipient, uint256 amount);

    // Normal-expiry settlement resolved its index by extrapolating past the last snapshot:
    // the reference oracle stayed unreadable through the full post-expiry grace period
    // (dead-oracle fallback — see Utils.resolveExpiryIndex and Errors.E450).
    event ExpiryIndexExtrapolated(
        bytes32 indexed swapId,
        address indexed oracle,
        uint256 expiryTime,
        uint256 lastUpdate,
        uint256 expiryIndex
    );

    // Escrow claimed by buyer. Token is derivable: swapId → swap.marketId → market.swapToken.
    event EscrowClaimed(bytes32 indexed swapId, address indexed recipient, address caller, uint256 amount);

    // Market configuration (emitted alongside MarketCreated with full params)
    event MarketConfigured(
        bytes32 indexed marketId,
        uint32 numBuckets,
        uint32 bucketInterval,
        uint256 utilFeeSlopeWad,
        uint256 kinkUtilization,
        uint256 maxKinkFeeWad,
        uint256 earlyExitFee,
        uint256 liquidationIncentive,
        address riskPremiumOracle,
        bool lpWhitelistEnabled,
        address marketOwner,
        uint88 minCollateral
    );
}
