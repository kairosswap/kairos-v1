// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { Ownable2Step } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";

contract Admin is Ownable2Step {
    // Protocol fee state
    address public PROTOCOL_MULTISIG;
    uint256 public PROTOCOL_FEE_RATE = 0; // Fee rate in WAD (1e18 = 100%), 0 = disabled
    uint256 public constant MAX_PROTOCOL_FEE_RATE = 0.03e18; // 3% max cap

    // Protocol fee timelock
    uint256 public constant FEE_RATE_TIMELOCK = 3 days;
    uint256 public pendingFeeRate;
    uint256 public pendingFeeActivationTime;

    // Creator fee share state (share of protocol fee sent to market creator)
    uint256 public CREATOR_FEE_SHARE = 0; // Share in WAD (1e18 = 100%), 0 = disabled
    uint256 public constant MAX_CREATOR_FEE_SHARE = 0.25e18; // 25% max cap

    // Creator fee share timelock
    uint256 public pendingCreatorFeeShare;
    uint256 public pendingCreatorFeeShareActivationTime;

    // Ownership transfer timelock
    uint256 public constant OWNERSHIP_TIMELOCK = 7 days;
    uint256 public pendingOwnerActivationTime;

    // Ownership renounce timelock (2x the transfer timelock)
    uint256 public constant RENOUNCE_TIMELOCK = 2 * OWNERSHIP_TIMELOCK;
    uint256 public pendingRenounceActivationTime;

    // Protocol multisig timelock (uses FEE_RATE_TIMELOCK)
    address public pendingProtocolMultisig;
    uint256 public pendingProtocolMultisigActivationTime;

    // Market creation fee state
    address public CREATE_MARKET_FEE_TOKEN;
    uint256 public CREATE_MARKET_FEE_AMOUNT;

    // Market creation fee timelock
    address public pendingCreateMarketFeeToken;
    uint256 public pendingCreateMarketFeeAmount;
    uint256 public pendingCreateMarketFeeActivationTime;

    /// @notice Minimum seconds between two pokes of the same oracle (consumed by
    ///         OraclePokeLib via SwapCore). Read live each call — no caching in
    ///         SwapCore. Owner-controlled, no timelock: operational tuning of
    ///         keeper-spam protection, not a value-at-risk parameter.
    uint32 public pokeMinSpacingSec = 3600; // 1 hour default

    /// @notice Floor on `pokeMinSpacingSec`. Setting below this is rejected.
    ///         Guards against effectively disabling the rate limit by accident
    ///         while still permitting fast pokes for high-frequency oracles.
    uint32 public constant MIN_POKE_MIN_SPACING_SEC = 60;

    /// @notice LP profit-vest window in seconds. While a position's vest is
    ///         active, withdrawals are silently CAPPED at the position's
    ///         entry sharePrice (burns price at min(current, entry)) —
    ///         defends LP shares against deposit ->
    ///         oracle-update -> withdraw NAV sandwich attacks. Read live by
    ///         SwapCore (`admin.lpProfitVestSeconds()`); changes apply only to
    ///         deposits made AFTER activation since `vestEndTimestamp` is
    ///         stamped at deposit time and never re-derived. A DECREASE is not
    ///         retroactive even via a later top-up: SwapCore ratchets an active
    ///         position's deadline forward only, so capital
    ///         already under a longer deadline keeps it until it lapses.
    ///
    ///         The right magnitude is driven by the slowest legitimate oracle
    ///         cadence across active markets. Both directions are timelocked
    ///         via `FEE_RATE_TIMELOCK`: shortening weakens the sandwich
    ///         defense; lengthening extends LPs' realizable-value lockup.
    ///         `[MIN_LP_PROFIT_VEST_SECONDS, MAX_LP_PROFIT_VEST_SECONDS]`
    ///         brackets operational sanity.
    uint256 public lpProfitVestSeconds = 12 hours;

    /// @notice Hard floor on `lpProfitVestSeconds`. Below this the sandwich
    ///         defense is effectively off — most public oracle paths can land
    ///         an update inside an hour.
    uint256 public constant MIN_LP_PROFIT_VEST_SECONDS = 1 hours;

    /// @notice Hard ceiling on `lpProfitVestSeconds`. Beyond this LP shares
    ///         become operationally illiquid for profit-taking.
    uint256 public constant MAX_LP_PROFIT_VEST_SECONDS = 7 days;

    // LP profit-vest window timelock
    uint256 public pendingLpProfitVestSeconds;
    uint256 public pendingLpProfitVestSecondsActivationTime;

    /// @notice Post-expiry window during which normal-expiry settlement still
    ///         requires a real at-or-after-maturity reference-oracle snapshot
    ///         (reverts E450 without one). Once `expiry + settlementGracePeriodSec`
    ///         elapses, settlement proceeds permissionlessly at the extrapolated
    ///         last-known index (Utils.resolveExpiryIndex) so a permanently dead
    ///         oracle cannot brick settlement and freeze LP ops forever.
    ///         Read live by SwapCore settlement — only on the no-snapshot branch.
    ///
    ///         Both directions are timelocked via `FEE_RATE_TIMELOCK`: shortening
    ///         accelerates stale-index settlement; lengthening extends the freeze
    ///         LPs and buyers must sit through during an oracle outage.
    uint256 public settlementGracePeriodSec = 14 days;

    /// @notice Hard floor on `settlementGracePeriodSec`. Must exceed the oracle
    ///         wrappers' 3-day DOWNSTREAM_TIMELOCK so governance always has time
    ///         to repoint a wrapper-fronted oracle to a live feed before the
    ///         extrapolation fallback becomes reachable.
    uint256 public constant MIN_SETTLEMENT_GRACE_PERIOD = 7 days;

    /// @notice Hard ceiling on `settlementGracePeriodSec`. An unbounded grace
    ///         would let a compromised owner re-create the permanent settlement
    ///         lockout this parameter exists to prevent.
    uint256 public constant MAX_SETTLEMENT_GRACE_PERIOD = 90 days;

    // Settlement grace period timelock
    uint256 public pendingSettlementGracePeriodSec;
    uint256 public pendingSettlementGracePeriodActivationTime;

    // Events
    event ProtocolFeeRateChanged(uint256 oldRate, uint256 newRate);
    event ProtocolFeeRateQueued(uint256 newRate, uint256 activationTime);
    event ProtocolMultisigChanged(address oldMultisig, address newMultisig);
    event ProtocolMultisigQueued(address newMultisig, uint256 activationTime);
    event OwnershipTransferQueued(address indexed newOwner, uint256 activationTime);
    event OwnershipTransferCancelled();
    event OwnershipRenounceQueued(uint256 activationTime);
    event OwnershipRenounceCancelled();
    event OwnershipRenounced();
    event MarketCreationFeeTokenChanged(address oldToken, address newToken);
    event MarketCreationFeeAmountChanged(uint256 oldAmount, uint256 newAmount);
    event MarketCreationFeeQueued(address newToken, uint256 newAmount, uint256 activationTime);
    event MarketCreationFeeCancelled();
    event CreatorFeeShareQueued(uint256 newShare, uint256 activationTime);
    event CreatorFeeShareChanged(uint256 oldShare, uint256 newShare);
    event CreatorFeeShareCancelled();
    event PokeMinSpacingSecChanged(uint32 oldValue, uint32 newValue);
    event LpProfitVestSecondsQueued(uint256 newValue, uint256 activationTime);
    event LpProfitVestSecondsChanged(uint256 oldValue, uint256 newValue);
    event SettlementGracePeriodQueued(uint256 newValue, uint256 activationTime);
    event SettlementGracePeriodChanged(uint256 oldValue, uint256 newValue);

    constructor(address multisig, uint256 feeRate, address marketFeeToken, uint256 marketFeeAmount) Ownable(msg.sender) {
        if (multisig != address(0)) {
            PROTOCOL_MULTISIG = multisig;
        }
        if (feeRate > 0) {
            require(multisig != address(0), "Multisig not set");
            require(feeRate <= MAX_PROTOCOL_FEE_RATE, "Rate exceeds max");
            PROTOCOL_FEE_RATE = feeRate;
        }
        if (marketFeeAmount > 0) {
            require(multisig != address(0), "Multisig not set");
            CREATE_MARKET_FEE_TOKEN = marketFeeToken;
            CREATE_MARKET_FEE_AMOUNT = marketFeeAmount;
        }
    }

    // Ownership transfer with timelock
    function transferOwnership(address newOwner) public override onlyOwner {
        require(newOwner != address(0), "Invalid Owner 0x0");
        pendingOwnerActivationTime = block.timestamp + OWNERSHIP_TIMELOCK;
        super.transferOwnership(newOwner);
        emit OwnershipTransferQueued(newOwner, pendingOwnerActivationTime);
    }

    function acceptOwnership() public override {
        require(pendingOwnerActivationTime != 0, "No pending transfer");
        require(block.timestamp >= pendingOwnerActivationTime, "Timelock not elapsed");
        pendingOwnerActivationTime = 0;
        super.acceptOwnership();
    }

    function cancelOwnershipTransfer() external onlyOwner {
        require(pendingOwnerActivationTime != 0, "No pending transfer");
        pendingOwnerActivationTime = 0;
        super.transferOwnership(address(0));
        emit OwnershipTransferCancelled();
    }

    /// @notice Queue an ownership renouncement (subject to RENOUNCE_TIMELOCK, 2x the
    ///         transfer timelock). Cancellable via cancelRenounceOwnership until activated.
    ///         Re-queueing resets the timelock.
    function queueRenounceOwnership() external onlyOwner {
        pendingRenounceActivationTime = block.timestamp + RENOUNCE_TIMELOCK;
        emit OwnershipRenounceQueued(pendingRenounceActivationTime);
    }

    /// @notice Activate a matured renouncement — force-sets owner to address(0) forever.
    ///         Also clears any pending ownership transfer.
    function renounceOwnership() public override onlyOwner {
        require(pendingRenounceActivationTime != 0, "No pending renounce");
        require(block.timestamp >= pendingRenounceActivationTime, "Timelock not elapsed");
        pendingRenounceActivationTime = 0;
        pendingOwnerActivationTime = 0;
        super.renounceOwnership();
        emit OwnershipRenounced();
    }

    function cancelRenounceOwnership() external onlyOwner {
        require(pendingRenounceActivationTime != 0, "No pending renounce");
        pendingRenounceActivationTime = 0;
        emit OwnershipRenounceCancelled();
    }

    // Protocol fee admin functions

    /// @notice Queue a new protocol fee rate (subject to FEE_RATE_TIMELOCK).
    ///         Rate must be > 0; use disableProtocolFee() to set to 0 immediately.
    function queueProtocolFeeRate(uint256 rate) external onlyOwner {
        require(rate > 0, "Use disableProtocolFee");
        require(rate <= MAX_PROTOCOL_FEE_RATE, "Rate exceeds max");
        require(PROTOCOL_MULTISIG != address(0), "Multisig not set");
        pendingFeeRate = rate;
        pendingFeeActivationTime = block.timestamp + FEE_RATE_TIMELOCK;
        emit ProtocolFeeRateQueued(rate, pendingFeeActivationTime);
    }

    function activateProtocolFeeRate() external onlyOwner {
        require(pendingFeeActivationTime != 0, "No pending fee rate");
        require(block.timestamp >= pendingFeeActivationTime, "Timelock not elapsed");
        uint256 oldRate = PROTOCOL_FEE_RATE;
        PROTOCOL_FEE_RATE = pendingFeeRate;
        emit ProtocolFeeRateChanged(oldRate, pendingFeeRate);
        pendingFeeRate = 0;
        pendingFeeActivationTime = 0;
    }

    /// @notice Disable protocol fees immediately (always benefits users).
    ///         Also clears creator fee share since it's a share of the protocol fee.
    function disableProtocolFee() external onlyOwner {
        uint256 oldRate = PROTOCOL_FEE_RATE;
        PROTOCOL_FEE_RATE = 0;
        pendingFeeRate = 0;
        pendingFeeActivationTime = 0;
        emit ProtocolFeeRateChanged(oldRate, 0);

        uint256 oldShare = CREATOR_FEE_SHARE;
        CREATOR_FEE_SHARE = 0;
        pendingCreatorFeeShare = 0;
        bool hadPendingShare = pendingCreatorFeeShareActivationTime != 0;
        pendingCreatorFeeShareActivationTime = 0;
        if (oldShare > 0) {
            emit CreatorFeeShareChanged(oldShare, 0);
        }
        if (hadPendingShare) {
            emit CreatorFeeShareCancelled();
        }
    }

    // Creator fee share admin functions

    /// @notice Queue a new creator fee share (subject to FEE_RATE_TIMELOCK).
    ///         Share must be > 0; use disableCreatorFeeShare() to queue disabling.
    function queueCreatorFeeShare(uint256 share) external onlyOwner {
        require(share > 0, "Use disableCreatorFeeShare");
        require(share <= MAX_CREATOR_FEE_SHARE, "Share exceeds max");
        pendingCreatorFeeShare = share;
        pendingCreatorFeeShareActivationTime = block.timestamp + FEE_RATE_TIMELOCK;
        emit CreatorFeeShareQueued(share, pendingCreatorFeeShareActivationTime);
    }

    function activateCreatorFeeShare() external onlyOwner {
        require(pendingCreatorFeeShareActivationTime != 0, "No pending creator fee share");
        require(block.timestamp >= pendingCreatorFeeShareActivationTime, "Timelock not elapsed");
        uint256 oldShare = CREATOR_FEE_SHARE;
        CREATOR_FEE_SHARE = pendingCreatorFeeShare;
        emit CreatorFeeShareChanged(oldShare, pendingCreatorFeeShare);
        pendingCreatorFeeShare = 0;
        pendingCreatorFeeShareActivationTime = 0;
    }

    /// @notice Queue disabling creator fee share (subject to FEE_RATE_TIMELOCK).
    ///         Disabling hurts market creators, so it requires advance notice.
    function disableCreatorFeeShare() external onlyOwner {
        pendingCreatorFeeShare = 0;
        pendingCreatorFeeShareActivationTime = block.timestamp + FEE_RATE_TIMELOCK;
        emit CreatorFeeShareQueued(0, pendingCreatorFeeShareActivationTime);
    }

    /// @notice Bootstrap the protocol multisig. Direct set is only allowed before any multisig
    ///         is configured; once set, changes must go through queueProtocolMultisig / activateProtocolMultisig.
    function setProtocolMultisig(address multisig) external onlyOwner {
        require(multisig != address(0), "Invalid multisig address");
        require(PROTOCOL_MULTISIG == address(0), "Already set, use queue");
        PROTOCOL_MULTISIG = multisig;
        emit ProtocolMultisigChanged(address(0), multisig);
    }

    /// @notice Queue a new protocol multisig (subject to FEE_RATE_TIMELOCK).
    ///         Re-queueing overwrites any pending multisig and resets the timelock.
    ///         Rotation only — initial setup must go through setProtocolMultisig.
    function queueProtocolMultisig(address multisig) external onlyOwner {
        require(multisig != address(0), "Invalid multisig address");
        require(PROTOCOL_MULTISIG != address(0), "Multisig not set");
        pendingProtocolMultisig = multisig;
        pendingProtocolMultisigActivationTime = block.timestamp + FEE_RATE_TIMELOCK;
        emit ProtocolMultisigQueued(multisig, pendingProtocolMultisigActivationTime);
    }

    function activateProtocolMultisig() external onlyOwner {
        require(pendingProtocolMultisigActivationTime != 0, "No pending multisig");
        require(block.timestamp >= pendingProtocolMultisigActivationTime, "Timelock not elapsed");
        address oldMultisig = PROTOCOL_MULTISIG;
        PROTOCOL_MULTISIG = pendingProtocolMultisig;
        emit ProtocolMultisigChanged(oldMultisig, pendingProtocolMultisig);
        pendingProtocolMultisig = address(0);
        pendingProtocolMultisigActivationTime = 0;
    }

    // Market creation fee admin functions

    /// @notice Queue a new market creation fee config (subject to FEE_RATE_TIMELOCK).
    ///         Amount must be > 0; use disableMarketCreationFee() to disable immediately.
    /// @dev `token` (address(0) = native ETH) is trusted: choose a standard ERC20 with predictable,
    ///      bounded-gas `transfer()`. Delivery of the collected fee to PROTOCOL_MULTISIG is graceful
    ///      (Utils.deliverCreationFeeOrRefund) so an unreceivable token cannot brick market creation —
    ///      but that also means the fee can be foregone rather than collected. A token with unusually
    ///      expensive transfer logic lets a creator fail the delivery via the 63/64 gas-forwarding rule
    ///      while leaving enough gas for the refund, and a token-level pause or blacklist authority over
    ///      PROTOCOL_MULTISIG blocks delivery outright. Either way the payer is refunded and SwapCore
    ///      emits MarketCreationFeeForegone.
    function queueMarketCreationFee(address token, uint256 amount) external onlyOwner {
        require(amount > 0, "Use disableMarketCreationFee");
        require(PROTOCOL_MULTISIG != address(0), "Set multisig first");
        pendingCreateMarketFeeToken = token;
        pendingCreateMarketFeeAmount = amount;
        pendingCreateMarketFeeActivationTime = block.timestamp + FEE_RATE_TIMELOCK;
        emit MarketCreationFeeQueued(token, amount, pendingCreateMarketFeeActivationTime);
    }

    function activateMarketCreationFee() external onlyOwner {
        require(pendingCreateMarketFeeActivationTime != 0, "No pending market creation fee");
        require(block.timestamp >= pendingCreateMarketFeeActivationTime, "Timelock not elapsed");
        address oldToken = CREATE_MARKET_FEE_TOKEN;
        uint256 oldAmount = CREATE_MARKET_FEE_AMOUNT;
        CREATE_MARKET_FEE_TOKEN = pendingCreateMarketFeeToken;
        CREATE_MARKET_FEE_AMOUNT = pendingCreateMarketFeeAmount;
        emit MarketCreationFeeTokenChanged(oldToken, CREATE_MARKET_FEE_TOKEN);
        emit MarketCreationFeeAmountChanged(oldAmount, CREATE_MARKET_FEE_AMOUNT);
        pendingCreateMarketFeeToken = address(0);
        pendingCreateMarketFeeAmount = 0;
        pendingCreateMarketFeeActivationTime = 0;
    }

    /// @notice Disable market creation fee immediately (always benefits users).
    function disableMarketCreationFee() external onlyOwner {
        address oldToken = CREATE_MARKET_FEE_TOKEN;
        uint256 oldAmount = CREATE_MARKET_FEE_AMOUNT;
        CREATE_MARKET_FEE_TOKEN = address(0);
        CREATE_MARKET_FEE_AMOUNT = 0;
        pendingCreateMarketFeeToken = address(0);
        pendingCreateMarketFeeAmount = 0;
        bool hadPendingFee = pendingCreateMarketFeeActivationTime != 0;
        pendingCreateMarketFeeActivationTime = 0;
        if (oldToken != address(0)) {
            emit MarketCreationFeeTokenChanged(oldToken, address(0));
        }
        if (oldAmount > 0) {
            emit MarketCreationFeeAmountChanged(oldAmount, 0);
        }
        if (hadPendingFee) {
            emit MarketCreationFeeCancelled();
        }
    }

    // Protocol fee getter functions
    function getProtocolFeeRate() external view returns (uint256) {
        return PROTOCOL_FEE_RATE;
    }

    function getProtocolMultisig() external view returns (address) {
        return PROTOCOL_MULTISIG;
    }

    function getCreatorFeeShare() external view returns (uint256) {
        return CREATOR_FEE_SHARE;
    }

    /// @notice Returns all fee config in a single call (gas optimization)
    function getFeeConfig() external view returns (uint256 feeRate, uint256 creatorShare, address multisig) {
        return (PROTOCOL_FEE_RATE, CREATOR_FEE_SHARE, PROTOCOL_MULTISIG);
    }

    /// @notice Updates the protocol-wide oracle-poke rate limit. Owner only,
    ///         no timelock — operational keeper-spam tuning. Enforces a 60s
    ///         floor so this cannot be inadvertently set to ~0.
    function setPokeMinSpacingSec(uint32 newValue) external onlyOwner {
        require(newValue >= MIN_POKE_MIN_SPACING_SEC, "Below min spacing");
        uint32 oldValue = pokeMinSpacingSec;
        pokeMinSpacingSec = newValue;
        emit PokeMinSpacingSecChanged(oldValue, newValue);
    }

    // LP profit-vest window admin functions

    /// @notice Queue a new LP profit-vest window (subject to FEE_RATE_TIMELOCK).
    ///         Both directions go through the timelock — shortening weakens the
    ///         sandwich defense, lengthening extends LPs' realizable-value
    ///         lockup. Re-queueing overwrites any pending value and resets the
    ///         timelock.
    function queueLpProfitVestSeconds(uint256 newValue) external onlyOwner {
        require(newValue >= MIN_LP_PROFIT_VEST_SECONDS, "Below min vest");
        require(newValue <= MAX_LP_PROFIT_VEST_SECONDS, "Exceeds max vest");
        pendingLpProfitVestSeconds = newValue;
        pendingLpProfitVestSecondsActivationTime = block.timestamp + FEE_RATE_TIMELOCK;
        emit LpProfitVestSecondsQueued(newValue, pendingLpProfitVestSecondsActivationTime);
    }

    function activateLpProfitVestSeconds() external onlyOwner {
        require(pendingLpProfitVestSecondsActivationTime != 0, "No pending vest");
        require(block.timestamp >= pendingLpProfitVestSecondsActivationTime, "Timelock not elapsed");
        uint256 oldValue = lpProfitVestSeconds;
        lpProfitVestSeconds = pendingLpProfitVestSeconds;
        emit LpProfitVestSecondsChanged(oldValue, pendingLpProfitVestSeconds);
        pendingLpProfitVestSeconds = 0;
        pendingLpProfitVestSecondsActivationTime = 0;
    }

    // Settlement grace period admin functions

    /// @notice Queue a new settlement grace period (subject to FEE_RATE_TIMELOCK).
    ///         Both directions go through the timelock — shortening accelerates
    ///         extrapolated settlement of oracle-dead swaps, lengthening extends
    ///         the market freeze during an oracle outage. Re-queueing overwrites
    ///         any pending value and resets the timelock.
    function queueSettlementGracePeriod(uint256 newValue) external onlyOwner {
        require(newValue >= MIN_SETTLEMENT_GRACE_PERIOD, "Below min grace");
        require(newValue <= MAX_SETTLEMENT_GRACE_PERIOD, "Exceeds max grace");
        pendingSettlementGracePeriodSec = newValue;
        pendingSettlementGracePeriodActivationTime = block.timestamp + FEE_RATE_TIMELOCK;
        emit SettlementGracePeriodQueued(newValue, pendingSettlementGracePeriodActivationTime);
    }

    function activateSettlementGracePeriod() external onlyOwner {
        require(pendingSettlementGracePeriodActivationTime != 0, "No pending grace");
        require(block.timestamp >= pendingSettlementGracePeriodActivationTime, "Timelock not elapsed");
        uint256 oldValue = settlementGracePeriodSec;
        settlementGracePeriodSec = pendingSettlementGracePeriodSec;
        emit SettlementGracePeriodChanged(oldValue, pendingSettlementGracePeriodSec);
        pendingSettlementGracePeriodSec = 0;
        pendingSettlementGracePeriodActivationTime = 0;
    }
}
