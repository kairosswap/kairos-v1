// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

interface IWETH {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function allowance(address owner, address spender) external view returns (uint256);
}

// Minimal ERC20 interface for decimals detection
interface IERC20Decimals {
    function decimals() external view returns (uint8);
}

interface IBaseSwapRateOracle {
    function baseSwapRateWad() external view returns (uint256);
}

interface ICollateralPriceOracle {
    function collateralPriceWad() external view returns (uint256);
}

interface IChainlinkOracle {
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
    function decimals() external view returns (uint8);
    function description() external view returns (string memory);
}

/// @notice Shared metadata for all Kairos oracle types.
/// @dev Implementations that may be wrapped by `BaseUpgradableOracleWrapper` must
///      additionally implement ERC-165 `supportsInterface(bytes4)` advertising both
///      `IOracleMetadata` and the specific read interface they implement
///      (`IRateOracle` / `ITenorRateOracle` / `ICumulativeRateOracle`).
///      This is intentionally not enforced by the interface itself so existing
///      non-wrapped oracles continue to compile unchanged.
interface IOracleMetadata {
    function decimals() external view returns (uint8);
    function description() external view returns (string memory);
}

/// @notice Read-only rate oracle — provides a single spot rate
/// @dev Precondition for adapters backing a RateConvention.SpotRate or .SpotCompoundRate market:
///      getRate() MUST clamp (saturate, never revert or return isValid=false) readings below a
///      feed-specific negative floor. RateIndexLib accumulates rate·time into an index floored at
///      MIN_INDEX; unbounded negative accrual pins the index to that floor, and BOTH spot conventions
///      then understate the floating leg at settlement because accrual below the floor is dropped.
///      A floor bounds the decay rate and keeps the pinned regime unreachable in practice. See the
///      RateConvention notes in Types.sol. Returning isValid=false instead of clamping bricks index
///      updates and blocks settlement, so the bound must saturate.
///      The first-party adapters carry a constructor-configured `minRateWad` for exactly this
///      (ChainlinkAdapter, PythAdapter); a third-party adapter must implement the same saturation.
///      Note this is an accounting bound, not a liveness one: deriveRateFromIndex takes the
///      SpotCompoundRate log as a difference of logs on the raw indices, so a floored index no longer
///      truncates a ratio to 0 and can no longer revert settlement/liquidation/MTM.
interface IRateOracle is IOracleMetadata {
    function getRate() external view returns (int256 rate, bool isValid);
}

/// @notice Unified tenor-dependent rate oracle — used for both base rate and risk rate oracles
interface ITenorRateOracle is IOracleMetadata {
    function getRateByTenor(uint256 tenorSeconds) external view returns (int256 rate, bool isValid);
    /// @notice Batch variant — returns interpolated rates for multiple tenors in a single call.
    ///         Used by SwapCore on the LP MtM critical path to amortise external-call overhead.
    function getRates(uint256[] calldata tenorSeconds) external view returns (int256[] memory rates, bool isValid);
}

/// @notice Optional capability advertised by a base-rate oracle whose per-tenor quote is a full-tenor
///         compounded-equivalent (bumped) rate B — i.e. B·tenor/YEAR == exp(r·tenor/YEAR) − 1. A `true`
///         answer tells the interim (accrued-only) valuation to accrue the fixed leg on the compounded
///         curve so it tracks a convex Cumulative floating leg; oracles quoting a simple/un-bumped rate
///         return `false` (or omit this interface, treated as `false`) and keep straight-line accrual.
///
/// @dev    IMPLEMENTER CONTRACT for a `true` return: the per-tenor rate B returned by `getRateByTenor`
///         MUST satisfy the identity `1 + B·tenor/YEAR == exp(r·tenor/YEAR)`, where `r` is the
///         continuously-compounded rate the quote represents. The consuming valuation recovers
///         `r = ln(1 + B·tenor/YEAR)·YEAR/tenor` and re-accrues as `exp(r·elapsed/YEAR) − 1`
///         (see `SwapFormulas.calculateCompoundAccruedFixedPayment`), so the compounded mark is only
///         correct when B was produced by exactly this bump. An oracle that returns `true` but bumps
///         with a different convention is still valued far more accurately than a `false`/straight-line
///         quote (the error is the small gap between two nearby convex curves, and it vanishes at
///         maturity where both collapse to the straight line), but a NEW opt-in oracle SHOULD match the
///         identity above — verify it with a round-trip test before pointing a market at it.
interface ICompoundedTenorQuote {
    function isCompoundedTenorQuote() external view returns (bool);
}

