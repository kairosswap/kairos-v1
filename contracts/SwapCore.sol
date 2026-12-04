// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

/*//////////////////////////////////////////////////////////////
    ██╗  ██╗ █████╗ ██╗██████╗  ██████╗ ███████╗
    ██║ ██╔╝██╔══██╗██║██╔══██╗██╔═══██╗██╔════╝
    █████╔╝ ███████║██║██████╔╝██║   ██║███████╗
    ██╔═██╗ ██╔══██║██║██╔══██╗██║   ██║╚════██║
    ██║  ██╗██║  ██║██║██║  ██║╚██████╔╝███████║
    ╚═╝  ╚═╝╚═╝  ╚═╝╚═╝╚═╝  ╚═╝ ╚═════╝ ╚══════╝
    
    permissionless, onchain: interest rate swaps
                                     PROTOCOL v1
//////////////////////////////////////////////////////////////*/

import { SwapEvents } from "./lib/SwapEvents.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { Types } from "./interfaces/Types.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "./Admin.sol";
import "./lib/SwapFormulas.sol";
import { RateIndexLib } from "./lib/RateIndexLib.sol";
import "./lib/Utils.sol";
import { VirtualShareLib } from "./lib/VirtualShareLib.sol";
import "./lib/Errors.sol";

/**
 * @title SwapCore
 * @notice Core contract for KairosSwap interest rate swap protocol
 * @dev Manages market creation, swap lifecycle (buy, pay, settle, early-exit, liquidate),
 *      LP liquidity provision with a share-based pool model, and collateral accounting.
 *      All rates use WAD (1e18 = 100%) precision; token amounts use the swap token's native decimals.
 *      SwapCore itself is ownerless: protocol-level admin lives in the separate `Admin` contract
 *      (timelocked, `Ownable2Step`), and per-market control lives in `Market.marketOwner`.
 *      Inherits ReentrancyGuard for external call safety.
 */
