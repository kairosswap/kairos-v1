// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import { IndexBaseRateV1, RawIndexBaseRateV1 } from "../../contracts/oracles/BaseRateAverageIndex/IndexBaseRateV1.sol";
import { IBaseRateMinimum } from "../../contracts/oracles/BaseRateAverageIndex/IBaseRateMinimum.sol";
import { MockCumulativeOnlyOracle } from "../mocks/MockCumulativeOnlyOracle.sol";
import { RiskRateOracle } from "../../contracts/oracles/RiskRateOracle.sol";
import { UpgradableSidedPremiumOracle } from "../../contracts/oracles/wrappers/UpgradableSidedPremiumOracle.sol";
import { ICumulativeRateOracle } from "../../contracts/interfaces/External.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";

/// @title OracleBaseTest
/// @notice Drop-in replacement for {BaseTest} that wires a real Cumulative market pair
///         (BUY_FIXED + BUY_FLOATING) on top of the *production* rate/premium oracle
///         contracts instead of {MockOracle}. Security PoCs that need to validate
///         oracle-manipulation findings against real oracle logic extend this instead of
///         {BaseTest} and get the identical public surface — same `fixedMarketId` /
///         `floatingMarketId`, `token`, actor addresses, and every `_buySwap` /
///         `_supplyCollateral` / `_settleSwap` helper.
///
///         What is REAL here (real on-chain logic, no fork required):
///           - Base swap-rate curve: `IndexBaseRateV1` (BUY_FIXED, compounded attestation)
///             and `RawIndexBaseRateV1` (BUY_FLOATING, raw attestation) — the trailing-TWAR
///             oracle with ring buffer, bracketing lookup, tenor bump, rollback guard.
///           - Risk premium: `RiskRateOracle` (EIP-712 N-of-M signed, tenor-bucketed,
///             circuit breakers) fronted by two `UpgradableSidedPremiumOracle` wrappers
///             (up side for BUY_FIXED, lo side for BUY_FLOATING) — the real governance/
///             timelock indirection SwapCore points at.
///
///         What is still mock (real adapters are fork-only — Aave/Compound/Morpho
///         cumulative indices live on mainnet): the *upstream* cumulative index sources
///         (`refSource`, `baseSource`) use `MockCumulativeOnlyOracle`. This is a real
///         `ICumulativeRateOracle` — it exercises the exact interface the production
///         rate oracles consume — but its index values are test-controlled. The reference
///         (settlement floating) slot is a `MockCumulativeOnlyOracle` directly, as the task
///         reference prescribes.
///
///         Manipulation surface for PoCs: `_moveBaseRate`, `_moveReferenceIndex`,
///         `_setReferenceProjectionRate`, `_moveRiskPremium`, and `_pokeBaseOracles`.
abstract contract OracleBaseTest is BaseTest {
    // ── Real-oracle constants ─────────────────────────────────────────
    /// @dev Large dated base timestamp so the real oracles' seed windows
    ///      (block.timestamp >= twarWindowSec, dated seed anchors) are satisfiable.
    uint256 internal constant ORACLE_SETUP_TIME = 1_700_000_000;
    uint256 internal constant RAY = 1e27;
    uint256 internal constant TWAR_WINDOW = 12 hours; // W: matches IndexBaseRateV1.t.sol
    uint256 internal constant YEAR_365 = 365 days; // == IndexBaseRateV1.SECONDS_IN_YEAR

    /// @dev Risk-premium signer keypair (mirrors RiskRateOracleCore.t.sol).
    uint256 internal constant RISK_SIGNER_PK = 0xA11CE;
    address internal riskSigner;

    // Risk oracle circuit-breaker config (mirrors RiskRateOracleCore.t.sol defaults).
    uint256 internal constant RISK_MAX_AGE = 24 hours;
    uint256 internal constant RISK_MAX_RATE_CHANGE = 0.02e18;
    int256 internal constant RISK_MAX_BOUND = 0.10e18;
    int256 internal constant RISK_MIN_BOUND = 0;
    int256 internal constant RISK_ABS_MAX = 0.20e18;
    int256 internal constant RISK_ABS_MIN = 0;
    uint256 internal constant RISK_MIN_INTERVAL = 1;

    // Initial curve values.
    int256 internal constant INITIAL_UP_PREMIUM = 0.01e18;
    int256 internal constant INITIAL_LO_PREMIUM = 0.005e18;

    // ── Real oracles ──────────────────────────────────────────────────
    /// @notice Upstream cumulative source feeding the reference (settlement floating) slot.
    MockCumulativeOnlyOracle public refSource;
    /// @notice Upstream cumulative source feeding BOTH base-rate curve oracles.
    MockCumulativeOnlyOracle public baseSource;
    /// @notice BUY_FIXED base-rate oracle — compounded-equivalent tenor quote (E613 gate).
    IndexBaseRateV1 public fixedBaseOracle;
    /// @notice BUY_FLOATING base-rate oracle — raw (un-bumped) tenor quote (E614 gate).
    RawIndexBaseRateV1 public floatingBaseOracle;
    /// @notice Shared dual-sided risk-premium source (EIP-712 signed).
    RiskRateOracle public riskRateOracle;
    /// @notice BUY_FIXED risk-premium wrapper (up side).
    UpgradableSidedPremiumOracle public fixedPremiumOracle;
    /// @notice BUY_FLOATING risk-premium wrapper (lo side).
    UpgradableSidedPremiumOracle public floatingPremiumOracle;

    // ── Setup ─────────────────────────────────────────────────────────

    /// @dev Fully overrides {BaseTest.setUp} (does NOT call super) so the market pair is
    ///      created against real oracles rather than mocks. Replicates BaseTest's actor +
    ///      core-contract + token deployment verbatim, then swaps the four oracle slots.
    function setUp() public virtual override {
        // Warp to the dated base time BEFORE deploying real oracles: they require
        // block.timestamp >= twarWindowSec and dated seed anchors.
        vm.warp(ORACLE_SETUP_TIME);

        // Actors (identical to BaseTest).
        lp1 = makeAddr("lp1");
        lp2 = makeAddr("lp2");
        lp3 = makeAddr("lp3");
        buyer1 = makeAddr("buyer1");
        buyer2 = makeAddr("buyer2");
        buyer3 = makeAddr("buyer3");
        liquidator = makeAddr("liquidator");

        // Core contracts (identical to BaseTest — test contract owns all).
        admin = new Admin(address(0), 0, address(0), 0);
        swapCore = deployCore(address(admin));

        // Test token (6 decimals like USDC).
        token = new TestERC20("Test USDC", "tUSDC", 6);

        // ── Reference (settlement floating) source ─────────────────────
        // A real ICumulativeRateOracle. Left auto-projecting (constructor defaults:
        // index = RAY, projectionRate = 5%) so the settlement index grows realistically.
        refSource = new MockCumulativeOnlyOracle();

        // ── Base-rate curve oracles (real IndexBaseRateV1 logic) ───────
        // Shared upstream source, frozen (projectionRate = 0) and seeded flat at RAY so
        // the historical (seed/head) anchors are RAY; the live index is then set to encode
        // the target realized-TWAR rate. Mirrors IndexBaseRateV1.t.sol exactly.
        baseSource = new MockCumulativeOnlyOracle();
        baseSource.setProjectionRate(0);
        baseSource.setCumulativeIndex(RAY);

        fixedBaseOracle = new IndexBaseRateV1(
            ICumulativeRateOracle(address(baseSource)),
            IBaseRateMinimum(address(0)), // no floor
            TWAR_WINDOW,
            TWAR_WINDOW, // minSpacing == window (safe config)
            uint64(ORACLE_SETUP_TIME - TWAR_WINDOW),
            uint192(RAY),
            "Kairos Real BUY_FIXED Base Rate"
        );
        // Shared-ring VIEW over the compounded fixed oracle (H-02): the floating side reads the same
        // ring, so createMarket's E615 gate passes and the two quotes can never invert.
        floatingBaseOracle = new RawIndexBaseRateV1(fixedBaseOracle);

        // Encode ~DEFAULT_BASE_RATE realized TWAR by lifting the live index above the flat
        // RAY historical anchors. Now getRateByTenor / getRates read valid and non-zero.
        baseSource.setCumulativeIndex(_ratioRay(DEFAULT_BASE_RATE));

        // ── Risk-premium oracle (real EIP-712 signed) + wrappers ───────
        riskSigner = vm.addr(RISK_SIGNER_PK);
        address[] memory signers = new address[](1);
        signers[0] = riskSigner;
        riskRateOracle = new RiskRateOracle(
            "Kairos Real Risk Premium Oracle",
            RISK_MAX_AGE,
            RISK_MAX_RATE_CHANGE,
            RISK_MAX_BOUND,
            RISK_MIN_BOUND,
            RISK_ABS_MAX,
            RISK_ABS_MIN,
            RISK_MIN_INTERVAL,
            _riskTenors(),
            signers,
            1, // requiredSignatures
            true // isPausable
        );

        // Post the initial curve BEFORE market creation: the creation probe reads
        // getRate() on each wrapper (→ getUp/LoRateByTenor), which must attest valid.
        _postRiskPremiums(_flatCurve(INITIAL_UP_PREMIUM), _flatCurve(INITIAL_LO_PREMIUM));

        // One RiskRateOracle, two side-flagged wrappers. defaultTenorSeconds == swapTerm.
        fixedPremiumOracle = new UpgradableSidedPremiumOracle(
            true, DEFAULT_SWAP_TERM, address(riskRateOracle), address(this)
        );
        floatingPremiumOracle = new UpgradableSidedPremiumOracle(
            false, DEFAULT_SWAP_TERM, address(riskRateOracle), address(this)
        );

        // ── Create the market pair against the REAL oracles ────────────
        // Same 20-arg createMarket call as BaseTest, swapping only the oracle addresses.
        (fixedMarketId, floatingMarketId) = swapCore.createMarket(
            address(refSource), // referenceRateOracle (cumulative)
            address(fixedBaseOracle), // fixedBaseSwapRateOracle (compounded attestation)
            address(floatingBaseOracle), // floatingBaseSwapRateOracle (raw attestation)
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
            address(fixedPremiumOracle), // fixed risk premium oracle (up side)
            address(floatingPremiumOracle), // floating risk premium oracle (lo side)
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

    // ── Manipulation helpers (for PoCs) ───────────────────────────────

    /// @notice Move BOTH real base-rate oracles' realized-TWAR read to `newRealizedRateWad`
    ///         (WAD APR) by lifting the shared source's live cumulative index above the flat
    ///         RAY historical anchors. Immediate — no warp/poke needed while the seed anchor
    ///         is still within `maxLiveGapSec` of the TWAR boundary (i.e. no long warp since
    ///         setUp). After a long warp, call {_pokeBaseOracles} first to re-anchor.
    /// @dev    `getRateByTenor(swapTerm)` on the BUY_FIXED oracle then reads ~`newRealizedRateWad`
    ///         with the compounding tenor bump; the BUY_FLOATING (raw) oracle reads it un-bumped.
    ///         Value must keep the live index above the oracle high-water (RAY) — any positive
    ///         APR does.
    function _moveBaseRate(int256 newRealizedRateWad) internal {
        baseSource.setCumulativeIndex(_ratioRay(newRealizedRateWad));
    }

    /// @notice Advance the base oracles' ring buffer: warps one `minSpacing` and pokes both,
    ///         laying fresh anchors so reads stay valid after time has moved on. Use before
    ///         {_moveBaseRate} when the PoC has warped well past setUp.
    function _pokeBaseOracles() internal {
        vm.warp(block.timestamp + TWAR_WINDOW);
        // Only the parent ring is poked; floatingBaseOracle is a view over it (no poke of its own).
        fixedBaseOracle.poke();
    }

    /// @notice Set the reference (settlement floating) source's cumulative index directly (RAY).
    ///         Manipulates the index the floating leg settles against.
    function _moveReferenceIndex(uint256 newRayIndex) internal {
        refSource.setCumulativeIndex(newRayIndex);
    }

    /// @notice Set the reference source's auto-projection rate (WAD APR) — controls how fast
    ///         the settlement floating index grows with elapsed time.
    function _setReferenceProjectionRate(int256 newRateWad) internal {
        refSource.setProjectionRate(newRateWad);
    }

    /// @notice Re-post a flat risk-premium curve (signed) at both `up` and `lo` sides.
    /// @dev    Real constraints apply: `observedAt` (== current `block.timestamp`) must be
    ///         strictly newer than the last post, and the per-side move must stay within
    ///         `RISK_MAX_RATE_CHANGE` unless the previous post is stale. PoCs must `vm.warp`
    ///         forward before calling.
    function _moveRiskPremium(int256 upWad, int256 loWad) internal {
        _postRiskPremiums(_flatCurve(upWad), _flatCurve(loWad));
    }

    // ── Internal: risk-premium posting / signing ──────────────────────

    /// @dev Posts an EIP-712-signed dual-sided curve with observedAt == now, deadline +1h.
    function _postRiskPremiums(int256[] memory up, int256[] memory lo) internal {
        uint256 observedAt = block.timestamp;
        uint256 deadline = block.timestamp + 1 hours;
        bytes[] memory sigs = _signRiskPremiums(up, lo, observedAt, deadline);
        riskRateOracle.postRiskPremiums(_riskTenors(), up, lo, observedAt, deadline, sigs);
    }

    /// @dev Cribbed from RiskRateOracleCore.t.sol:88-108 — struct-hash field order is
    ///      load-bearing (typehash, nonce, deadline, observedAt, tenorsHash, upHash, loHash).
    function _signRiskPremiums(
        int256[] memory up,
        int256[] memory lo,
        uint256 observedAt,
        uint256 deadline
    ) internal view returns (bytes[] memory sigs) {
        uint256[] memory tenors = _riskTenors();
        bytes32 structHash = keccak256(
            abi.encode(
                riskRateOracle.RISK_PREMIUM_UPDATE_TYPEHASH(),
                deadline,
                observedAt,
                keccak256(abi.encodePacked(tenors)),
                keccak256(abi.encodePacked(up)),
                keccak256(abi.encodePacked(lo))
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", riskRateOracle.domainSeparator(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(RISK_SIGNER_PK, digest);
        sigs = new bytes[](1);
        sigs[0] = abi.encodePacked(r, s, v);
    }

    /// @dev The four tenor buckets (strictly ascending). `swapTerm` (1 day) sits below the
    ///      shortest bucket, so wrapper reads use flat extrapolation of bucket[0].
    function _riskTenors() internal pure returns (uint256[] memory t) {
        t = new uint256[](4);
        t[0] = 7 days;
        t[1] = 14 days;
        t[2] = 30 days;
        t[3] = 90 days;
    }

    function _flatCurve(int256 v) internal pure returns (int256[] memory a) {
        a = new int256[](4);
        for (uint256 i = 0; i < 4; i++) a[i] = v;
    }

    // ── Internal: rate <-> RAY-index encoding ─────────────────────────

    /// @dev Cumulative index (RAY) whose growth over one TWAR window from a RAY base encodes
    ///      an annualized rate `rWad`. Identical to IndexBaseRateV1.t.sol `_ratioRay`.
    function _ratioRay(int256 rWad) internal pure returns (uint256) {
        int256 uWad = (rWad * int256(TWAR_WINDOW)) / int256(YEAR_365);
        int256 fWad = FixedPointMathLib.expWad(uWad);
        return uint256(fWad) * (RAY / WAD);
    }
}