/// @notice Attestation binding a base-rate oracle to the SINGLE observation ring whose
///         snapshots produce its per-tenor quote. The compounded (BUY_FIXED) base oracle and
///         its raw (BUY_FLOATING) counterpart of a Cumulative market pair MUST report the same
///         ring address, so both quotes are two transforms — `(exp(r·T/YEAR) − 1)·YEAR/T` and
///         `r` — of ONE realized reading. Because the bump is convex (`exp(x) − 1 ≥ x`), a shared
///         reading guarantees `compoundedQuote ≥ rawQuote` at every block, which makes a paired
///         equal-notional BUY_FIXED + BUY_FLOATING position (whose floating legs cancel on the
///         shared reference index) always loss-making — closing the independent-ring inversion
///         and, with it, the transient-liquidity amplification that depended on it.
/// @dev    `baseRateRing()` returns `address(0)` for an oracle with no such ring (e.g. a
///         Chainlink-fed spot oracle). `createMarket` rejects a pair where either side advertises
///         a ring but the two do not resolve to the same non-zero ring (E615). Self-attested, like
///         `ICompoundedTenorQuote`: it guards against wiring two independent rings, not against an
///         oracle that lies about its ring — base oracles wired into a market are already trusted
///         for pricing correctness. The canonical `RawIndexBaseRateV1` / `RawMorphoBaseRateV1`
///         prove the relationship structurally: they hold no ring of their own and read their
///         compounded parent's, so their `baseRateRing()` cannot diverge from what they quote.
interface ISharedRingBaseRate {
    function baseRateRing() external view returns (address);
}

/// @notice Dual-sided premium oracle — exposes per-tenor "upper" (BUY_FIXED) and
///         "lower" (BUY_FLOATING) premiums from a single posting. Read by side-flagged
///         wrappers; SwapCore points each market side at its corresponding wrapper.
interface IDualSidedPremiumOracle is IOracleMetadata {
    function getUpRateByTenor(uint256 tenorSeconds) external view returns (int256 rate, bool isValid);
    function getLoRateByTenor(uint256 tenorSeconds) external view returns (int256 rate, bool isValid);
    function getUpRates(uint256[] calldata tenorSeconds) external view returns (int256[] memory rates, bool isValid);
    function getLoRates(uint256[] calldata tenorSeconds) external view returns (int256[] memory rates, bool isValid);
}

/// @notice For reference rate oracles that provide a cumulative index directly.
///         The cumulative index represents the total growth factor since some epoch,
///         normalized to RAY scale (1e27). Each adapter matches its source's native
///         convention (compound for Aave, simple for stETH, etc.).
interface ICumulativeRateOracle is IOracleMetadata {
    function getCumulativeIndex() external view returns (uint256 cumulativeIndex, bool isValid);
}

/// @notice Oracles that expose a permissionless keeper hook to advance their own
///         internal state (e.g. a TWAR ring buffer's observations). SwapCore opportunistically
///         calls this from `updateMarketRateIndex` and at market creation for any oracle slot
///         that advertises this interface via ERC-165. Implementations should be safe to call
///         from anyone and cheap to reject when called too early (e.g. revert `TooEarly`).
///         Pokeable oracles MUST also advertise `IPokeable` via `supportsInterface`.
interface IPokeable {
    function poke() external;
}

/// @notice Signed rate oracle — extends IRateOracle with EIP-712 N-of-M rate setting + admin
interface IKairosOracle is IRateOracle {
    function setRate(int256 newRate, uint256 deadline, bytes[] calldata signatures) external;
    function setMaxAge(uint256 newMaxAge) external;
    function setMaxRateChange(uint256 newMaxRateChange) external;
    function setRateBounds(int256 newMin, int256 newMax) external;
}

/// @notice Legacy owner-only oracle interface
interface IKairosOracleBeta {
    function setReferenceRate(int256 newRate) external;
    function getRate() external view returns (int256 rate, bool isValid);
    function decimals() external view returns (uint8);
    function description() external view returns (string memory);
}