contract SwapCore is SwapEvents, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using RateIndexLib for RateIndexLib.RateIndex;

    // ============ Constants ============

    uint256 private constant WAD = 1e18;

    // ============ State Variables ============

    /// @notice Protocol admin (fee config, multisig, timelocked params). Bound at construction
    ///         and never reassigned — repointing it would move fee/timelock authority under
    ///         live markets, so a new binding requires a new SwapCore deployment.
    Admin public immutable admin;

    // Authorization mapping for onBehalfOf pattern
    mapping(address => mapping(address => bool)) public isAuthorized;

    // Main storage mappings
    mapping(bytes32 => Types.Market) public markets;
    bytes32[] public allMarketIds;

    // Bucket storage for swap aggregation (marketId => bucketId => Bucket). Internal, not public:
    // the auto-getter would ABI-encode a 28-field tuple, and no protocol path needs it. Tests read
    // buckets via SwapCoreHarness.
    mapping(bytes32 => mapping(uint256 => Types.Bucket)) internal buckets;

    // Per-market LP whitelist (marketId => lpAddress => isWhitelisted)
    mapping(bytes32 => mapping(address => bool)) public marketLpWhitelist;

    // Two-step market ownership transfer (marketId => pending new owner)
    mapping(bytes32 => address) public pendingMarketOwner;

    // Global oracle rate index storage (shared across markets using the same oracle)
    RateIndexLib.RateIndex internal rateIndex;

    // Monotonic nonce counter for generating unique market IDs and swap IDs. Pre-incremented
    // twice per createMarket() (once each for the fixed and floating market ID) and once per
    // buySwap() for the swap ID, so no two generated IDs ever share a nonce.
    // `internal` (not `private`) purely so the test-only SwapCoreHarness can seed it near the
    // uint256 ceiling for boundary tests — visibility widening is layout- and bytecode-neutral
    // (no getter is emitted for either) and does not affect the deployed contract.
    uint256 internal globalNonce;

    // Position mappings
    mapping(bytes32 => mapping(address => Types.LpPosition)) internal lpPositions;
    mapping(bytes32 => Types.SwapPosition) public swapPositions;

    /// @notice Amount transferred to swap.userAddress on settlement (swapId => payout)
    /// @dev Separate mapping to avoid breaking the 14-field swapPositions tuple.
    ///      TODO: consider moving into SwapPosition struct in a future version.
    mapping(bytes32 => uint256) public settlementPayouts;

    /// @notice Escrowed collateral for buyers whose transfer failed at settlement/liquidation
    /// @dev Keyed by swapId. Buyer calls claimEscrow() to retrieve once their address can receive tokens.
    mapping(bytes32 => uint256) public escrowedCollateral;

    /// @notice Per-market queue of swap IDs ordered by expiry time (append-only).
    /// @dev Naturally sorted: constant swapTerm + monotonic block.timestamp ensures
    ///      later swaps always have later expiry. Pointer tracks earliest unsettled entry.
    mapping(bytes32 => bytes32[]) internal expiryQueue;

    /// @notice Index of the first potentially-unsettled entry in expiryQueue (marketId => index).
    /// @dev Entries before this index are settled (and deleted for gas refund).
    ///      pointer == expiryQueue.length means all swaps are settled.
    mapping(bytes32 => uint256) internal expiryQueuePointer;

    /// @notice Per-market EMA of pool.totalCollateral, used ONLY for utilization-fee pricing.
    /// @dev Neutralizes JIT-deposit fee suppression: liquidity present for one
    ///      block earns ~block/window weight, so it can't cheapen the fee then withdraw. Spot
    ///      collateral still governs capacity (validateSwapParams / E508). See
    ///      Utils.seasonedUtilizationFee. Accrued on LP supply (initialized at market creation) and
    ///      ratcheted down on withdraw; buySwap only reads (a buy moves lockedCollateral, not
    ///      totalCollateral). Settlement and liquidation are hooked the same way — accrue on the
    ///      PRE-mutation total, store the clamped min(EMA, spot) — so realized P&L earns residence
    ///      weight only from the moment it enters the pool. Leaving them unhooked meant that once
    ///      lastUpdate was a full window stale, projectUtilAvg's full-window branch handed the next
    ///      buy in that same block the POST-gain spot verbatim, pricing a just-realized gain as if it
    ///      had backed the pool all along. That ordering is attacker-selectable — exitSwapEarly is
    ///      buyer-controlled and liquidateSwap is permissionless, so a large buy can be placed
    ///      directly behind either. Losses stay conservative exactly as before: the EMA lags above
    ///      the reduced spot and accrueUtilAvg's read-time min(EMA, spot) prices on real backing.
    /// @dev Public so off-chain callers (Views.previewUtilizationFee) can season the EMA read-only
    ///      and quote the exact fee buySwap would charge; the auto-getter returns (avgTotalCollateral, lastUpdate).
    mapping(bytes32 => Types.UtilAccumulator) public utilAcc;

    /// @notice Per-market early-exit / liquidation vesting reserve. See Types.VestingReserve for the
    ///         full mechanism. Written by Utils under DELEGATECALL; subtracted from every NAV read.
    mapping(bytes32 => Types.VestingReserve) internal vestingReserve;

    /// @notice Per-market cap on how fast buys can lock LP collateral. See Types.BuyRateLimit.
    mapping(bytes32 => Types.BuyRateLimit) public buyRateLimit;

    /// @notice Per-market early-exit payout cap, fixed at createMarket. When true, an early exit pays
    ///         at most the buyer's collateral + bounty and the pool retains any buyer-favorable net
    ///         (see Utils.calculateEarlyExitSettlement). False (the default) pays the net less the fee.
    mapping(bytes32 => bool) public earlyExitGainCapped;

    /// @notice EMA horizon for utilization-fee seasoning. Candidate for a timelocked param.
    /// @dev Public so Views reads the live window rather than hardcoding a copy that could drift.
    uint256 public constant UTIL_AVG_WINDOW = 1 hours;

    /// @notice Logic release number, read through the store. The launch implementation has no such
    ///         getter: a reverting call means version 1. Each upgrade returns exactly one more than the
    ///         implementation it replaces (docs/UPGRADE_SAFETY.md).
    function CORE_VERSION() external pure returns (uint256) {
        return 2;
    }

    // ============ Constructor ============

    constructor(address _admin) {
        if (_admin == address(0)) revert Errors.E102();
        admin = Admin(_admin);
    }

    // ============ Modifiers ============

    modifier marketOwner(bytes32 marketId) {
        _requireMarket(marketId);
        if (markets[marketId].marketOwner != msg.sender) revert Errors.E202();
        _;
    }

    // ============ External Functions ============

    /**
     * @notice Set or revoke authorization for an address to act on behalf of the caller
     * @param authorized The address to authorize or revoke
     * @param status True to authorize, false to revoke
     */
    function setAuthorization(address authorized, bool status) external {
        isAuthorized[msg.sender][authorized] = status;
        emit AuthorizationSet(msg.sender, authorized, status);
    }

    /// @notice Returns all market IDs that have been created
    function getAllMarketIds() external view returns (bytes32[] memory) {
        return allMarketIds;
    }

    /**
     * @notice Creates a new interest rate swap market pair (BUY_FIXED + BUY_FLOATING)
     * @dev Deploys two corresponding markets sharing the reference oracle and swap token;
     *      the base swap rate oracle is set per side (see the base-rate params below).
     *      Initializes oracle indices, LP pools, and bucket tracking for both markets.
     *      Callable by anyone; a creation fee (ETH or ERC20) is charged if configured in Admin.
     * @param referenceRateOracle Oracle providing the reference rate (spot rate or cumulative index, per rateConvention)
     * @param fixedBaseSwapRateOracle Base swap rate oracle for the BUY_FIXED market. On Cumulative
     *        markets it must attest a compounded-equivalent tenor quote via
     *        `isCompoundedTenorQuote() == true` (E613 otherwise) — see Utils.probeOraclesForMarketCreation.
     * @param floatingBaseSwapRateOracle Base swap rate oracle for the BUY_FLOATING market. On Cumulative
     *        markets it must attest an un-bumped tenor quote via `isCompoundedTenorQuote() == false`
     *        (E614 otherwise, including when the attestation is unimplemented) — the floating side
     *        takes the un-bumped lower bound; see `RawIndexBaseRateV1`. The two slots therefore need
     *        distinct oracles on Cumulative markets.
     * @param swapToken ERC20 token used for collateral and settlement
     * @dev swapToken must be a standard ERC20. Fee-on-transfer and rebasing tokens
     *      are NOT supported — protocol accounting assumes `transferFrom(amount)`
     *      results in exactly `amount` received, and that balances only change via transfers.
     *      Transfer-callback (ERC777-class) tokens are NOT supported either — `transfer()` must
     *      not hand control to the recipient; see Utils._transferOrEscrow.
     * @param leverageMultiplier Leverage multiplier (WAD, uint64): scales base leverage. 1e18 = no change, 2e18 = 2x leverage
     * @param swapTerm Duration of swaps in seconds (uint32)
     * @param utilFeeSlopeWad Slope of the linear utilization fee region (WAD)
     * @param kinkUtilization Utilization level where quadratic fee kicks in (WAD)
     * @param maxKinkFeeWad Maximum additional fee from the quadratic portion (WAD)
     * @param earlyExitAllowed Whether buyers can exit swaps before expiry
     * @param earlyExitFee Fee charged on early exit (WAD)
     * @param liquidationIncentive Bonus paid to liquidators (WAD)
     * @param numBuckets Number of time buckets for P&L tracking
     * @param bucketInterval Duration of each bucket in seconds. Above swapTerm / leverage, two
     *        same-band swaps more than swapTerm / leverage apart bracket their bucket on flat rates
     *        with every member solvent: LP exits pay a burn discount and vault forced exits refuse
     *        (E421) until those swaps leave.
     * @param fixedRiskPremiumOracle Oracle for the BUY_FIXED market risk premium
     * @param floatingRiskPremiumOracle Oracle for the BUY_FLOATING market risk premium
     * @param lpWhitelistEnabled Whether LP deposits require whitelist approval
     * @param minCollateral Minimum collateral required per swap on both sides — the buyer collateral and the
     *        LP collateral backing (in swap token decimals, must be > 0). `buySwap` reverts E503 when either
     *        side falls below it, which keeps dust positions out of the market.
     * @param rateConvention How the reference rate oracle provides index data (Cumulative, SpotRate,
     *        or SpotCompoundRate)
     * @param buyRateLimitWad Buy-rate limit both sides start with: the WAD fraction of the seasoned pool
     *        buys may lock per SwapFormulas.BUY_RATE_WINDOW (0 = disabled, above 1e18 reverts E732). A
     *        fresh pool's seasoned total starts at zero, so the budget ramps in as the first deposit seasons.
     *        The market owner tunes it afterwards via setBuyRateLimit. See Types.BuyRateLimit.
     * @param capEarlyExitGain If true, an early exit on either side pays at most the buyer's collateral +
     *        bounty, so it can only cut losses (see earlyExitGainCapped). Immutable after creation.
     * @param expectedFeeToken Creation fee token the caller accepts (address(0) for ETH). If a
     *        non-zero fee is live and its token differs, reverts E154. Ignored when the live fee
     *        amount is zero. Binds the transaction to a fee configuration so calldata signed
     *        before a queued Admin fee activation cannot spend a different token's allowance.
     * @param maxFeeAmount Maximum creation fee the caller accepts, in fee token units. If a
     *        non-zero fee is live and exceeds this, reverts E155. Ignored when the live fee is zero.
     * @param deadline Timestamp after which this call is no longer valid (E153). Bounds how long
     *        signed-but-unbroadcast calldata stays executable across fee timelock activations.
     * @return fixedMarketId The market ID for the BUY_FIXED side
     * @return floatingMarketId The market ID for the BUY_FLOATING side
     */
    function createMarket(
        address referenceRateOracle,
        address fixedBaseSwapRateOracle,
        address floatingBaseSwapRateOracle,
        address swapToken,
        uint64 leverageMultiplier,
        uint32 swapTerm,
        uint256 utilFeeSlopeWad,
        uint256 kinkUtilization,
        uint256 maxKinkFeeWad,
        bool earlyExitAllowed,
        uint256 earlyExitFee,
        uint256 liquidationIncentive,
        uint32 numBuckets,
        uint32 bucketInterval,
        address fixedRiskPremiumOracle,
        address floatingRiskPremiumOracle,
        bool lpWhitelistEnabled,
        uint88 minCollateral,
        Types.RateConvention rateConvention,
        uint64 buyRateLimitWad,
        bool capEarlyExitGain,
        address expectedFeeToken,
        uint256 maxFeeAmount,
        uint256 deadline
    ) external payable nonReentrant returns (bytes32 fixedMarketId, bytes32 floatingMarketId) {
        // --- Checks ---
        if (block.timestamp > deadline) revert Errors.E153();

        uint256 feeAmount = admin.CREATE_MARKET_FEE_AMOUNT();
        address feeToken;
        address multisig;
        uint256 ethConsumed = 0;

        if (feeAmount > 0) {
            feeToken = admin.CREATE_MARKET_FEE_TOKEN();
            // Fee acceptance bounds: the caller states which fee configuration they signed for,
            // so a fee activated after signing reverts instead of drawing on a standing allowance.
            if (feeToken != expectedFeeToken) revert Errors.E154();
            if (feeAmount > maxFeeAmount) revert Errors.E155();
            multisig = admin.getProtocolMultisig();

            if (multisig != address(0) && feeToken == address(0)) {
                // ETH fee: validate sufficient value upfront
                if (msg.value < feeAmount) revert Errors.E150();
                ethConsumed = feeAmount;
            }
        }

        // --- Effects (all state changes before any external calls) ---
        uint256 ts = block.timestamp;

        Types.CreateMarketParams memory fixedParams = Types.CreateMarketParams({
            referenceRateOracle: referenceRateOracle,
            swapToken: swapToken,
            leverageMultiplier: leverageMultiplier,
            swapTerm: swapTerm,
            rateType: Types.RateType.BUY_FIXED, // 0
            baseSwapRateOracle: fixedBaseSwapRateOracle,
            correspondingMarketId: bytes32(0),
            utilFeeSlopeWad: utilFeeSlopeWad,
            kinkUtilization: kinkUtilization,
            maxKinkFeeWad: maxKinkFeeWad,
            earlyExitAllowed: earlyExitAllowed,
            earlyExitFee: earlyExitFee,
            liquidationIncentive: liquidationIncentive,
            numBuckets: numBuckets,
            bucketInterval: bucketInterval,
            riskPremiumOracle: fixedRiskPremiumOracle,
            lpWhitelistEnabled: lpWhitelistEnabled,
            minCollateral: minCollateral,
            rateConvention: rateConvention,
            earlyExitGainCapped: capEarlyExitGain
        });

        // Create floating params by copying base params and changing rateType
        Types.CreateMarketParams memory floatingParams = Types.CreateMarketParams({
            referenceRateOracle: referenceRateOracle,
            swapToken: swapToken,
            leverageMultiplier: leverageMultiplier,
            swapTerm: swapTerm,
            rateType: Types.RateType.BUY_FLOATING, // 1
            baseSwapRateOracle: floatingBaseSwapRateOracle,
            correspondingMarketId: bytes32(0),
            utilFeeSlopeWad: utilFeeSlopeWad,
            kinkUtilization: kinkUtilization,
            maxKinkFeeWad: maxKinkFeeWad,
            earlyExitAllowed: earlyExitAllowed,
            earlyExitFee: earlyExitFee,
            liquidationIncentive: liquidationIncentive,
            numBuckets: numBuckets,
            bucketInterval: bucketInterval,
            riskPremiumOracle: floatingRiskPremiumOracle,
            lpWhitelistEnabled: lpWhitelistEnabled,
            minCollateral: minCollateral,
            rateConvention: rateConvention,
            earlyExitGainCapped: capEarlyExitGain
        });

        // Precompute both IDs (using unique nonces to ensure uniqueness)
        fixedMarketId = Utils.generateMarketId(fixedParams, ts, msg.sender, ++globalNonce);
        floatingMarketId = Utils.generateMarketId(floatingParams, ts, msg.sender, ++globalNonce);

        // Add cross references
        fixedParams.correspondingMarketId = floatingMarketId;
        floatingParams.correspondingMarketId = fixedMarketId;

        // Initialize both markets
        _initializeMarket(fixedMarketId, fixedParams);
        _initializeMarket(floatingMarketId, floatingParams);

        // Cross-check the pair: if either base-rate oracle is ring-based, both must derive from ONE
        // shared observation ring. Independent fixed/floating rings can invert (compounded quote below
        // raw quote) and let a paired equal-notional position drain LP pools; the same shared
        // ring also removes the profit that transient LP liquidity fed on. Runs after both single-slot probes
        // in _initializeMarket, which is where each side's quote SHAPE is already validated.
        Utils.enforceSharedBaseRing(fixedBaseSwapRateOracle, floatingBaseSwapRateOracle);

        // Each side is its own pool with its own budget; 0 leaves both disabled (the storage default).
        if (buyRateLimitWad != 0) {
            _setBuyRateLimit(fixedMarketId, buyRateLimitWad);
            _setBuyRateLimit(floatingMarketId, buyRateLimitWad);
        }

        // --- Interactions (all external calls after state is finalized) ---
        // Deliver the creation fee to the multisig; if it can't receive (e.g. blacklist) forego
        // the fee — refund it to the creator — rather than reverting market creation.
        if (feeAmount > 0 && multisig != address(0)) {
            bool delivered;
            if (feeToken == address(0)) {
                (delivered, ) = multisig.call{ value: feeAmount }("");
                // On a failed send the value transfer reverts, so feeAmount stays in the contract.
                // Zero ethConsumed so the refund below returns it to the creator (forego the fee).
                if (!delivered) ethConsumed = 0;
            } else {
                delivered = Utils.deliverCreationFeeOrRefund(feeToken, msg.sender, multisig, feeAmount);
            }
            if (delivered) {
                emit MarketCreationFeeCollected(fixedMarketId, floatingMarketId, msg.sender, feeToken, feeAmount);
            } else {
                emit MarketCreationFeeForegone(fixedMarketId, floatingMarketId, msg.sender, feeToken, feeAmount);
            }
        }

        // Refund any excess ETH (includes a foregone native fee, where ethConsumed was reset to 0)
        if (msg.value > ethConsumed) {
            (bool refundSuccess, ) = msg.sender.call{ value: msg.value - ethConsumed }("");
            if (!refundSuccess) revert Errors.E151();
        }
    }

    /// @notice Returns the full LP position for an account in a market
    function getLpPosition(bytes32 marketId, address account) external view returns (Types.LpPosition memory) {
        _requireMarket(marketId);
        return lpPositions[marketId][account];
    }

    /**
     * @notice Withdraws LP collateral from a market pool
     * @dev Burns the LP's shares proportionally and transfers the underlying tokens. Pricing, the
     *      profit-vest cap, the last-LP guards and the pool mutation live in VirtualShareLib.withdraw,
     *      one burn implementation shared with withdrawCollateralWithValuation. Reverts if the
     *      withdrawal would leave the pool under-collateralized.
     * @param marketId The market to withdraw from
     * @param amount Amount of collateral to withdraw in swap token decimals. Any value at or
     *        above the LP's full position value triggers a full withdrawal (redeeming all
     *        shares and returning the realized amount); smaller values are treated as exact-
     *        amount partial withdrawals. Pass `type(uint256).max` for an unconditional full
     *        withdrawal without needing to know the current position value off-chain.
     * @param onBehalfOf The LP address to withdraw for (requires authorization)
     * @param receiver Address to receive the withdrawn collateral. Cannot be the zero address.
     * @param minCollateralOut Minimum collateral to receive (slippage protection). Use 0 for no check.
     * @param maxSharesToRedeem Maximum LP shares the call may burn (share-burn slippage). Use 0 to
     *        disable the cap. This is the amount-mode dual of `minCollateralOut`: on an exact-amount
     *        partial withdrawal the token amount out is pinned to `amount`, so `minCollateralOut`
     *        cannot catch an adverse share-price move that burns more shares — `maxSharesToRedeem`
     *        does (reverts E418). On a full withdrawal it bounds `lpPos.shares`.
     * @return The actual amount withdrawn in swap token decimals
     */
    function withdrawCollateral(
        bytes32 marketId,
        uint256 amount,
        address onBehalfOf,
        address receiver,
        uint256 minCollateralOut,
        uint256 maxSharesToRedeem
    ) external nonReentrant returns (uint256) {
        // Sender must be authorized to withdraw for the given LP.
        if (!_isSenderAuthorized(onBehalfOf)) revert Errors.E206();
        // Reject zero receiver — prevents accidental burns and produces a clear error.
        if (receiver == address(0)) revert Errors.E103();
        VirtualShareLib.WithdrawResult memory r =
            _withdraw(marketId, onBehalfOf, amount, minCollateralOut, maxSharesToRedeem, false, 0);
        _payoutWithdrawal(marketId, onBehalfOf, receiver, r);
        return r.amount;
    }

    /**
     * @notice Withdraws the caller's own LP position and reports what remains, all off ONE
     *         occupied-book valuation. Built for KairosMarketAdapter: the vault needs the position's
     *         post-withdraw value in the same transaction, and a second scan on top of the
     *         withdrawal's own does not fit the per-transaction gas cap at the occupancy ceiling.
     *         Burns at exactly the price withdrawCollateral would.
     * @dev With `permissionless` set, the forced-exit guards run before the burn on the same
     *      valuation (E420 vest cap binding, E421 liquidation gap) and the value-conservation
     *      check after it (E422, admitting up to `leakToleranceWad` of `amount`, floored at
     *      1 ppm) — see VirtualShareLib.withdraw. An allocator-driven exit passes false and skips
     *      them.
     * @param marketId The market to withdraw from
     * @param amount As in withdrawCollateral (`type(uint256).max` for a full exit)
     * @param minCollateralOut Minimum collateral to receive; 0 disables
     * @param maxSharesToRedeem Maximum LP shares the call may burn; 0 disables
     * @param permissionless True when a third party triggered the exit (VaultV2.forceDeallocate)
     * @param leakToleranceWad WAD fraction of `amount` a permissionless exit may forfeit to the
     *        market's other LPs — the vault's forceDeallocatePenalty, which the forcer pays the
     *        remaining depositors; ignored unless `permissionless`
     * @return withdrawn Tokens transferred to the caller
     * @return sharesRedeemed LP shares burned
     * @return positionValue The caller's remaining shares at the fold's reported-mark bound: the
     *         vesting-deducted burn price re-based on the post-burn totals, PLUS the position's
     *         share of the spread the exact netted mark can sit above that basis and of the
     *         dust-bucket width. Never below what getVirtualSharePrice(Conservative) reports for the
     *         same shares — equal within the netting margin on a netted book, the bracket width
     *         above it on a bracketed one. Bounding the mark from above is deliberate: a vault adapter books this
     *         as the allocation its caps are checked against, and a cap checked against a lower
     *         bound is not a cap. See VirtualShareLib.withdraw.
     */
    function withdrawCollateralWithValuation(
        bytes32 marketId,
        uint256 amount,
        uint256 minCollateralOut,
        uint256 maxSharesToRedeem,
        bool permissionless,
        uint256 leakToleranceWad
    ) external nonReentrant returns (uint256 withdrawn, uint256 sharesRedeemed, uint256 positionValue) {
        VirtualShareLib.WithdrawResult memory r = _withdraw(
            marketId, msg.sender, amount, minCollateralOut, maxSharesToRedeem, permissionless, leakToleranceWad
        );
        _payoutWithdrawal(marketId, msg.sender, msg.sender, r);
        return (r.amount, r.sharesRedeemed, r.positionValue);
    }

    /// @dev Shared entry checks + the library burn. E300/E415 stay in this contract so they remain in
    ///      its ABI for name-based off-chain matchers.
    function _withdraw(
        bytes32 marketId,
        address onBehalfOf,
        uint256 amount,
        uint256 minCollateralOut,
        uint256 maxSharesToRedeem,
        bool permissionless,
        uint256 leakToleranceWad
    ) private returns (VirtualShareLib.WithdrawResult memory) {
        Types.Market storage market = markets[marketId];
        _requireMarket(marketId);
        // Block LP operations when expired unsettled swaps exist (share price may be unreliable)
        _revertIfExpiredUnsettled(marketId, market.swapTerm);
        // Non-idle pools price through the oracle, so refresh the index before the burn quote reads
        // it — and poke pokeable oracles while doing it, so organic LP activity keeps their rings
        // fresh without a keeper (the entry-path poking every other entry point now does). Idle
        // pools price oracle-free and are deliberately left alone.
        //
        // This refresh lives here rather than inside VirtualShareLib.withdraw because a library has
        // no way to reach updateMarketRateIndex. Nothing between this call and the quote mutates the
        // index, so the quote prices off exactly the same state it did when the update sat inline.
        if (market.pool.lockedCollateral != 0) {
            updateMarketRateIndex(marketId);
        }
        return VirtualShareLib.withdraw(
            market,
            buckets[marketId],
            rateIndex,
            vestingReserve[marketId],
            lpPositions[marketId][onBehalfOf],
            utilAcc[marketId],
            UTIL_AVG_WINDOW,
            amount,
            minCollateralOut,
            maxSharesToRedeem,
            permissionless,
            leakToleranceWad
        );
    }

    function _payoutWithdrawal(
        bytes32 marketId,
        address onBehalfOf,
        address receiver,
        VirtualShareLib.WithdrawResult memory r
    ) private {
        IERC20(markets[marketId].swapToken).safeTransfer(receiver, r.amount);
        emit CollateralTokenWithdrawn(
            marketId, onBehalfOf, msg.sender, receiver, r.amount, r.sharesRedeemed, r.sharePrice, r.capApplied
        );
    }

    /**
     * @notice Claims escrowed collateral from a failed settlement/liquidation transfer
     * @dev Funds always go to swap.userAddress — no admin can redirect them.
     *      If the recipient is still blacklisted, the claim simply reverts (try again later).
     * @param swapId The swap whose settlement/liquidation transfer failed
     * @return amount The amount of escrowed collateral claimed
     */
    function claimEscrow(bytes32 swapId) external nonReentrant returns (uint256 amount) {
        Types.SwapPosition storage swap = swapPositions[swapId];
        address recipient = swap.userAddress;

        // Only the swap owner (or their authorized delegate) can trigger the claim
        if (!_isSenderAuthorized(recipient)) revert Errors.E206();

        amount = escrowedCollateral[swapId];
        if (amount == 0) revert Errors.E400();

        // Effects before interactions (CEI)
        escrowedCollateral[swapId] = 0;

        // Funds ALWAYS go to the swap owner — never to msg.sender or anyone else
        address swapToken = markets[swap.marketId].swapToken;
        IERC20(swapToken).safeTransfer(recipient, amount);

        emit EscrowClaimed(swapId, recipient, msg.sender, amount);
    }

    /// @notice Advances the expiry queue pointer past settled entries.
    /// @dev Permissionless — anyone can call to clean up the queue when the pointer lags behind.
    function advanceExpiryPointer(bytes32 marketId) external {
        Utils.tryAdvanceExpiryPointer(expiryQueue[marketId], expiryQueuePointer, swapPositions, marketId);
    }

    /**
     * @notice Supplies LP collateral to a market pool
     * @dev Mints shares to the LP based on the current pool share price.
     *      Only available for LPs; buyers deposit collateral via buySwap.
     *      Requires authorization to prevent griefing via dust deposits that would
     *      block the target's withdrawals for 1 block (lastDepositBlock vesting lock).
     *
     *      WIPED-POOL CAVEAT: deposits ARE permitted when the pool holds zero collateral
     *      but still has outstanding shares (a tail state reached when adverse settlement
     *      drains all collateral while shares remain un-burned — see the floor guard below).
     *      Such a deposit prices at the MIN_SHARE_PRICE floor and shares its collateral with
     *      the worthless dead shares. The floor makes that dilution dust when the dead shares
     *      were minted at a healthy price (a single wipe), but it can be material if the dead
     *      shares were themselves minted at the floor (repeated wipe cycles / seeding) or if
     *      the deposit is tiny relative to the dead-share pile. This path is intentionally
     *      kept open to allow deliberate manual recovery of a wiped market in place; callers
     *      that cannot assess the pool state first (e.g. automated allocators) should inspect
     *      getPoolMetrics and refuse a zero-collateral / nonzero-shares pool. The
     *      KairosMarketAdapter does exactly this.
     * @param marketId The market to supply collateral to
     * @param collateralAmount Amount of collateral in swap token decimals
     * @param onBehalfOf The LP address to credit shares to
     * @param minSharesOut Minimum shares to receive (slippage protection). Use 0 for no check.
     * @return sharesMinted LP shares credited to `onBehalfOf`
     * @return positionValue `onBehalfOf`'s shares after the mint at the deposit fold's reported-mark bound
     *         (VirtualShareLib.quoteDeposit): what a vault books as its allocation without a second
     *         scan of the book, never below getVirtualSharePrice(Conservative) for the same shares
     */
    function supplyCollateral(
        bytes32 marketId,
        uint256 collateralAmount,
        address onBehalfOf,
        uint256 minSharesOut
    ) external nonReentrant returns (uint256 sharesMinted, uint256 positionValue) {
        Types.Market storage market = markets[marketId];

        // Deposits can only be initiated by the target or an authorized operator, because
        // the resulting lastDepositBlock update affects the target's next-block withdrawal.
        if (!_isSenderAuthorized(onBehalfOf)) revert Errors.E206();
        _requireMarket(marketId);
        // Block LP operations when expired unsettled swaps exist (share price may be unreliable)
        _revertIfExpiredUnsettled(marketId, market.swapTerm);
        // Check per-market LP whitelist if enabled
        if (market.lpWhitelistEnabled && !marketLpWhitelist[marketId][onBehalfOf]) revert Errors.E201();
        // Collateral amount must be greater than 0
        if (collateralAmount == 0) revert Errors.E400();

        // Get token decimals and convert to WAD for internal calculations
        address swapToken = market.swapToken;

        // Update rate index (and poke pokeable oracles) before calculating share price
        uint256 oracleIndex = updateMarketRateIndex(marketId);

        // Refuse LP deposits when oracle index is at the floor. Cumulative oracles are
        // monotonically non-decreasing so this only affects SpotRate/SpotCompoundRate markets.
        if (oracleIndex <= SwapFormulas.MIN_INDEX) revert Errors.E728();

        // Get pool storage pointer
        Types.Pool storage pool = market.pool;
        Types.LpPosition storage lpPos = lpPositions[marketId][onBehalfOf];

        // One delegatecall prices the deposit off the fused fold (computed in VirtualShareLib for
        // SwapCore EIP-170 headroom): `sharePrice` is the BURN mark (min of the conservative
        // lower-bound fair and accrued legs) driving the E414 floor guard and the profit-vest anchor
        // below, so the anchor compares like-for-like with what a later withdrawal burns at;
        // `mintPrice` is the ACCRUED-ONLY price at each bucket's conservative upper bound, undeducted
        // for vesting. Accrued-basis minting means deposits transact on the basis liquidation
        // executes at (no pre-liquidation capture); the upper bound means a netted-understated NAV
        // cannot mint excess shares; no vesting deduction means a deposit pays full freight for
        // pending drips. mintPrice >= the price the same shares burn at in every regime except the
        // deliberate profit-locking one (projected gains accrue to all shares over time). An empty
        // pool mints 1:1. `positionValue` is the position after the mint at the same fold's upper
        // bound, for a caller that books it (KairosMarketAdapter) without a second scan.
        uint256 sharePrice;
        uint256 mintPrice;
        (sharePrice, mintPrice, sharesMinted, positionValue) = VirtualShareLib.quoteDeposit(
            market, buckets[marketId], rateIndex, vestingReserve[marketId], collateralAmount, lpPos.shares
        );

        // Block deposits when the pool is at the underwater floor WITH active swaps: the share price
        // is unreliable while swaps can still settle against the pool. At lockedCollateral == 0 the
        // deposit is allowed even at the floor, incl. the wiped-pool case (totalCollateral == 0,
        // totalShares > 0): dead shares share the deposit — WIPED-POOL CAVEAT in the natspec; keeps
        // in-place recovery possible, but unattended callers must gate on getPoolMetrics themselves.
        if (sharePrice == Utils.MIN_SHARE_PRICE && pool.lockedCollateral > 0) {
            revert Errors.E414();
        }

        // Deposit too small for current share price
        if (sharesMinted == 0) revert Errors.E400();

        // Slippage protection: revert if fewer shares minted than caller expects
        if (minSharesOut > 0 && sharesMinted < minSharesOut) revert Errors.E411();

        // EFFECTS: Update state before external calls (CEI pattern)
        // Shares are credited to onBehalfOf

        // ── Profit-vest anchor ──────────────────────────────────────────────────
        // `entryPrice` caps what a subsequent `withdrawCollateral` can earn: while
        // the vest window is active, burns happen at `min(sharePrice, entryPrice)`.
        // That neutralizes the canonical deposit → oracle-update → withdraw NAV
        // sandwich on LP shares (see `withdrawCollateral` for the enforcement site).
        //
        // The anchor is (re-)set in two situations:
        //
        //   1. Prior vest has fully expired — natural refresh; the new deposit
        //      begins a new vest window anchored to today's sharePrice.
        //
        //   2. The position has zero shares outstanding — the prior anchor describes
        //      capital that has already been withdrawn and is no longer protected.
        //      Without this clause, an LP could fully exit during a price dip (no
        //      cap fires since `sharePrice < entryPrice`), redeposit a moment later,
        //      and inherit the stale (higher) anchor — letting fresh capital extract
        //      price uplift up to the stale anchor without the cap ever firing.
        //
        // Otherwise — a mid-vest top-up of a nonzero position — the anchor moves
        // ONE-DIRECTIONALLY and never upward:
        //
        //   • Top-up at sharePrice ≥ entryPrice: anchor held steady. Were it allowed
        //     to climb, existing shares could "ratchet" out of cap protection by
        //     chasing sharePrice with a fresh deposit, defeating the cap. The newly
        //     minted shares are priced at the higher current sharePrice but burn at
        //     the lower anchor while vest is active — an exit before vest expiry
        //     realizes a per-top-up haircut of
        //         `topUpAmount × (sharePrice − entryPrice) / sharePrice`
        //     on those new shares only; holding past `vestEndTimestamp` restores it.
        //
        //   • Top-up at sharePrice < entryPrice (e.g. DCA into a drawdown): the anchor
        //     blends DOWN to the share-weighted average of the existing shares (at the
        //     old anchor) and the new shares (at today's sharePrice), floored in the
        //     pool's favor. This keeps fresh capital minted below a stale-high anchor
        //     from inheriting it and withdrawing a below-anchor recovery uncapped — the
        //     NAV-sandwich evasion a standalone deposit at the same price cannot do.
        //     The basis is aggregate, so new shares stay slightly over-protected
        //     relative to a standalone deposit.
        //
        // Off-chain surfaces should read `Views.getLpVestState` and warn before
        // supplying while `capActive` is true. `vestEndTimestamp` only ever moves
        // FORWARD for an already-vesting position — the latest deposit gets a full
        // window under the live policy, which the anchor invariants above rely on,
        // and the deadline already protecting the existing shares is never pulled in.
        uint256 newVestEnd = block.timestamp + admin.lpProfitVestSeconds();
        if (lpPos.shares == 0 || block.timestamp >= lpPos.vestEndTimestamp) {
            lpPos.entryPrice = sharePrice;
        } else {
            if (sharePrice < lpPos.entryPrice) {
                // Share-weighted blend = sharePrice + the existing shares' weighted distance
                // up to the old anchor. A single floored term keeps the result within
                // [sharePrice, entryPrice] and rounds down in the pool's favor.
                uint256 totalShares = lpPos.shares + sharesMinted;
                lpPos.entryPrice = sharePrice
                    + Math.mulDiv(lpPos.shares, lpPos.entryPrice - sharePrice, totalShares);
            }

            // ── Deadline ratchet (mid-vest top-up of a nonzero position) ────────
            // The anchor above still protects the EXISTING shares, so the deadline
            // enforcing it may only extend. `lpProfitVestSeconds` is read live and
            // is timelock-adjustable in both directions: after a legitimate DECREASE,
            // an unconditional restamp would let any LP shorten the vest on its whole
            // aggregate position with a dust top-up, then withdraw the still-protected
            // surplus out of the co-LPs' claim. Taking the max keeps the
            // old protection intact while the new shares still get a full fresh window
            // (newVestEnd is always >= now + the current duration).
            //
            // Governance shortening therefore applies to positions that open a NEW
            // window (fresh deposit, expired vest, or full exit), not retroactively to
            // capital already under an older, longer deadline. The bound is unchanged:
            // any stored deadline was at most MAX_LP_PROFIT_VEST_SECONDS beyond the
            // deposit that stamped it.
            if (lpPos.vestEndTimestamp > newVestEnd) newVestEnd = lpPos.vestEndTimestamp;
        }
        lpPos.vestEndTimestamp = uint64(newVestEnd);

        // Age the EMA on the pre-deposit pool and clamp it to that pool (the returned min): fresh
        // collateral earns no seasoning weight yet, and a stale-high EMA can't leak into the deposit.
        // A settlement/liquidation loss leaves EMA > spot (it accrues on the pre-loss total); without
        // the clamp the deposit would restore spot to that stale average and re-season the fresh
        // liquidity as if aged. Mirrors the withdrawal clamp.
        _accrueUtilAvgPreMutation(marketId, pool);

        lpPos.shares += sharesMinted;
        lpPos.lastDepositBlock = uint64(block.number);
        pool.totalShares += sharesMinted;
        pool.totalCollateral += collateralAmount;

        // INTERACTIONS: External calls last (CEI pattern)
        // SafeERC20 will revert with a generic message if transfer fails (insufficient allowance or balance)
        // Tokens are pulled from msg.sender (allows bundler pattern with Permit2)
        IERC20(swapToken).safeTransferFrom(msg.sender, address(this), collateralAmount);

        emit CollateralSupplied(
            marketId,
            onBehalfOf,
            msg.sender,
            collateralAmount,
            sharesMinted,
            sharePrice,
            mintPrice,
            lpPos.entryPrice,
            lpPos.vestEndTimestamp
        );
    }

    /**
     * @notice Opens a new interest rate swap position with slippage protection
     * @dev Calculates the all-in swap rate (base + pool fee + risk premium), determines
     *      buyer and LP collateral requirements, assigns the swap to a time bucket,
     *      transfers buyer collateral in, and reserves LP collateral from the pool.
     *      The notionalAmount is denominated in swap token decimals (e.g., 100e6 for $100 USDC).
     * @param marketId The market to open a swap in
     * @param notionalAmount Notional size of the swap in swap token decimals
     * @param onBehalfOf The address that will own the swap position
     * @param rateBound Slippage bound on the swap rate. For BUY_FIXED, ceiling on swapRate (reverts if above);
     *        for BUY_FLOATING, floor on baseRate (reverts if below). Use type(int256).max for no limit.
     * @param maxMarkup Maximum allowed markup (utilizationFee + riskPremium) in WAD. 0 disables the check.
     * @param maxTotalIn Maximum allowed total tokens pulled from msg.sender (requiredBuyerCollateral +
     *        protocolFee + liquidationBounty). Use type(uint256).max for no limit. Required because
     *        calculateBuyerCollateral uses abs(baseRate), so rateBound alone does not bound the tokens
     *        spent — a favorable rate-bound check (BUY_FLOATING with baseRate above the floor, or
     *        BUY_FIXED with negative baseRate) can still inflate the posted collateral.
     * @return The unique swap ID
     */
    function buySwap(
        bytes32 marketId,
        uint256 notionalAmount,
        address onBehalfOf,
        int256 rateBound,
        uint256 maxMarkup,
        uint256 maxTotalIn
    ) external nonReentrant returns (bytes32) {
        // No auth check - buying swap is beneficial, caller pays
        if (onBehalfOf == address(0)) revert Errors.E103();

        // Storage pointers were going to mutate.
        Types.Market storage market = markets[marketId];
        _requireMarket(marketId);
        if (market.terminated) revert Errors.E304();
        Types.Pool storage pool = market.pool;

        // Poke + snapshot before the first oracle read (getBaseRateOracle below) so the
        // buyer is quoted off post-poke ring state. Hoisted from the pre-entry position
        // further down; nothing in between mutates the index, so the snapshot is the same.
        uint256 oracleIndex = updateMarketRateIndex(marketId);

        // Cache things to avoid future sloads.
        address referenceRateOracle = market.referenceRateOracle;
        uint256 leverageMultiplier = market.leverageMultiplier;
        uint256 swapTerm = market.swapTerm;

        int256 baseRate = Utils.getBaseRateOracle(market.baseSwapRateOracle, swapTerm);

        // A Cumulative reference oracle yields a monotone index, so the realized floating leg
        // is always >= 0 and its fair forward (baseRate) can never legitimately be negative.
        // On BUY_FIXED a negative baseRate is a mispriced/compromised fixed leg that would hand
        // the buyer a one-sided claim on LP backing (floating >= 0 > fixed at every settlement).
        // On BUY_FLOATING it opens a position every remaining-tenor consumer (MtM share price,
        // early exit, NAV views) immediately rejects with the same E512 — unpriceable and
        // un-exitable until maturity — so entry is gated symmetrically, before the rate-type
        // branch. Spot/SpotCompound references (e.g. perp funding) can legitimately
        // go negative, so only Cumulative markets are gated.
        Utils.requireNonNegativeCumulativeRate(baseRate, rateIndex.getConvention(referenceRateOracle));

        uint256 availableCollateral = totalLPAvailableCollateral(marketId);

        // Capacity gate uses SPOT liquidity — fresh deposits enable volume immediately.
        uint256 availableLiquidity = SwapFormulas.calculateAvailableLiquidity(
            availableCollateral,
            baseRate,
            swapTerm,
            leverageMultiplier
        );

        // Ensure notional is non-zero and sufficient liquidity exists
        Utils.validateSwapParams(notionalAmount, availableLiquidity);

        // Price the utilization fee against seasoned (EMA) liquidity, not spot, so a JIT LP
        // deposit can't suppress it then withdraw past the 1-block lock. This is
        // accrue-and-read: a buy changes lockedCollateral, not totalCollateral. Capacity stays
        // on spot liquidity (validateSwapParams above).
        uint256 utilizationFee = Utils.seasonedUtilizationFee(
            utilAcc[marketId],
            market,
            notionalAmount,
            baseRate,
            UTIL_AVG_WINDOW
        );

        // Get risk premium from oracle (returns 0 if oracle not set)
        uint256 riskPremium = Utils.getRiskPremiumOracleRate(market.riskPremiumOracle);

        // BUY_FLOATING: the floating leg rate depends on the cumulative index at settlement,
        // which isn't known at entry — so swapRate cannot be computed here.
        int256 swapRate;
        if (market.rateType == Types.RateType.BUY_FIXED) {
            swapRate = SwapFormulas.calculateSwapInterestRate(baseRate, utilizationFee);
            swapRate += SwapFormulas.safeCast(riskPremium);
        }

        // Slippage protection: type(int256).max disables the check
        // BUY_FIXED: buyer pays fixed (swapRate), reject if rate too HIGH (pays more)
        // BUY_FLOATING: buyer receives fixed (baseRate), reject if rate too LOW (receives less)
        if (rateBound != type(int256).max) {
            if (market.rateType == Types.RateType.BUY_FIXED) {
                if (swapRate > rateBound) revert Errors.E510();
            } else {
                if (baseRate < rateBound) revert Errors.E510();
            }
        }

        // Markup slippage protection: 0 disables the check
        if (maxMarkup != 0 && utilizationFee + riskPremium > maxMarkup) revert Errors.E511();

        // Pair-level collateral base rate. The two sides of a market are priced off separate base-rate
        // quotes: on a Cumulative pair the BUY_FIXED side reads the compounded-equivalent (bumped) quote
        // and the BUY_FLOATING side the un-bumped (raw) quote (enforced at creation, E613/E614), and any
        // convention may pair two differently-quoted base oracles. Buyer collateral is the LOSING side's
        // payout cap in a paired liquidation, while LP backing is the WINNING side's cap. Sizing buyer
        // collateral off this side's own (possibly lower) quote lets an equal-notional BUY_FIXED +
        // BUY_FLOATING hedge — whose floating legs cancel — confiscate less on the leg it loses than it
        // is paid on the leg it wins, turning the bumped-vs-raw spread into risk-free profit once both
        // legs saturate their caps. Size buyer collateral off the larger-magnitude quote
        // of this market and its twin, so the losing side's collateral always covers the winning side's
        // backing (bounded by the larger of the two own-rate backings). LP backing and the capacity gate
        // stay on this side's own rate: the pair's maximum backing is already covered by the raised
        // collateral, so LP capital efficiency and pool accounting are left untouched.
        int256 collateralBaseRate = baseRate;
        {
            bytes32 twinMarketId = market.correspondingMarketId;
            if (twinMarketId != bytes32(0)) {
                int256 twinBaseRate = Utils.getBaseRateOracle(markets[twinMarketId].baseSwapRateOracle, swapTerm);
                if (SwapFormulas.abs(twinBaseRate) > SwapFormulas.abs(baseRate)) {
                    collateralBaseRate = twinBaseRate;
                }
            }
        }

        // Calculate required collateral for buyer using abs(collateralBaseRate) + fees (returns collateral decimals, not USD)
        uint256 requiredBuyerCollateral = SwapFormulas.calculateBuyerCollateral(
            notionalAmount,
            collateralBaseRate,
            utilizationFee,
            riskPremium,
            swapTerm,
            leverageMultiplier
        );

        // Check pool has sufficient available collateral
        // Always use baseRate from oracle for LP collateral calculation (no fees)
        // calculateLPCollateral returns the required collateral in swap token decimals (same as notionalAmount)
        uint256 totalLpCollateralRequired = SwapFormulas.calculateLPCollateral(
            notionalAmount,
            baseRate,
            swapTerm,
            leverageMultiplier
        );

        // Reject swaps where either side's collateral is below the minimum threshold (prevents dust positions)
        if (requiredBuyerCollateral < market.minCollateral || totalLpCollateralRequired < market.minCollateral)
            revert Errors.E503();

        // Check pool has sufficient available collateral
        if (availableCollateral < totalLpCollateralRequired) revert Errors.E404();

        VirtualShareLib.consumeBuyRateLimit(
            buyRateLimit[marketId],
            utilAcc[marketId],
            marketId,
            pool.totalCollateral,
            UTIL_AVG_WINDOW,
            totalLpCollateralRequired
        );

        // Fetch all fee config in a single external call (gas optimization)
        uint256 protocolFee = 0;
        uint256 creatorFeeShare;
        address protocolMultisig;
        {
            uint256 feeRate;
            (feeRate, creatorFeeShare, protocolMultisig) = admin.getFeeConfig();
            if (feeRate > 0) {
                // feeRate is capped at MAX_PROTOCOL_FEE_RATE (3% WAD) and swapTerm is uint32, so feeRate * swapTerm
                // <= ~1.3e26; mulDiv holds the notional product in 512 bits, avoiding overflow on large notionals.
                protocolFee = Math.mulDiv(notionalAmount, feeRate * swapTerm, SwapFormulas.SECONDS_IN_YEAR * SwapFormulas.WAD);
            }
        }

        // Calculate prefunded liquidation bounty (excluded from collateralBalance so bucket PnL cap is accurate)
        uint256 liquidationBounty = (requiredBuyerCollateral * market.liquidationIncentive) / WAD;

        // Total amount required from buyer (collateral + protocol fee + liquidation bounty)
        uint256 totalBuyerRequired = requiredBuyerCollateral + protocolFee + liquidationBounty;

        // Total-in slippage protection: caps the tokens pulled from msg.sender even when rateBound
        // and maxMarkup are satisfied. Required because calculateBuyerCollateral uses abs(baseRate),
        // so a favorable rate-bound check (higher baseRate for BUY_FLOATING, or a negative baseRate
        // for BUY_FIXED) can still inflate the posted collateral. Use type(uint256).max to disable.
        if (totalBuyerRequired > maxTotalIn) revert Errors.E513();

        address swapToken = market.swapToken;

        // Refuse swap entry when oracle index is at the floor to prevent entryFloatingIndex
        // from being stored at MIN_INDEX. Cumulative oracles are monotonically non-decreasing
        // so this only affects SpotRate/SpotCompoundRate markets.
        if (oracleIndex <= SwapFormulas.MIN_INDEX) revert Errors.E728();

        // Generate unique swap ID using Utils library
        bytes32 swapId = Utils.generateSwapId(marketId, onBehalfOf, block.timestamp, ++globalNonce);

        // Create buyer swap position
        Types.SwapPosition memory buyerSwapPosition = Types.SwapPosition({
            marketId: marketId,
            userAddress: onBehalfOf,
            settled: false,
            isEarlyExit: false,
            collateralBalance: requiredBuyerCollateral,
            notionalAmount: notionalAmount,
            baseRate: baseRate,
            swapRate: swapRate,
            entryTimestamp: block.timestamp,
            entryFloatingIndex: oracleIndex,
            poolCollateralBacking: totalLpCollateralRequired,
            utilFee: utilizationFee,
            riskPremium: riskPremium,
            liquidationBounty: liquidationBounty
        });

        // EFFECTS: Update all state before external calls (CEI pattern)
        swapPositions[swapId] = buyerSwapPosition;

        // Add swap to bucket for mark-to-market aggregation
        Utils.addSwapToBucket(
            buckets[marketId], buyerSwapPosition, market, rateIndex.getConvention(market.referenceRateOracle)
        );

        // Track swap in expiry queue for expired-unsettled gate
        expiryQueue[marketId].push(swapId);

        // Update pool collateral
        pool.lockedCollateral += totalLpCollateralRequired;

        // INTERACTIONS: All external calls last (CEI pattern)
        // Transfer collateral directly from buyer (replaces globalBuyerBalance mechanism)
        // SafeERC20 will revert if transfer fails (insufficient allowance or balance)
        uint256 balBefore = IERC20(swapToken).balanceOf(address(this));
        IERC20(swapToken).safeTransferFrom(msg.sender, address(this), totalBuyerRequired);

        // Fee-on-transfer / non-standard token guard: if the contract received less than the
        // nominal amount, the token is unsupported (see createMarket docs). Forego the protocol
        // fee entirely rather than push/escrow a nominal amount the token didn't fully deliver —
        // this keeps the protocol multisig from ever pulling swap collateral via an over-credited
        // fee. Standard tokens deliver exactly totalBuyerRequired, so this never fires for them.
        if (IERC20(swapToken).balanceOf(address(this)) - balBefore < totalBuyerRequired) {
            protocolFee = 0;
        }

        // Split the protocol fee: creator share and protocol share are pushed (gracefully) to the
        // marketOwner and multisig. The two legs fail differently — an undeliverable CREATOR share
        // rolls into the protocol share and ships to the multisig (no event), while an undeliverable
        // PROTOCOL share is refunded to the payer (ProtocolFeeForegone) rather than reverting. A zeroed
        // fee (non-standard token, above) is a no-op — distributeProtocolFee early-returns.
        Utils.distributeProtocolFee(
            swapToken,
            marketId,
            onBehalfOf,
            market.marketOwner,
            protocolMultisig,
            protocolFee,
            creatorFeeShare
        );

        // Emit event (using original amounts for external compatibility)
        emit SwapCreated(
            marketId,
            swapId,
            onBehalfOf,
            msg.sender,
            notionalAmount,
            requiredBuyerCollateral,
            totalLpCollateralRequired,
            swapRate, // all-in rate locked by buyer (base + pool fee + risk premium)
            baseRate,
            block.timestamp,
            oracleIndex,
            utilizationFee,
            riskPremium,
            uint32(swapTerm),
            uint8(market.rateType),
            protocolFee,
            liquidationBounty
        );

        return swapId;
    }

    /// @notice Returns the number of LP pool shares held by an address
    function getLpShares(bytes32 marketId, address lpAddress) external view returns (uint256) {
        return lpPositions[marketId][lpAddress].shares;
    }

    /// @notice Returns the burn-priced value of an LP's whole position in swap token decimals
    /// @dev Prices every share at the burn mark (getPoolBurnPrice — fair floored at
    ///      accrued-only), then applies the profit-vest cap when active — i.e. burn happens
    ///      at `min(burnPrice, entryPrice)` while `block.timestamp < vestEndTimestamp`.
    ///      Includes any share the last-LP guard retains: when this LP holds every share of
    ///      a pool with locked collateral, a full withdrawal burns all but one and pays one
    ///      share's value less, the retained share redeemable once the pool is idle. Other
    ///      `withdrawCollateral` gates (available collateral, expired-unsettled) also apply.
    ///      Rounds down. For the exact payout of a given withdrawal, use
    ///      `Views.previewWithdraw`. For the uncapped fair MtM value, compute
    ///      `shares × getPoolSharePrice / WAD` off-chain.
    function getLpValue(bytes32 marketId, address lpAddress) external view returns (uint256) {
        _requireMarket(marketId);
        Types.LpPosition storage lpPos = lpPositions[marketId][lpAddress];
        // Price through getPoolBurnPrice, exactly as withdrawCollateral does, so valuation and
        // the realized withdrawal never diverge. An idle pool (lockedCollateral == 0) is valued
        // at totalCollateral/totalShares with no oracle read, so getLpValue stays answerable -
        // and matches what a withdrawal would actually pay - even while the oracle is reverting.
        uint256 sharePrice = getPoolBurnPrice(marketId);

        // Apply profit-vest cap if active. Mirrors withdrawCollateral enforcement so
        // external callers see the same effective burn price the contract would use.
        if (block.timestamp < lpPos.vestEndTimestamp && sharePrice > lpPos.entryPrice) {
            sharePrice = lpPos.entryPrice;
        }

        // shares is in swap token decimals, sharePrice is in WAD
        // shares * sharePrice / WAD gives value in swap token decimals
        return Math.mulDiv(lpPos.shares, sharePrice, WAD);
    }

    /// @notice Returns aggregate pool metrics: total shares, total collateral, and locked collateral
    function getPoolMetrics(
        bytes32 marketId
    ) external view returns (uint256 totalShares, uint256 totalCollateral, uint256 lockedCollateral) {
        Types.Pool storage pool = markets[marketId].pool;
        return (pool.totalShares, pool.totalCollateral, pool.lockedCollateral);
    }

    /**
     * @notice Initiates early exit for one or more swap positions before their expiry. A buyer who owes
     *         pays the loss plus the market's early exit fee. A buyer who is owed receives the net less
     *         the fee, or, on an earlyExitGainCapped market, exactly what they posted (collateral +
     *         bounty): the pool retains the whole net, so an early exit can only realize losses.
     * @dev Marks each swap as isEarlyExit, then delegates to _settleSwaps for settlement.
     *      Reverts if early exit is disabled for the market or if any swap is already expired/settled.
     *      Reverts (E611 on an invalid reading) if the base-rate oracle cannot give a valid quote for
     *      the swap's remaining tenor, or for its bucket's average tenor with and without the swap.
     * @param requests Array of (swapId, minExitAmount) pairs. minExitAmount of 0 skips slippage check.
     * @param onBehalfOf The swap owner (requires authorization)
     * @return results Per-swap settlement result (amount and net recipient)
     */
    function exitSwapEarly(
        Types.ExitRequest[] calldata requests,
        address onBehalfOf
    ) external nonReentrant returns (Types.SettlementResult[] memory results) {
        if (!_isSenderAuthorized(onBehalfOf)) revert Errors.E206();

        bytes32[] memory swapIds = new bytes32[](requests.length);

        for (uint256 i = 0; i < requests.length; i++) {
            bytes32 swapId = requests[i].swapId;
            swapIds[i] = swapId;

            Types.SwapPosition storage swap = swapPositions[swapId];
            if (swap.entryTimestamp == 0) revert Errors.E500();
            if (swap.userAddress != onBehalfOf) revert Errors.E203();
            if (swap.settled) revert Errors.E501();
            if (swap.entryTimestamp >= block.timestamp) revert Errors.E506();

            bytes32 marketId = swap.marketId;
            Types.Market storage market = markets[marketId];
            if (!market.earlyExitAllowed) revert Errors.E550();

            uint256 swapExpiry = swap.entryTimestamp + market.swapTerm;
            // At exact maturity, settle via makePayment, not early exit.
            if (swapExpiry <= block.timestamp) revert Errors.E502();
            // After the maturity check so a matured swap reports E502 rather than tripping the gate on
            // itself; past this point the head can only be a bystander. A matured bystander forces
            // vestSettlementJump off its exact marginal mark onto the own-mark fallback, which can
            // miss the bucket's netting step. Refusing is safe: settling the
            // head is permissionless and needs less than this path does — normal expiry marks off the
            // stored swap.baseRate, while early exit reverts on a stale base quote — so the caller can
            // always clear it. _settleSwaps derives marketHasExpiredUnsettled from isEarlyExit on the
            // strength of this gate; every isEarlyExit writer must carry it.
            _revertIfExpiredUnsettled(marketId, market.swapTerm);

            swap.isEarlyExit = true;
        }

        results = _settleSwaps(swapIds);

        // Slippage protection: per-swap minimum buyer payout check.
        // Combines settlementPayouts (direct transfer) and escrowedCollateral (failed transfer fallback)
        // to capture the buyer's total entitlement regardless of whether the transfer succeeded.
        for (uint256 i = 0; i < requests.length; i++) {
            if (requests[i].minExitAmount == 0) continue;
            uint256 buyerPayout = settlementPayouts[swapIds[i]] + escrowedCollateral[swapIds[i]];
            if (buyerPayout < requests[i].minExitAmount) revert Errors.E552();
        }
    }

    /// @notice Transfers ownership of an active swap position to a new address
    /// @dev Authorization grants full control: an authorized operator may transfer the swap to any
    ///      non-zero address, including themselves (wrapper-custody), the original owner, or a
    ///      third party (marketplace sale). Symmetric with withdrawCollateral's receiver routing.
    function transferSwapPosition(bytes32 swapId, address newOwner, address onBehalfOf) external {
        if (!_isSenderAuthorized(onBehalfOf)) revert Errors.E206();
        if (newOwner == address(0)) revert Errors.E103();
        Types.SwapPosition storage swap = swapPositions[swapId];
        if (swap.entryTimestamp == 0) revert Errors.E500();
        if (swap.userAddress != onBehalfOf) revert Errors.E203();
        if (swap.settled) revert Errors.E501();

        swap.userAddress = newOwner;

        emit SwapTransferred(swapId, onBehalfOf, newOwner, msg.sender);
    }

    /// @notice Initiates a two-step market ownership transfer. Set newOwner to address(0) to cancel.
    function transferMarketOwnership(bytes32 marketId, address newOwner) external marketOwner(marketId) {
        pendingMarketOwner[marketId] = newOwner;
        emit MarketOwnershipTransferStarted(marketId, markets[marketId].marketOwner, newOwner);
    }

    /// @notice Completes a pending market ownership transfer. Must be called by the pending new owner.
    function acceptMarketOwnership(bytes32 marketId) external {
        _requireMarket(marketId);
        if (pendingMarketOwner[marketId] != msg.sender) revert Errors.E202();
        pendingMarketOwner[marketId] = address(0);
        markets[marketId].marketOwner = msg.sender;
        emit MarketOwnerChanged(marketId, msg.sender);
    }

    /**
     * @notice Sets the LP whitelist status for an address on a per-market basis
     * @dev When lpWhitelistEnabled is true, only whitelisted addresses can supply LP collateral.
     *      Enforced inline in supplyCollateral (E201 if not whitelisted).
     * @param marketId The market ID
     * @param lp The address to update
     * @param status True to whitelist, false to remove
     */
    function setMarketLpWhitelist(bytes32 marketId, address lp, bool status) external marketOwner(marketId) {
        if (!markets[marketId].lpWhitelistEnabled) revert Errors.E205();
        marketLpWhitelist[marketId][lp] = status;
        emit MarketLpWhitelistUpdated(marketId, lp, status);
    }

    /// @notice Caps the LP collateral buys can lock per SwapFormulas.BUY_RATE_WINDOW, as a WAD fraction
    ///         of the pool (0 = disabled). Markets start at createMarket's buyRateLimitWad. Tightening is
    ///         immediate; loosening waits SwapFormulas.BUY_RATE_LOOSEN_DELAY. See VirtualShareLib.setBuyRateLimit.
    function setBuyRateLimit(bytes32 marketId, uint64 maxWad) external marketOwner(marketId) {
        _setBuyRateLimit(marketId, maxWad);
    }

    /// @dev Single delegatecall site for the owner setter and the two creation-time seeds.
    function _setBuyRateLimit(bytes32 marketId, uint64 maxWad) private {
        VirtualShareLib.setBuyRateLimit(buyRateLimit[marketId], marketId, maxWad);
    }

    /// @notice Permanently terminates a market, preventing new swaps (irreversible, settlements still allowed)
    function terminateMarket(bytes32 marketId) external marketOwner(marketId) {
        if (markets[marketId].terminated) revert Errors.E304();
        markets[marketId].terminated = true;
        emit MarketAdminChange(marketId, "terminateMarket", true);
    }

    /**
     * @notice Liquidate an underwater swap position
     * @dev Liquidation is based on accrued payments only, not projected future payments
     * @param swapId The swap identifier
     */
    function liquidateSwap(bytes32 swapId) external nonReentrant {
        Types.SwapPosition storage swap = swapPositions[swapId];
        bytes32 marketId = swap.marketId;

        Types.Market storage market = markets[marketId];

        // Update rate index (and poke pokeable oracles) before liquidation
        uint256 oracleIndex = updateMarketRateIndex(marketId);
        uint256 buyerCollateral = swap.collateralBalance;
        uint256 poolCollateral = swap.poolCollateralBacking;

        // Age the EMA on the PRE-liquidation pool and clamp it there (the returned min), exactly as
        // supplyCollateral does. Liquidation realizes P&L into pool.totalCollateral, and
        // Utils.accrueUtilAvg requires the pre-mutation total: without this a buyer-side liquidation
        // (a pure pool gain) landed in an accumulator that was already a full window stale, so the
        // next buy in the same block projected the post-gain spot across the whole window and priced
        // the realized gain as if it had been resident all along. Liquidation is permissionless, so
        // that ordering is attacker-selectable — see M19PoolGainSeasoning_Resolved.t.sol.
        _accrueUtilAvgPreMutation(marketId, market.pool);

        // Execute liquidation and pass msg.sender as liquidator
        (
            bool isBuyerLiquidatable,
            bool isPoolLiquidatable,
            uint256 buyerCollateralReleased,
            uint256 lpCollateralReleased,
            uint256 amountSettled,
            int256 floatingRate,
            bool collateralZeroed,
            uint256 liquidatorReward
        ) = Utils.liquidateSwap(
                swapId,
                market,
                swapPositions,
                buckets[marketId],
                msg.sender,
                oracleIndex,
                escrowedCollateral,
                rateIndex.getConvention(market.referenceRateOracle),
                vestingReserve[marketId],
                _hasExpiredUnsettled(marketId, market.swapTerm)
            );

        // Advance expiry queue pointer past settled entries
        Utils.tryAdvanceExpiryPointer(expiryQueue[marketId], expiryQueuePointer, swapPositions, marketId);

        // Record payout for wrapper pattern (avoids balance-diff accounting)
        settlementPayouts[swapId] = buyerCollateralReleased;

        // Emit event if a pool-side liquidation drained pool collateral to zero, matching
        // the settlement path's PoolCollateralZeroed signal.
        if (collateralZeroed) {
            emit PoolCollateralZeroed(marketId);
        }

        // Utils.liquidateSwap reverts (E507) unless exactly one side is liquidatable,
        // so the pool-side values are simply the buyer-side ternary complements.
        address liquidatedParty = isBuyerLiquidatable ? swap.userAddress : address(0);
        uint256 collateralTransferred = isBuyerLiquidatable ? buyerCollateral : poolCollateral;

        // Emit liquidation-specific event
        emit SwapLiquidated(
            marketId,
            swapId,
            liquidatedParty,
            isBuyerLiquidatable,
            isPoolLiquidatable,
            collateralTransferred,
            msg.sender
        );

        // Emit unified SwapClosed event for indexer.
        // floatingRate is the rate that drove the liquidation decision inside
        // Utils.calculateLiquidationObligation — reused here, not recomputed.
        emit SwapClosed(
            marketId,
            swapId,
            swap.userAddress,
            msg.sender,
            2, // closureType: liquidated
            buyerCollateralReleased,
            lpCollateralReleased,
            amountSettled,
            amountSettled, // totalPaymentsMade
            isBuyerLiquidatable ? uint8(0) : uint8(1), // netRecipient: buyer liquidated → LP gets, pool liquidated → buyer gets
            0, // floatingPayment: not computed for liquidations
            0, // fixedPayment: not computed for liquidations
            0, // earlyExitFee: not applicable for liquidations
            floatingRate,
            // netSettlement: signed realized transfer (buyer perspective). Buyer liquidated → buyer pays
            // the pool (−); pool liquidated → buyer receives (+). Magnitude is amountSettled.
            isBuyerLiquidatable ? -SwapFormulas.safeCast(amountSettled) : SwapFormulas.safeCast(amountSettled),
            liquidatorReward
        );
    }

    /// @notice Updates the oracle rate index for a market's reference rate oracle
    /// @dev Also pokes any of the market's oracles that advertise `IPokeable` (probed
    ///      live, once per spacing window), keeping their internal state (e.g. TWAR
    ///      buffers) fresh.
    ///      Pokes are best-effort and de-duplicated per oracle per block.
    ///
    ///      Deliberately NOT `nonReentrant`. `_settleSwaps` (called from `makePayment`,
    ///      which IS `nonReentrant`) self-calls this function via
    ///      `try this.updateMarketRateIndex {} catch {}` to refresh the snapshot
    ///      density needed by `getIndexAt` for expiry resolution; adding the guard
    ///      here would make that self-call always revert with the reentrancy error
    ///      and break every non-early-exit settlement (E450).
    ///
    ///      Reentrancy: the poke is a bounded-gas low-level call to oracle code
    ///      that runs *before* `rateIndex.update`. If an oracle's poke re-enters
    ///      a `nonReentrant` SwapCore function (buySwap, supplyCollateral,
    ///      liquidateSwap, makePayment), those engage their own fresh guard and
    ///      read `rateIndex.update` themselves, so any per-call state they need
    ///      is refreshed independently. Re-entry into `updateMarketRateIndex`
    ///      is short-circuited by the same-timestamp `lastPokes` check.
    /// @param marketId The market whose oracle index to update
    function updateMarketRateIndex(bytes32 marketId) public returns (uint256) {
        Types.Market storage market = markets[marketId];
        _requireMarket(marketId);
        // Poke before reading: if the reference oracle is itself pokeable, this
        // ensures rateIndex.update snapshots its freshest post-poke value.
        //
        // The entry paths (buySwap, supplyCollateral, non-idle withdrawCollateral,
        // liquidateSwap, early exit) call this internally instead of the bare
        // `rateIndex.update` so organic activity keeps pokeable TWAR rings (e.g.
        // IndexBaseRateV1) fresh without a keeper. `Admin.pokeMinSpacingSec` gates
        // the cost to one real poke per oracle per window; between windows the poke
        // is one SLOAD per slot. A poke that re-enters a `nonReentrant`
        // entry path trips that caller's already-engaged guard and is swallowed
        // like any other poke failure (`OraclePokeLib.poke` is bounded-gas with
        // swallowed reverts); the un-guarded self-call case is covered above.
        Utils.pokeMarketOracles(
            rateIndex,
            market.referenceRateOracle,
            market.baseSwapRateOracle,
            market.riskPremiumOracle,
            admin.pokeMinSpacingSec()
        );
        return rateIndex.update(market.referenceRateOracle);
    }

    /// @notice Returns stored index data for a given oracle address
    /// @param oracle The reference rate oracle address
    function getOracleIndexData(
        address oracle
    )
        external
        view
        returns (uint256 currentIndex, uint256 lastUpdate, Types.RateConvention convention, int256 cumulativeRateTime)
    {
        return rateIndex.getIndexData(oracle);
    }

    // ============ Public Functions ============

    /**
     * @notice Returns the mark-to-market LP share price using projected rates per bucket tenor
     * @dev Returns WAD (1e18) if the pool has no shares to prevent share price manipulation.
     *      Simulates the oracle index update for fresh pricing without mutating state.
     *
     *      NOTE: This function uses bucket-average expiry times, which can be slightly
     *      inaccurate when a bucket contains both expired and active swaps. Use
     *      getVirtualSharePrice() for exact pricing that virtually settles expired swaps.
     * @param marketId The market to query
     * @return Share price in WAD (1e18 = 1:1 with underlying)
     */
    function getPoolSharePrice(bytes32 marketId) public view returns (uint256) {
        Types.Market storage market = markets[marketId];
        _requireMarket(marketId);
        // Idle pools price oracle-free at totalCollateral/totalShares (answerable during an oracle
        // outage); active pools use the oracle mark. The still-withheld early-exit vesting is
        // subtracted inside, so the share price stays continuous across an early exit.
        return VirtualShareLib.poolSharePrice(market, buckets[marketId], rateIndex, vestingReserve[marketId]);
    }

    /**
     * @notice Returns the LP share price after virtually settling all expired unsettled swaps, marked
     *         per the requested mode. Delegates to VirtualShareLib via DELEGATECALL, giving the library
     *         direct storage access (markets, buckets, swapPositions, expiryQueue, rateIndex); it falls
     *         back to getPoolSharePrice() when no expired unsettled swaps exist.
     * @dev Modes (Types.PriceMode):
     *      - Fair: accrued + projected P&L per active bucket. Equals the non-virtual getPoolSharePrice
     *        whenever a withdrawal is possible (they diverge only inside the E415 expired-unsettled window).
     *      - AccruedOnly: drops each active bucket's projected leg — the same basis the liquidation
     *        trigger uses (Utils.isSwapLiquidatable). NOT a min with Fair, so it can exceed Fair;
     *        accrued-only > fair signals a forced exit would burn below the immediately-executable value.
     *        Approximate (bucket-averaged, reward-slack) — safe only as a guard threshold, never a mint/burn price.
     *      - Conservative: min(Fair, AccruedOnly) — projected losses count, projected gains don't, so the
     *        value never exceeds what a live pool-side liquidation would leave in the pool. Read by
     *        KairosMarketAdapter._realAssets so a Morpho-style vault cannot redeem idle cash against an
     *        optimistic mark before liquidation crystallizes the loss. Direct-LP withdrawals apply the
     *        same min via getPoolBurnPrice (without the virtual settlement of expired swaps, which the
     *        E415 gate rules out on that path).
     * @param marketId The market to query
     * @param mode Valuation mode (Fair / AccruedOnly / Conservative)
     * @return Share price in WAD (1e18 = 1:1 with underlying)
     */
    function getVirtualSharePrice(bytes32 marketId, Types.PriceMode mode) external view returns (uint256) {
        return VirtualShareLib.computeVirtualSharePrice(
            markets[marketId],
            buckets[marketId],
            swapPositions,
            expiryQueue[marketId],
            expiryQueuePointer[marketId],
            rateIndex,
            mode,
            vestingReserve[marketId]
        );
    }

    /**
     * @notice The share price an immediate withdrawal burns at: the fair mark (getPoolSharePrice)
     *         floored at the accrued-only mark — the basis the liquidation trigger reads and the
     *         boundary a pool-side liquidation realizes. Used by withdrawCollateral and getLpValue;
     *         the per-LP profit-vest cap applies on top. See VirtualShareLib.poolBurnPrice for the
     *         full contract and its known slack.
     * @param marketId The market to query
     * @return Burn share price in WAD (before any per-LP profit-vest cap)
     */
    function getPoolBurnPrice(bytes32 marketId) public view returns (uint256) {
        Types.Market storage market = markets[marketId];
        _requireMarket(marketId);
        return VirtualShareLib.poolBurnPrice(market, buckets[marketId], rateIndex, vestingReserve[marketId]);
    }

    /**
     * @notice Both transactable share prices in one read: `mintPrice` is what supplyCollateral
     *         mints at (accrued-only conservative upper bound, undeducted for vesting) and
     *         `burnPrice` what withdrawCollateral burns at (before the per-LP profit-vest cap —
     *         getLpValue applies it). (1e18, 1e18) for an empty pool, mirroring the deposit path.
     * @dev Display/integration helper; one delegatecall computes both prices off a shared bucket
     *      scan. Returns values even in states where the transactions themselves revert (E414
     *      underwater floor, E415 expired-unsettled) — gate on those separately.
     * @param marketId The market to query
     * @return mintPrice Deposit share price in WAD
     * @return burnPrice Withdrawal share price in WAD (== getPoolBurnPrice)
     */
    function getPoolMintAndBurnPrice(bytes32 marketId) external view returns (uint256 mintPrice, uint256 burnPrice) {
        Types.Market storage market = markets[marketId];
        _requireMarket(marketId);
        (burnPrice, mintPrice) =
            VirtualShareLib.poolMintAndAnchorPrices(market, buckets[marketId], rateIndex, vestingReserve[marketId]);
    }

    /// @notice The market's still-withheld settlement vesting, decaying linearly to zero at
    ///         `dripEnd`. Subtracted from every burn/NAV read while it is nonzero; the tokens
    ///         themselves stay in `pool.totalCollateral` and the outstanding LP shares keep their
    ///         pro-rata claim on it. Integrators valuing a held LP position add
    ///         `shares * vestingOutstanding / totalShares` back to the deducted mark.
    function vestingOutstanding(bytes32 marketId) external view returns (uint256) {
        _requireMarket(marketId);
        return VirtualShareLib.vestingOutstanding(vestingReserve[marketId]);
    }

    /// @notice True iff any occupied bucket has a buyer-side cap binding (a liquidatable buyer whose
    ///         liquidation would seize collateral into the pool). Non-maskable pending-recovery
    ///         signal; the permissionless adapter exit reads it off the withdrawal's own fold
    ///         (VirtualShareLib.withdraw), this view serves Views and tests.
    function anyBucketCapBinds(bytes32 marketId) external view returns (bool) {
        Types.Market storage market = markets[marketId];
        _requireMarket(marketId);
        return VirtualShareLib.anyBucketCapBinds(market, buckets[marketId], rateIndex);
    }

    // ============ View Helpers for Keepers ============

    /// @notice Returns a fresh oracle index for view-only paths (no state mutation)
    function getFreshIndex(bytes32 marketId) external view returns (uint256) {
        return Utils.getFreshIndex(markets[marketId].referenceRateOracle, rateIndex);
    }

    /// @notice Resolves the historical oracle index at a specific timestamp
    function getIndexAt(bytes32 marketId, uint256 targetTime) external view returns (uint256) {
        return rateIndex.getIndexAt(markets[marketId].referenceRateOracle, targetTime);
    }

    /**
     * @notice Ages a market's utilization EMA on the CURRENT (pre-mutation) pool and clamps it there.
     * @dev THE ORDERING RULE FOR `pool.totalCollateral`: call this immediately BEFORE any write to it.
     *      `SwapFormulas.projectUtilAvg` credits whatever spot it is handed with the full elapsed
     *      window, so mutating first and accruing later grants the new value residence time it never
     *      had — the seasoning bypass for settlement/liquidation gains, and the JIT-deposit vector for LP
     *      supply. Storing the clamped `min(EMA, spot)` return (not the raw EMA) also ratchets a
     *      stale-high average down to real backing after a loss. `withdrawCollateral` deliberately
     *      does NOT use this: it discards the return and hard-ratchets to the POST-withdrawal pool.
     * @param marketId The market whose accumulator to age
     * @param pool That market's pool, still holding its pre-mutation totalCollateral
     */
    function _accrueUtilAvgPreMutation(bytes32 marketId, Types.Pool storage pool) private {
        utilAcc[marketId].avgTotalCollateral =
            Utils.accrueUtilAvg(utilAcc[marketId], pool.totalCollateral, UTIL_AVG_WINDOW);
    }

    /// @notice Returns the expiry queue length and current pointer for a market in a single call
    /// @dev Combines the previous getExpiryQueueLength + getExpiryQueuePointer getters.
    function getExpiryQueueState(bytes32 marketId) external view returns (uint256 length, uint256 pointer) {
        return (expiryQueue[marketId].length, expiryQueuePointer[marketId]);
    }

    /// @notice Returns the swap ID at a given index in the expiry queue
    function getExpiryQueueEntry(bytes32 marketId, uint256 index) external view returns (bytes32) {
        return expiryQueue[marketId][index];
    }

    /**
     * @notice Returns the available LP collateral for a market
     * @param marketId The market identifier
     * @return The available collateral amount
     */
    function totalLPAvailableCollateral(bytes32 marketId) public view returns (uint256) {
        Types.Pool storage pool = markets[marketId].pool;
        // Note: withheld early-exit vesting is NOT subtracted here. It is excluded from the share
        // PRICE (getPoolSharePrice), which is what defeats the JIT skim; because every withdrawal is
        // priced at that lower price, LPs in aggregate can never pull more than NAV − outstanding, so
        // the withheld tokens stay in the pool without a capacity carve-out. Leaving capacity on the
        // full unlocked balance keeps that value productive (no throttle) instead of idle.
        return pool.totalCollateral - pool.lockedCollateral;
    }

    /// @notice Updates the oracle index and returns the fresh net amount for a swap
    /// @dev Useful for frontends to staticCall for a guaranteed-fresh P&L read. Routes through
    ///      `updateMarketRateIndex` like every other recording path, so a checkpointing reference
    ///      source is poked before its value becomes the shared index floor.
    function getFreshSwapNetAmount(bytes32 swapId) external returns (uint256 netAmount, uint8 netRecipient) {
        updateMarketRateIndex(swapPositions[swapId].marketId);
        return getSwapNetAmount(swapId);
    }

    /**
     * @notice Gets the net payment obligation for a specific swap (MUST BE OPEN) and which party owes it
     * @dev Reverts E450 for an expired swap with no maturity-bracketing snapshot — even past
     *      the settlement grace period, where `makePayment` itself would fallback-settle.
     *      Settle the position to realize its value in that state.
     * @param swapId The swap ID to analyze
     * @return netAmount The net amount owed (always positive)
     * @return netRecipient Who would receive the net amount (0 = LP receives, 1 = buyer receives)
     */
    function getSwapNetAmount(bytes32 swapId) public view returns (uint256 netAmount, uint8 netRecipient) {
        return Utils.getSwapNetAmount(swapId, swapPositions, markets, rateIndex);
    }

    /**
     * @notice Buyer-side claimable value of a swap as if settlement were called this block
     * @dev Unsettled swaps: live early-exitable swaps return the more conservative of the
     *      liquidation-aware accrued value and the immediate early-exit closeout value
     *      (so an adverse remaining-term base-rate move is reflected in NAV);
     *      expired swaps return the exact settlement-equivalent value (collateral +
     *      bounty + pool-side receipt) since no liquidator can fire after expiry.
     *      Settled-but-unpruned swaps: returns any escrowed collateral (failed-transfer
     *      fallback). Successful payouts have already left to the recipient's balance,
     *      and settlementPayouts/escrow are mutually exclusive per swap, so escrow is
     *      the only remaining on-core buyer claim. The settled branch reads a single
     *      packed slot, so callers can value every tracked swap with one call and skip
     *      the full swapPositions struct read.
     *
     *      Like getSwapNetAmount, reverts E450 for an expired swap with no
     *      maturity-bracketing snapshot — even past the settlement grace period, where
     *      `makePayment` itself would fallback-settle. Settle the position to realize
     *      its value in that state.
     * @param swapId The swap ID
     * @return buyerValue Amount the buyer would receive at settlement
     */
    function getBuyerSettlementValue(bytes32 swapId) public view returns (uint256 buyerValue) {
        if (swapPositions[swapId].settled) {
            return escrowedCollateral[swapId];
        }
        return VirtualShareLib.getBuyerSettlementValue(swapId, swapPositions, markets, rateIndex, earlyExitGainCapped);
    }

    /**
     * @notice Settles one or more expired or early-exited swap positions
     * @dev For each swap: updates the oracle index, calculates fixed and floating payments,
     *      determines net obligation, transfers tokens between buyer and LP pool,
     *      releases collateral, and updates bucket-level P&L tracking.
     *      Can be called by anyone (permissionless settlement).
     * @param swapIds Array of swap IDs to settle
     * @return results Per-swap settlement result (amount, net recipient). Entries for
     *         already-settled IDs are skipped and left zero-initialized — read
     *         settlementPayouts[swapId] for the payout; do not treat a zero slot as a
     *         zero-net settlement.
     */
    function makePayment(
        bytes32[] calldata swapIds
    ) public nonReentrant returns (Types.SettlementResult[] memory results) {
        results = _settleSwaps(swapIds);
    }

    /// @notice True while SwapCore is executing under its reentrancy guard (any state-changing
    ///         entrypoint, including settlement and liquidation).
    /// @dev Exposes the inherited ReentrancyGuard status. SwapPositionWrapper reads this from
    ///      inside a settlement-token callback to detect that a SwapCore call is mid-flight and
    ///      settlementPayouts/escrowedCollateral are not yet final, so it defers crediting to a
    ///      later (unlocked) call instead of recording a payout from inconsistent intermediate state.
    function isLocked() external view returns (bool) {
        return _reentrancyGuardEntered();
    }

    // ============ Internal Functions ============

    /**
     * @notice Internal settlement logic shared by makePayment and exitSwapEarly
     * @param swapIds Array of swap IDs to settle
     * @return results Per-swap settlement result (amount and net recipient)
     */
    function _settleSwaps(bytes32[] memory swapIds) internal returns (Types.SettlementResult[] memory results) {
        results = new Types.SettlementResult[](swapIds.length);

        for (uint256 i = 0; i < swapIds.length; i++) {
            bytes32 swapId = swapIds[i];

            // Validate swap exists. A nonexistent ID is a caller bug, so it still reverts.
            Types.SwapPosition storage swap = swapPositions[swapId];
            if (swap.entryTimestamp == 0) revert Errors.E500();
            // Idempotent: skip already-settled IDs instead of reverting, so a third party
            // pre-settling one ID can't poison a keeper's batch. Both callers can land here.
            // makePayment: any ID settled before the batch ran. exitSwapEarly: it pre-checks
            // `settled` (E501) for every request BEFORE any settlement runs, so a duplicate ID
            // clears validation on each occurrence — the first settles it and the rest reach
            // this guard. Skipping is safe: Utils.settleSwap flips `settled` before it moves
            // any value, so the payout, early-exit fee, collateral release and bucket removal
            // each happen exactly once, and exitSwapEarly's repeated `isEarlyExit = true` is an
            // idempotent write. The duplicate's `results` slot stays zero-initialized (see
            // makePayment's @return), and exitSwapEarly's slippage check keys
            // settlementPayouts/escrowedCollateral by swapId, so every occurrence compares its
            // minExitAmount against the one real payout.
            if (swap.settled) continue;

            bytes32 marketId = swap.marketId;
            Types.Market storage market = markets[marketId];

            // Check if swap is settleable (expired or early exit)
            uint256 swapExpiry = swap.entryTimestamp + market.swapTerm;
            if (swap.isEarlyExit) {
                swapExpiry = block.timestamp;
            }
            if (block.timestamp < swapExpiry) revert Errors.E506();

            // Base rate is only needed for early exit (projects remaining fixed-leg payments).
            // For normal expiry settlement uses stored swap.baseRate, so no oracle call is needed.
            // Only fetch a fresh baseRate when isEarlyExit — reverts if the oracle is stale.
            int256 baseRate;
            uint256 oracleIndex;
            uint256 expiryIndex;
            if (swap.isEarlyExit) {
                // Early exit prices current state — poke + take a fresh snapshot before
                // the base-rate read below (non-early-exit settlement pokes via the
                // updateMarketRateIndex self-call in the else branch).
                oracleIndex = updateMarketRateIndex(marketId);
                uint256 remainingTenor = market.swapTerm - (block.timestamp - swap.entryTimestamp);
                baseRate = Utils.getBaseRateOracle(market.baseSwapRateOracle, remainingTenor);
            } else {
                uint256 actualExpiry = swap.entryTimestamp + market.swapTerm;
                // Inside the settlement grace window, try for a REAL post-maturity
                // snapshot first: best-effort self-call (wraps the library-internal
                // update for try/catch) — succeeds whenever the oracle is readable
                // in this transaction.
                //
                // Past the grace window this uncapped attempt MUST be skipped: the
                // reference read in rateIndex.update forwards unbounded gas, so a
                // gas-burning oracle dependency could consume nearly everything
                // before reverting (try/catch keeps only EIP-150's 1/64), leaving
                // less than MIN_FALLBACK_ADJUDICATION_GAS and making
                // resolveExpiryIndex revert E451 at any transaction gas limit —
                // the dead-oracle fallback it guards would be unreachable. Instead,
                // resolveExpiryIndex makes the fixed-budget (gas-capped) update once
                // the grace has elapsed.
                bool inGrace = block.timestamp < actualExpiry + admin.settlementGracePeriodSec();
                if (inGrace) {
                    try this.updateMarketRateIndex(marketId) {} catch {}
                }
                // If no snapshot at or after maturity exists, refuse (E450) until the
                // admin-set grace period past maturity elapses; after that, fall back
                // to extrapolating the last-known index so a dead oracle cannot brick
                // settlement (and with it all LP supply/withdraw) forever. Engaging the
                // fallback also terminates the market pair (this market and its
                // correspondingMarketId twin) for new swaps.
                expiryIndex = Utils.resolveExpiryIndex(rateIndex, markets, marketId, actualExpiry, swapId, inGrace);
                // oracleIndex stays 0; Utils.settleSwap doesn't read it on this branch.
            }

            // Age the EMA on the PRE-settlement pool and clamp it there (the returned min), exactly
            // as supplyCollateral does. Settlement moves pool.totalCollateral in either direction and
            // Utils.accrueUtilAvg requires the pre-mutation total. Must stay INSIDE the loop: swapIds
            // may span markets and every iteration mutates its own pool, so a single hoisted accrual
            // would leave later iterations pricing against a stale accumulator. Within one block the
            // repeat is near-free (projectUtilAvg returns the stored average unchanged at elapsed==0)
            // and still ratchets the EMA down if an earlier iteration realized a loss.
            _accrueUtilAvgPreMutation(marketId, market.pool);

            // Settle the swap
            (
                uint256 amountSettled,
                uint256 buyerCollateralReleased,
                uint256 lpCollateralReleased,
                bool collateralZeroed,
                uint256 floatingPayment,
                uint256 fixedPayment,
                uint256 totalPaymentsMade,
                uint8 netRecipient,
                uint256 earlyExitFee,
                int256 floatingRate
            ) = Utils.settleSwap(
                    swap,
                    market,
                    buckets[marketId],
                    baseRate,
                    oracleIndex,
                    expiryIndex,
                    swapId,
                    escrowedCollateral,
                    rateIndex.getConvention(market.referenceRateOracle),
                    vestingReserve[marketId],
                    earlyExitGainCapped,
                    // marketHasExpiredUnsettled without the queue scan. A normal-expiry settlement is
                    // itself a matured-unsettled swap at this instant, so the predicate is true; an
                    // early exit passed exitSwapEarly's E415 gate, and nothing inside the tx can
                    // mature a swap (new buys are unmatured, the pointer only passes settled entries),
                    // so it is false. Utils.settleSwap reads it only on the early-exit path.
                    !swap.isEarlyExit
                );

            // Advance expiry queue pointer past settled entries
            Utils.tryAdvanceExpiryPointer(expiryQueue[marketId], expiryQueuePointer, swapPositions, marketId);

            results[i] = Types.SettlementResult(totalPaymentsMade, netRecipient);
            // Record payout for wrapper pattern (avoids balance-diff accounting). Written after
            // the settleSwap transfer; SwapPositionWrapper never reads it mid-settlement because
            // its crediting defers while isLocked() (the SwapCore reentrancy guard) is held.
            settlementPayouts[swapId] = buyerCollateralReleased;

            // Emit event if collateral was zeroed due to excessive losses
            if (collateralZeroed) {
                emit PoolCollateralZeroed(marketId);
            }

            emit SwapClosed(
                marketId,
                swapId,
                swap.userAddress,
                msg.sender,
                swap.isEarlyExit ? uint8(1) : uint8(0), // closureType: 0=expired, 1=earlyExit
                buyerCollateralReleased,
                lpCollateralReleased,
                amountSettled,
                totalPaymentsMade,
                netRecipient,
                floatingPayment,
                fixedPayment,
                earlyExitFee,
                floatingRate,
                // netSettlement: signed realized transfer (buyer perspective). netRecipient 1 = buyer
                // receives (+), 0 = LP receives i.e. buyer pays (−). Magnitude is amountSettled.
                netRecipient == 1 ? SwapFormulas.safeCast(amountSettled) : -SwapFormulas.safeCast(amountSettled),
                0 // liquidatorReward: settlement pays no liquidator (any prefunded bounty returns to the buyer)
            );
        }
    }

    /**
     * @notice Check if msg.sender is authorized to act on behalf of the given address
     * @param onBehalfOf The address to check authorization for
     * @return True if msg.sender is authorized
     */
    function _isSenderAuthorized(address onBehalfOf) internal view returns (bool) {
        return msg.sender == onBehalfOf || isAuthorized[onBehalfOf][msg.sender];
    }

    /// @notice Reverts E415 if the market has an expired but unsettled swap at the queue head.
    /// @dev Skips settled/deleted entries from the pointer (bounded scan) and tests the first live
    ///      one; also reverts, conservatively, if MAX_POINTER_ADVANCE is hit before finding it —
    ///      call advanceExpiryPointer() to catch the pointer up. The scan lives in
    ///      VirtualShareLib.hasExpiredUnsettledAtHead for EIP-170 headroom; the revert stays here so
    ///      E415 remains in SwapCore's ABI (name-based off-chain matchers).
    function _revertIfExpiredUnsettled(bytes32 marketId, uint256 swapTerm) internal view {
        if (_hasExpiredUnsettled(marketId, swapTerm)) {
            revert Errors.E415();
        }
    }

    /// @notice Reverts E300 unless the market exists. Shared body for the entry-point guards —
    ///         SwapCore's EIP-170 budget cannot afford an inlined copy per site. Takes the id, not
    ///         the storage pointer, so the mapping-slot hash is emitted once here; callers already
    ///         holding a pointer recompute it (gas, not bytecode).
    function _requireMarket(bytes32 marketId) internal view {
        if (!markets[marketId].exists) revert Errors.E300();
    }

    /// @notice The raw predicate behind E415 and the vesting gate's queue conjunct on the liquidation
    ///         path (PoolInternalsLib.vestSettlementJump). _settleSwaps does not evaluate it — there
    ///         it follows from isEarlyExit alone (see the Utils.settleSwap call). Shared body: two
    ///         inlined delegatecall sites do not fit SwapCore's EIP-170 budget.
    function _hasExpiredUnsettled(bytes32 marketId, uint256 swapTerm) internal view returns (bool) {
        return VirtualShareLib.hasExpiredUnsettledAtHead(
            expiryQueue[marketId], expiryQueuePointer[marketId], swapPositions, swapTerm
        );
    }

    /**
     * @notice Initializes a single market's storage, oracle index, and LP whitelist
     * @dev Called twice by createMarket (once for BUY_FIXED, once for BUY_FLOATING).
     *      Validates params, checks oracle interfaces, and auto-whitelists the creator as LP.
     * @param marketId The unique market identifier
     * @param params The market creation parameters
     */
    function _initializeMarket(bytes32 marketId, Types.CreateMarketParams memory params) internal {
        Utils.validateMarketParams(params);

        // Probe all three oracle slots for current health. The reference rate oracle is
        // probed here on every creation (not just the first market on it): rateIndex.initialize()
        // below reads it only on first use and is idempotent thereafter, so this is what stops a
        // later market reusing a now-unhealthy reference oracle.
        Utils.probeOraclesForMarketCreation(
            params.referenceRateOracle,
            params.rateConvention,
            params.baseSwapRateOracle,
            params.rateType,
            params.swapTerm,
            params.riskPremiumOracle
        );

        if (markets[marketId].exists) revert Errors.E301();

        // Poke BEFORE publishing the market and BEFORE rateIndex.initialize:
        //   - Pokeable oracles get their internal history refreshed (e.g. TWAR ring
        //     buffers); no read changes (see PRECONDITION below).
        //   - The external call to oracle.poke() runs while `market.exists` is
        //     still false and `lastUpdates[refOracle]` is still 0, so a
        //     reentrant `updateMarketRateIndex(marketId)` would revert E300
        //     (market not yet visible) — never observing the half-created
        //     market.
        Utils.pokeMarketOracles(
            rateIndex,
            params.referenceRateOracle,
            params.baseSwapRateOracle,
            params.riskPremiumOracle,
            admin.pokeMinSpacingSec()
        );

        // PRECONDITION (caller-enforced; not checked on-chain): every oracle on the
        // market must satisfy IPokeable's read-invariance contract (interfaces/External.sol).
        // The NAV views (getVirtualSharePrice, getLpValue, the vault adapters'
        // realAssets()) cannot poke while updateMarketRateIndex is permissionless, so a
        // stale-until-poked feed would let anyone mark against the un-poked quote and
        // settle against the post-poke one.

        Utils.initializeMarket(marketId, allMarketIds, markets[marketId], params, earlyExitGainCapped);

        // Utilization-fee seasoning starts at market creation: every deposit, including the
        // market's first, ages through the full EMA window.
        utilAcc[marketId].lastUpdate = uint64(block.timestamp);

        // Initialize oracle index if this is the first market using this oracle
        rateIndex.initialize(params.referenceRateOracle, params.rateConvention);

        // Auto-whitelist market creator for LP if per-market whitelist is enabled
        if (params.lpWhitelistEnabled) {
            marketLpWhitelist[marketId][msg.sender] = true;
        }

        emit MarketCreated(
            marketId,
            msg.sender,
            params.referenceRateOracle,
            params.baseSwapRateOracle,
            params.swapToken,
            params.leverageMultiplier,
            params.swapTerm,
            params.rateType,
            params.correspondingMarketId
        );

        emit MarketConfigured(
            marketId,
            params.numBuckets,
            params.bucketInterval,
            params.utilFeeSlopeWad,
            params.kinkUtilization,
            params.maxKinkFeeWad,
            params.earlyExitFee,
            params.liquidationIncentive,
            params.riskPremiumOracle,
            params.lpWhitelistEnabled,
            msg.sender, // marketOwner is the creator
            params.minCollateral
        );
    }
}
