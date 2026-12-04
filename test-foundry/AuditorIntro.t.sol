// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import {BaseTest} from "./base/BaseTest.sol";
import {Errors} from "../contracts/lib/Errors.sol";
import {Utils} from "../contracts/lib/Utils.sol";
import {Types} from "../contracts/interfaces/Types.sol";
import {SwapFormulas} from "../contracts/lib/SwapFormulas.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title AuditorIntro — an executable walkthrough of KairosSwap for new auditors
///
/// @notice KairosSwap is an on-chain interest-rate swap protocol. Each "market" is
///         actually a pair (BUY_FIXED + BUY_FLOATING) over one ERC20 `swapToken`,
///         two oracles (a reference-rate oracle providing the floating index and a
///         tenor-aware base-swap-rate oracle providing the fixed leg) and a fixed
///         `swapTerm`. LPs supply the swap token to a share-based pool that backs
///         the floating side of every trade; buyers post a leveraged sliver of
///         collateral and receive a fixed-term position that nets fixed-vs-floating
///         obligations at expiry (`makePayment`), earlier voluntarily
///         (`exitSwapEarly`), or forcibly when underwater (`liquidateSwap`).
///         Rates/fees are WAD (1e18); oracle indices are RAY (1e27); token amounts
///         are in native token decimals (6 here, USDC-like).
///
/// @dev START HERE, THEN READ: contracts/CLAUDE.md — the authoritative architecture
///      doc (file map, lifecycle, invariants & gotchas list). Also read
///      contracts/interfaces/Types.sol first (struct/enum docs, incl. the
///      RateConvention floor hazards) and contracts/lib/Errors.sol.
///
///      ERROR-CODE FAMILY MAP (lib/Errors.sol):
///        E1xx  configuration            (admin address, creation fee plumbing)
///        E2xx  authorization            (whitelist, market owner, onBehalfOf)
///        E3xx  market                   (missing, duplicate, terminated)
///        E4xx  pool / collateral        (slippage, vest locks, expired-unsettled gate)
///          E45x  settlement index       (E450 = refuse to extrapolate)
///        E5xx  swap                     (slippage guards, liquidatable, early exit)
///        E6xx  oracle                   (probe failures, conventions, staleness)
///        E7xx  validation               (createMarket params, index-floor gates)
///
///      TESTS ARE NUMBERED FOR READING ORDER ONLY. Forge isolates state per test
///      (each test_XX runs against a fresh setUp), so chapters do not share state —
///      every chapter rebuilds exactly what it needs via BaseTest helpers
///      (_supplyCollateral, _buySwap, _advanceTimeAndIndex, _settleSwap).
contract AuditorIntroTest is BaseTest {
    // Standard chapter sizing: amounts in 1e6 (6-decimal token), rates in WAD.
    uint256 internal constant LP_DEPOSIT = 1_000_000e6; // $1M pool
    uint256 internal constant NOTIONAL = 10_000e6; //     $10k notional

    // ────────────────────────────────────────────────────────────────────────
    // Local mirror of the 22-field Market tuple (see test_01 for the warning).
    // ────────────────────────────────────────────────────────────────────────
    struct MarketView {
        address baseSwapRateOracle; //     0
        address referenceRateOracle; //    1
        address swapToken; //              2
        uint64 leverageMultiplier; //      3  ← BaseTest passes DEFAULT_LIQ_THRESHOLD here!
        uint32 swapTerm; //                4
        Types.RateType rateType; //        5
        uint32 numBuckets; //              6
        bool exists; //                    7
        bytes32 correspondingMarketId; //  8
        Types.Pool pool; //                9  (nested struct IS part of the getter tuple)
        uint256 utilFeeSlopeWad; //       10
        uint256 kinkUtilization; //       11
        uint256 maxKinkFeeWad; //         12
        bool earlyExitAllowed; //         13
        uint256 earlyExitFee; //          14
        uint256 liquidationIncentive; //  15
        bool terminated; //               16
        address marketOwner; //           17
        uint32 bucketInterval; //         18
        address riskPremiumOracle; //     19
        bool lpWhitelistEnabled; //       20
        uint88 minCollateral; //          21
    }

    /// @dev Single site for positional decoding of the auto-generated markets()
    ///      getter. See the WARNING in test_01 before touching this. We decode the
    ///      raw returndata into a mirror struct because a 22-way tuple destructure
    ///      is too deep for the EVM stack (even via-IR) — the same reason most
    ///      suites destructure with 21 commas and keep one field.
    function _market(bytes32 marketId) internal view returns (MarketView memory m) {
        (bool ok, bytes memory data) = address(swapCore).staticcall(
            abi.encodeWithSelector(swapCore.markets.selector, marketId)
        );
        assertTrue(ok, "markets() staticcall failed");
        m = abi.decode(data, (MarketView));
    }

    /// @dev Full positional decode of the 14-field swapPositions() tuple, via the
    ///      same raw-returndata trick (layout == Types.SwapPosition exactly).
    function _swap(bytes32 swapId) internal view returns (Types.SwapPosition memory p) {
        (bool ok, bytes memory data) = address(swapCore).staticcall(
            abi.encodeWithSelector(swapCore.swapPositions.selector, swapId)
        );
        assertTrue(ok, "swapPositions() staticcall failed");
        p = abi.decode(data, (Types.SwapPosition));
    }

    // ════════════════════════════════════════════════════════════════════════
    // CHAPTER 0 — What BaseTest builds for you (and every other Foundry suite)
    // ════════════════════════════════════════════════════════════════════════
    //
    // BaseTest (test-foundry/base/BaseTest.sol) deploys:
    //   * Admin(0,0,0,0)         → protocol fee rate 0, no multisig, no create fee
    //   * SwapCore(admin)        → ownerless; admin config comes from the Admin contract
    //   * three MockOracles      → reference 5%, base swap rate 5%, risk premium 0.1%
    //                              (the reference mock AUTO-PROJECTS its cumulative
    //                               index from elapsed time × current rate, so
    //                               vm.warp alone advances the floating index)
    //   * TestERC20, 6 decimals  → token amounts are 1e6-scaled, but ALL rates and
    //                              fees are WAD (1e18). Mixed scaling is a recurring
    //                              audit surface — see Utils.toWad / normalizeToWadSigned.
    //   * one createMarket call  → returns the PAIRED market IDs (BUY_FIXED and
    //                              BUY_FLOATING) sharing token/oracles/term, with
    //                              Cumulative rate convention, earlyExitAllowed=true
    //                              at a 1% fee, LP whitelist off, minCollateral=1.
    //
    // ⚠ NAMING TRAP: BaseTest's constant DEFAULT_LIQ_THRESHOLD (0.95e18) is passed
    //   as createMarket's `leverageMultiplier` parameter — despite its name it is
    //   NOT a liquidation threshold. leverageMultiplier is the WAD divisor in the
    //   collateral formulas (Types.Market field 3), so 0.95e18 < 1e18 means both
    //   sides post ~5% MORE than 1x rate-carry collateral. Keep the two concepts
    //   straight when reasoning about liquidation math.
    function setUp() public override {
        super.setUp();

        // Assertions keep the narration above honest:
        assertEq(token.decimals(), 6, "swap token is 6-decimal (USDC-like)");
        (int256 refRate, ) = referenceRateOracle.getRate();
        assertEq(refRate, 0.05e18, "reference (floating) rate = 5% in WAD");
        (int256 baseRate, ) = baseSwapRateOracle.getRateByTenor(DEFAULT_SWAP_TERM);
        assertEq(baseRate, 0.05e18, "fixed-side base rate = 5% in WAD");

        // A single createMarket call mints BOTH sides of the pair.
        assertTrue(fixedMarketId != bytes32(0) && floatingMarketId != bytes32(0), "pair exists");
        assertTrue(fixedMarketId != floatingMarketId, "two distinct market ids");

        // The reference oracle's convention is Cumulative (monotone index). It is
        // GLOBAL per-oracle and immutable after first use (E607 on mismatch) —
        // every market sharing this oracle shares index history and convention.
        (uint256 idx0, , Types.RateConvention conv, ) = swapCore.getOracleIndexData(address(referenceRateOracle));
        assertEq(uint8(conv), uint8(Types.RateConvention.Cumulative), "Cumulative convention");
        assertEq(idx0, 1e27, "index starts at INITIAL_INDEX (RAY)");

        // Market config narration, verified against storage:
        MarketView memory m = _market(fixedMarketId);
        assertTrue(m.earlyExitAllowed, "early exit is on");
        assertEq(m.earlyExitFee, 0.01e18, "1% early-exit fee (accrues to LPs)");
        assertFalse(m.lpWhitelistEnabled, "LP whitelist off by default");
        assertEq(m.marketOwner, address(this), "this test contract is the market owner");
        assertEq(m.leverageMultiplier, DEFAULT_LIQ_THRESHOLD, "the naming trap, in the flesh");

        // SwapCore itself is ownerless — protocol-level admin lives in `admin` (Ownable2Step,
        // timelocked); the only ownership SwapCore knows about is per-market `marketOwner`.
        assertEq(admin.owner(), address(this), "test contract owns Admin");
    }

    // ════════════════════════════════════════════════════════════════════════
    // CHAPTER 1 — Deployment & market anatomy
    // ════════════════════════════════════════════════════════════════════════

    /// @notice Walk the full Market struct once and check the pair wiring.
    ///
    /// ⚠ WARNING — POSITIONAL DECODING IS LOAD-BEARING. `markets(id)` is the
    ///   Solidity auto-getter for a public mapping of a 22-field struct; callers
    ///   (tests, adapters, off-chain decoders) destructure it BY POSITION. The
    ///   nested Pool substruct is returned in-line as component 9 (Market has no
    ///   mappings/dynamic arrays, so nothing is truncated). Reordering fields in
    ///   Types.Market silently shifts every positional consumer — a classic
    ///   fragility area called out in contracts/CLAUDE.md ("field order is
    ///   load-bearing"). If you see a destructure with 21 commas somewhere
    ///   (e.g. MinCollateral.t.sol), that is this tuple.
    function test_01_deploymentAndMarketAnatomy() public view {
        MarketView memory fixedM = _market(fixedMarketId);
        MarketView memory floatM = _market(floatingMarketId);

        // Existence + rate-type of each half of the pair.
        assertTrue(fixedM.exists && floatM.exists, "both markets exist");
        assertEq(uint8(fixedM.rateType), uint8(Types.RateType.BUY_FIXED), "side A: buy fixed");
        assertEq(uint8(floatM.rateType), uint8(Types.RateType.BUY_FLOATING), "side B: buy floating");

        // The two markets cross-reference each other; they share everything else.
        assertEq(fixedM.correspondingMarketId, floatingMarketId, "fixed -> floating link");
        assertEq(floatM.correspondingMarketId, fixedMarketId, "floating -> fixed link");
        assertEq(fixedM.swapToken, address(token), "shared 6-dec settlement token");
        assertEq(fixedM.referenceRateOracle, address(referenceRateOracle), "shared floating oracle");
        assertEq(fixedM.baseSwapRateOracle, address(baseSwapRateOracle), "shared fixed-leg oracle");
        assertEq(fixedM.swapTerm, DEFAULT_SWAP_TERM, "1-day term");

        // Bucket geometry: swaps are aggregated into numBuckets cyclic time buckets
        // of bucketInterval seconds for mark-to-market share pricing (NOT for
        // settlement — settlement is exact per-swap). E729 is a DoS CEILING on
        // active windows, not an accuracy floor: bucketInterval × MAX_ACTIVE_WINDOWS
        // ≥ swapTerm (3.5h × 7 = 24.5h ≥ 24h here) caps the occupied sub-buckets
        // the O(occupied) mint/burn scan can be forced to price — the LP-withdraw
        // gas-griefing surface MaxOccupancyGasBudget gates. E705 independently
        // requires numBuckets × bucketInterval ≥ swapTerm + bucketInterval so the
        // cyclic ring never wraps onto live entries.
        assertEq(fixedM.numBuckets, DEFAULT_NUM_BUCKETS, "25 buckets");
        assertEq(fixedM.bucketInterval, DEFAULT_BUCKET_INTERVAL, "4h each (E729 floor is 24h/6)");

        // Fee curve: linear slope below the kink, quadratic add-on above it. The
        // fee is charged as a path-independent integral over [uPre, uPost], so
        // splitting a trade does not change the total fee paid.
        assertEq(fixedM.utilFeeSlopeWad, DEFAULT_UTIL_SLOPE, "1% linear slope");
        assertEq(fixedM.kinkUtilization, DEFAULT_KINK_UTIL, "70% kink");
        assertEq(fixedM.maxKinkFeeWad, DEFAULT_MAX_KINK_FEE, "5% max kink add-on");

        // Admin/control tail of the struct.
        assertFalse(fixedM.terminated, "not terminated");
        assertEq(fixedM.liquidationIncentive, DEFAULT_LIQ_INCENTIVE, "5% liquidation bounty rate");
        assertEq(fixedM.minCollateral, 1, "anti-dust floor (token decimals)");

        // Fresh pool: all-zero embedded Pool struct.
        assertEq(fixedM.pool.totalShares, 0, "no shares yet");
        assertEq(fixedM.pool.totalCollateral, 0, "no collateral yet");
        assertEq(fixedM.pool.lockedCollateral, 0, "nothing locked yet");
    }

    // ════════════════════════════════════════════════════════════════════════
    // CHAPTER 2 — LPs pool collateral (the floating-side backing)
    // ════════════════════════════════════════════════════════════════════════

    /// @notice LP supply is a DAI-vault-style share mint: shares = amount / sharePrice.
    ///
    /// Guard rails to know about on the LP path (each has a dedicated suite):
    ///  * E413 — 1-BLOCK LOCK: a deposit records lastDepositBlock; withdrawing in
    ///    the same block reverts (flash-loan NAV sandwich protection). Because of
    ///    this, supplyCollateral also requires onBehalfOf authorization — otherwise
    ///    anyone could dust-deposit *for you* and freeze your next-block withdrawal.
    ///  * E411 — minSharesOut slippage guard on supply (E412/E418 are the withdraw
    ///    duals: min tokens out / max shares burned). See SlippageProtection.t.sol.
    ///  * E417 + profit-vest cap — every deposit anchors entryPrice and a vest
    ///    window; while vesting, withdrawals burn at min(currentPrice, entryPrice)
    ///    (upside capped, downside NOT protected), and a full last-LP exit of an
    ///    idle pool while capped reverts E417. Anti NAV-sandwich; the anchor only
    ///    blends DOWN mid-vest. Deep dive: LpProfitVest.t.sol.
    ///  * E415 — LP entry AND exit are frozen while any expired-unsettled swap
    ///    exists (see chapter 5 for why).
    function test_02_lpSuppliesCollateral() public {
        uint256 deposit = 100_000e6;

        _supplyCollateral(lp1, fixedMarketId, deposit); // mint+approve+supply helper

        // First deposit into an empty pool prices at exactly 1 WAD per share,
        // so shares == amount (both in token decimals).
        assertEq(swapCore.getLpShares(fixedMarketId, lp1), deposit, "shares == amount at 1 WAD");
        assertEq(swapCore.getPoolSharePrice(fixedMarketId), WAD, "share price is exactly 1 WAD");

        (uint256 totalShares, uint256 totalCollateral, uint256 lockedCollateral) = _getPoolMetrics(fixedMarketId);
        assertEq(totalShares, deposit, "pool shares");
        assertEq(totalCollateral, deposit, "pool collateral");
        assertEq(lockedCollateral, 0, "nothing locked until a buyer shows up");

        // The tokens now sit in SwapCore; the LP holds only a share claim.
        assertEq(token.balanceOf(address(swapCore)), deposit, "custody moved to SwapCore");
        assertEq(token.balanceOf(lp1), 0, "LP wallet emptied");
    }

    // ════════════════════════════════════════════════════════════════════════
    // CHAPTER 3 — A buyer opens a leveraged fixed-rate swap
    // ════════════════════════════════════════════════════════════════════════

    /// @notice Direct buySwap call with REAL slippage parameters so all three
    ///         buyer-side guards are visible in one signature:
    ///
    ///   buySwap(marketId, notional, onBehalfOf, rateBound, maxMarkup, maxTotalIn)
    ///                                           │          │          │
    ///   E510 ── rate slippage ──────────────────┘          │          │
    ///           BUY_FIXED: ceiling on the all-in swapRate; │          │
    ///           BUY_FLOATING: floor on baseRate.           │          │
    ///   E511 ── markup cap (utilizationFee + riskPremium) ─┘          │
    ///   E513 ── cap on TOTAL tokens pulled ───────────────────────────┘
    ///           (collateral + protocolFee + liquidationBounty). Needed because
    ///           collateral uses abs(baseRate): a rate move can PASS rateBound yet
    ///           inflate the tokens pulled — see BuySwapCollateralCap.t.sol.
    ///
    /// Buyer collateral formula (SwapFormulas.calculateBuyerCollateral):
    ///     collateral = notional · (|baseRate| + utilFee + riskPremium) · term
    ///                  ─────────────────────────────────────────────────────
    ///                              leverageMultiplier · YEAR
    /// i.e. the buyer posts only the rate-carry of the notional over the term,
    /// divided by leverage — NOT the notional. The LP side locks the same formula
    /// without the fee terms (calculateLPCollateral).
    function test_03_buyerOpensFixedSwap() public {
        _supplyCollateral(lp1, fixedMarketId, LP_DEPOSIT);

        // SEASONING: the utilization fee prices against an EMA of pool liquidity
        // (UTIL_AVG_WINDOW = 1h), and every deposit ages through that window before
        // it counts — a swap bought against a still-unseasoned pool quotes the
        // top-of-curve fee. Age the seed a full window so this chapter trades at
        // the seasoned (near-zero) fee. Deep dive: SeasonedUtilFee.t.sol.
        _advanceTime(1 hours + 1);
        vm.roll(block.number + 1);

        // Probe the exact total the contract will pull (utilization fee is a
        // seasoned-EMA integral — cheaper to measure than replicate): snapshot,
        // buy with sentinels, record, roll back. Pattern borrowed from
        // BuySwapCollateralCap.t.sol.
        uint256 snap = vm.snapshotState();
        _mintAndApprove(buyer1, NOTIONAL);
        uint256 balProbe = token.balanceOf(buyer1);
        vm.prank(buyer1);
        swapCore.buySwap(fixedMarketId, NOTIONAL, buyer1, type(int256).max, 0, type(uint256).max);
        uint256 probedTotalIn = balProbe - token.balanceOf(buyer1);
        vm.revertToState(snap);

        // The real buy, with all three guards armed at realistic values:
        //  * rateBound   = 6%  ceiling — all-in rate is ~5% base + tiny utilFee + 0.1% premium
        //  * maxMarkup   = 1%  — utilFee + riskPremium must stay under this
        //  * maxTotalIn  = the probed pull, to the wei
        _mintAndApprove(buyer1, NOTIONAL);
        uint256 balBefore = token.balanceOf(buyer1);
        vm.prank(buyer1);
        bytes32 swapId = swapCore.buySwap(
            fixedMarketId,
            NOTIONAL,
            buyer1,
            int256(0.06e18), // E510 guard: revert if all-in fixed rate > 6%
            0.01e18, //         E511 guard: revert if utilFee + premium > 1%
            probedTotalIn //    E513 guard: revert if pull exceeds the probe by 1 wei
        );
        uint256 pulled = balBefore - token.balanceOf(buyer1);
        assertEq(pulled, probedTotalIn, "guards armed at exact values still pass");

        // Anatomy of the stored position.
        Types.SwapPosition memory p = _swap(swapId);
        assertEq(p.userAddress, buyer1, "owner");
        assertEq(p.notionalAmount, NOTIONAL, "notional in token decimals");
        assertEq(p.baseRate, 0.05e18, "oracle base rate snapshotted (int256 - negatives are valid!)");
        // All-in rate the buyer locked: base + utilization fee + risk premium.
        assertEq(p.swapRate, p.baseRate + int256(p.utilFee) + int256(p.riskPremium), "all-in fixed rate");
        assertEq(p.riskPremium, uint256(DEFAULT_RISK_PREMIUM), "0.1% premium from oracle");

        // Collateral formula, recomputed from the stored inputs. Note the WAD
        // leverage divisor is BaseTest's misnamed DEFAULT_LIQ_THRESHOLD (0.95e18).
        assertEq(
            p.collateralBalance,
            SwapFormulas.calculateBuyerCollateral(
                NOTIONAL,
                p.baseRate,
                p.utilFee,
                p.riskPremium,
                DEFAULT_SWAP_TERM,
                DEFAULT_LIQ_THRESHOLD
            ),
            "buyer posts rate-carry / leverage, not notional"
        );
        // LP-side backing: same shape, no fee terms — moved from the pool's free
        // collateral into pool.lockedCollateral for the life of the swap.
        assertEq(
            p.poolCollateralBacking,
            SwapFormulas.calculateLPCollateral(NOTIONAL, p.baseRate, DEFAULT_SWAP_TERM, DEFAULT_LIQ_THRESHOLD),
            "LP backing formula"
        );
        (, , uint256 locked) = _getPoolMetrics(fixedMarketId);
        assertEq(locked, p.poolCollateralBacking, "pool.lockedCollateral reserves the LP side");

        // PREFUNDED LIQUIDATION BOUNTY: charged to the buyer AT OPEN, held outside
        // collateralBalance (so bucket MtM aggregates stay honest), paid to a
        // liquidator if the swap goes under, refunded to the buyer at healthy
        // settlement. Chapters 5 and 7 show both ends of its life.
        assertEq(p.liquidationBounty, (p.collateralBalance * DEFAULT_LIQ_INCENTIVE) / WAD, "5% of collateral");
        // Total pull = collateral + bounty (protocol fee is 0 in BaseTest's Admin).
        assertEq(pulled, p.collateralBalance + p.liquidationBounty, "what E513 actually caps");

        // Sub-bucket placement: cohorted by time window AND entry-rate band —
        // id = ((entryTimestamp / bucketInterval) % numBuckets) × NUM_RATE_BANDS + rateBand(lpRate)
        // — so the per-bucket collateral clamp only ever nets near-homogeneous positions.
        // Buckets carry weighted sums (notional, rate, entry time, harmonic-mean
        // inverse index, fees) used ONLY for pool MtM — never for settling this swap.
        uint256 bucketId = Utils.getBucketId(
            p.entryTimestamp, p.baseRate, DEFAULT_BUCKET_INTERVAL, DEFAULT_NUM_BUCKETS, Types.RateConvention.Cumulative
        );
        assertEq(_bucketAt(fixedMarketId, bucketId).lpNotional, NOTIONAL, "swap aggregated into its time bucket");

        // Entry index snapshot: the floating leg starts accruing from here — the
        // live cumulative index at entry (grown off 1e27 during the seasoning hour).
        (uint256 idxAtEntry, ) = referenceRateOracle.getCumulativeIndex();
        assertGt(idxAtEntry, 1e27, "index grew during the seasoning hour");
        assertEq(p.entryFloatingIndex, idxAtEntry, "entry index (RAY)");
    }

    // ════════════════════════════════════════════════════════════════════════
    // CHAPTER 4 — Time, the rate index, and the rules for reading it
    // ════════════════════════════════════════════════════════════════════════

    /// @notice The floating leg is not a rate feed — it is derived from GROWTH of a
    ///         per-oracle cumulative index between two points in time.
    ///
    /// THE THREE RateConventions (Types.RateConvention — read the enum docs!):
    ///  * Cumulative (this suite): oracle reports a monotone index directly
    ///    (Aave/Morpho style). RateIndexLib clamps decreases back to flat.
    ///  * SpotRate: oracle reports an instantaneous rate; the library integrates
    ///    rate·time and derives index = INITIAL · (1 + crt/YEAR) (simple interest).
    ///  * SpotCompoundRate: same accumulation, index = INITIAL · exp(crt/YEAR).
    ///
    /// ★ PRIME AUDIT TARGET — THE MIN_INDEX FLOOR HAZARD ★
    ///  The index is floored at MIN_INDEX (1e6, vs INITIAL_INDEX 1e27). Sustained
    ///  negative rates on either spot convention can drive it to that floor, where
    ///  accrual below the floor is dropped and settlement/liquidation/MTM SILENTLY
    ///  UNDERSTATE the negative floating leg. Positions misprice quietly (documented
    ///  in Types.sol and External.sol; entry-side gates in MinIndexFloorGate.t.sol).
    ///  Adapters backing a spot-convention market MUST bound negative getRate()
    ///  readings (ChainlinkAdapter/PythAdapter `minRateWad`) to keep the floor out
    ///  of reach.
    ///  SpotCompoundRate used to fail WORSE here — a hard-bricked settlement, because
    ///  deriveRateFromIndex truncated the floored/entry ratio to 0 and lnWad(0)
    ///  reverts. Fixed in L-14 by taking the log as a difference on the raw indices;
    ///  regression: test-foundry/zz_POCs/L14SpotCompoundFloorQueueBlock.t.sol.
    ///  (E728 refuses swap entry / LP deposit when the index is already at floor,
    ///   but that does not protect positions opened before the drop.)
    ///
    /// Also demonstrated live below:
    ///  * E512 — on a Cumulative reference the floating leg can never be negative,
    ///    so a negative fixed-side baseRate would be a one-sided gift to the buyer:
    ///    buySwap rejects it. (Spot conventions legitimately allow negative rates —
    ///    see NegativeBaseRateGate.t.sol.)
    ///  * E450 — THE NO-EXTRAPOLATION RULE: settlement needs a stored snapshot AT
    ///    OR AFTER maturity and refuses to extrapolate past the last known data.
    ///    updateMarketRateIndex is permissionless — keepers must poke while the
    ///    oracle is healthy, or settlement waits. Deep dive: SettleOracleStale.t.sol.
    function test_04_rateAccrualAndIndexUpdate() public {
        _supplyCollateral(lp1, fixedMarketId, LP_DEPOSIT);

        // ── Index accrual ────────────────────────────────────────────────────
        (uint256 idxBefore, , , ) = swapCore.getOracleIndexData(address(referenceRateOracle));

        _advanceTimeAndIndex(6 hours); // BaseTest helper: warp (mock auto-projects)
        swapCore.updateMarketRateIndex(fixedMarketId); // permissionless snapshot poke

        (uint256 idxAfter, uint256 lastUpdate, , ) = swapCore.getOracleIndexData(address(referenceRateOracle));
        assertEq(lastUpdate, block.timestamp, "snapshot recorded now");
        assertGt(idxAfter, idxBefore, "monotone growth under a positive rate");
        // 5% APR over 6h of simple interest on a RAY index:
        uint256 expected = idxBefore + (idxBefore * uint256(DEFAULT_REF_RATE) * 6 hours) / (SECONDS_IN_YEAR * WAD);
        assertApproxEqRel(idxAfter, expected, 1e12, "index grew by rate x time / YEAR");

        // ── E512: negative base rate rejected on a Cumulative reference ─────
        _setOracleRate(baseSwapRateOracle, -0.01e18);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E512.selector);
        swapCore.buySwap(fixedMarketId, 1_000e6, buyer1, type(int256).max, 0, type(uint256).max);
        _setOracleRate(baseSwapRateOracle, DEFAULT_BASE_RATE); // restore

        // ── E450: settlement refuses to extrapolate ──────────────────────────
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, 1_000e6);
        _advanceTime(DEFAULT_SWAP_TERM + 1); // deliberately NO index poke in between

        // Oracle goes dark exactly when the keeper would settle. makePayment
        // best-effort self-pokes, fails, finds no snapshot >= maturity → E450.
        // It will NOT read the last pre-maturity snapshot and extrapolate.
        referenceRateOracle.setShouldRevert(true);
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        vm.expectRevert(Errors.E450.selector);
        swapCore.makePayment(ids);

        // Oracle recovers → a fresh post-maturity snapshot exists → settlement
        // resolves the index AT maturity by interpolation between snapshots.
        referenceRateOracle.setShouldRevert(false);
        swapCore.updateMarketRateIndex(fixedMarketId);
        swapCore.makePayment(ids);
        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "settles once snapshot coverage exists");
    }

    // ════════════════════════════════════════════════════════════════════════
    // CHAPTER 5 — Settlement at expiry (makePayment)
    // ════════════════════════════════════════════════════════════════════════

    /// @notice Settlement nets fixed-vs-floating and moves ONE number:
    ///     fixed   = notional · swapRate  · term / YEAR   (stored at entry — no oracle call)
    ///     floating= notional · derived(entryIndex → indexAt(maturity)) · term / YEAR
    ///     net     = |fixed − floating|, paid buyer→pool or pool→buyer, capped at
    ///               the loser's posted amount (collateralZeroed if it binds).
    ///  Everything else is released: remaining buyer collateral + the untouched
    ///  liquidation bounty go back to the buyer; the LP backing unlocks in place.
    ///
    ///  Related invariants to keep in mind while auditing this path:
    ///  * E415 — while ANY expired-unsettled swap sits at the expiry-queue head,
    ///    LP supply AND withdraw are frozen. Why: bucket MtM projects live swaps;
    ///    an expired swap's true PnL is pinned at its maturity index, so bucket
    ///    aggregates would misprice shares — the gate forces a flush first.
    ///    See ExpiredUnsettledGate.t.sol.
    ///  * Bucket-aggregation bias — buckets store weighted AVERAGES, so
    ///    heterogeneous swaps sharing a bucket can bias MtM (never settlement);
    ///    the conservative bounds + nettingMargin keep it incumbent-favored at any
    ///    bucketInterval (E729 only CAPS active windows for gas — see test_01).
    ///    Bias bounds quantified in BucketAggregationBias.t.sol.
    function test_05_settlementViaMakePayment() public {
        _supplyCollateral(lp1, fixedMarketId, LP_DEPOSIT);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);

        Types.SwapPosition memory p = _swap(swapId); // C, B, L before settlement
        (, uint256 poolBefore, uint256 lockedBefore) = _getPoolMetrics(fixedMarketId);
        assertEq(lockedBefore, p.poolCollateralBacking, "only this swap locks collateral");
        uint256 buyerBefore = token.balanceOf(buyer1);
        uint256 coreBefore = token.balanceOf(address(swapCore));

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1); // past maturity
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        Types.SettlementResult[] memory results = swapCore.makePayment(ids); // permissionless

        // Rates never moved, so floating ≈ baseRate and the net is the buyer's
        // fee drag: swapRate − floating ≈ utilFee + riskPremium. Buyer owes.
        uint256 S = results[0].settlementAmount;
        assertEq(results[0].netRecipient, 0, "0 = LP pool receives the net");
        assertGt(S, 0, "non-zero net");
        assertApproxEqRel(
            S,
            (NOTIONAL * (p.utilFee + p.riskPremium) * DEFAULT_SWAP_TERM) / (SECONDS_IN_YEAR * WAD),
            0.02e18,
            "net == fee drag when floating == base"
        );

        // EXACT balance deltas — the whole settlement in three lines:
        // buyer: collateral back, minus the net, plus the refunded bounty…
        assertEq(token.balanceOf(buyer1) - buyerBefore, p.collateralBalance - S + p.liquidationBounty, "buyer delta");
        // …which is precisely what settlementPayouts records (wrapper integration).
        assertEq(swapCore.settlementPayouts(swapId), p.collateralBalance - S + p.liquidationBounty, "recorded payout");
        // pool: gains the net; the LP backing merely unlocks (no token movement).
        (, uint256 poolAfter, uint256 lockedAfter) = _getPoolMetrics(fixedMarketId);
        assertEq(poolAfter - poolBefore, S, "pool collateral += net");
        assertEq(lockedAfter, 0, "backing released");
        // contract: only the buyer payout left the building.
        assertEq(coreBefore - token.balanceOf(address(swapCore)), p.collateralBalance - S + p.liquidationBounty, "core delta");

        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "settled flag set; makePayment on it again is a no-op skip");
    }

    // ════════════════════════════════════════════════════════════════════════
    // CHAPTER 6 — Early exit (voluntary mid-term close)
    // ════════════════════════════════════════════════════════════════════════

    /// @notice exitSwapEarly marks the position isEarlyExit and falls through to the
    ///         SAME settlement engine, but the pricing basis is ASYMMETRIC:
    ///  * ACCRUED leg: fixed-vs-floating netted over elapsed time using the LIVE
    ///    index (a fresh oracle read is mandatory here — unlike normal expiry).
    ///  * PROJECTED leg: the remaining term is closed out against a FRESH base
    ///    rate for the remaining tenor (reverts if that oracle is stale), not the
    ///    entry rate — so the buyer pays/receives the mark-to-market of the
    ///    unexpired remainder rather than walking away from it.
    ///  * plus the market's early-exit fee (1% here), which ACCRUES TO LPs —
    ///    it is folded into the net obligation, and can be shaved when the
    ///    LP-backing cap binds (see EarlyExitFeeBackingCap.t.sol).
    ///
    ///  E552 is the exit's slippage guard: each ExitRequest carries minExitAmount,
    ///  checked against the buyer's total entitlement (payout + any escrow).
    ///  A nonzero value is what a real integrator should always pass.
    function test_06_earlyExitVariant() public {
        _supplyCollateral(lp1, fixedMarketId, LP_DEPOSIT);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        Types.SwapPosition memory p = _swap(swapId);
        (, uint256 poolBefore, ) = _getPoolMetrics(fixedMarketId);
        uint256 buyerBefore = token.balanceOf(buyer1);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2); // halfway through the term

        // E552 demo: an impossible minimum makes the whole exit revert atomically.
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({swapId: swapId, minExitAmount: type(uint256).max});
        vm.prank(buyer1);
        vm.expectRevert(Errors.E552.selector);
        swapCore.exitSwapEarly(reqs, buyer1);

        // Real exit with a NONZERO (if modest) floor — never ship 0 in production.
        reqs[0].minExitAmount = 1;
        vm.prank(buyer1);
        Types.SettlementResult[] memory results = swapCore.exitSwapEarly(reqs, buyer1);

        // Flat rates → accrued net is the buyer's fee drag and the projected legs
        // largely cancel, so the buyer pays a small net + the 1% exit fee: LP side
        // receives, and the pool grows by exactly the settled amount.
        assertEq(results[0].netRecipient, 0, "LP pool receives (fee included)");
        (, uint256 poolAfter, ) = _getPoolMetrics(fixedMarketId);
        assertEq(poolAfter - poolBefore, results[0].settlementAmount, "exit fee + net accrue to LPs");

        // Buyer gets the remainder of collateral + the bounty refund, and the
        // recorded payout honors the E552 floor we passed.
        uint256 payout = swapCore.settlementPayouts(swapId);
        assertGe(payout, 1, "minExitAmount honored");
        assertEq(token.balanceOf(buyer1) - buyerBefore, payout, "payout delivered");
        assertEq(payout, p.collateralBalance - results[0].settlementAmount + p.liquidationBounty, "payout anatomy");

        Types.SwapPosition memory pAfter = _swap(swapId);
        assertTrue(pAfter.settled && pAfter.isEarlyExit, "settled via the early-exit branch");
    }

    // ════════════════════════════════════════════════════════════════════════
    // CHAPTER 7 — Liquidation (forced close when accrued losses exceed margin)
    // ════════════════════════════════════════════════════════════════════════

    /// @notice Liquidation is permissionless and based on ACCRUED payments only —
    ///         no projection of the unexpired remainder. Either side can be the
    ///         underwater one: the buyer's collateral or the LP pool's backing.
    ///         A healthy position reverts E507.
    ///
    ///  THE BOUNTY IS PREFUNDED: the buyer paid it at open (chapter 3) and it sat
    ///  outside collateralBalance ever since. The liquidator receives exactly that
    ///  prefunded amount — they never need capital of their own — and a swap that
    ///  reaches healthy expiry gets it refunded (chapter 5 asserted this).
    ///
    ///  Recipe (from fuzz/LiquidationFuzz.t.sol): a BUY_FLOATING buyer pays the
    ///  floating leg. Let time pass, then spike the reference rate so the accrued
    ///  floating obligation dwarfs the buyer's thin leveraged margin.
    function test_07_liquidationVariant() public {
        _supplyCollateral(lp1, floatingMarketId, LP_DEPOSIT);
        bytes32 swapId = _buySwap(buyer2, floatingMarketId, NOTIONAL);
        Types.SwapPosition memory p = _swap(swapId);

        // 3/4 of the term elapses, then the floating rate explodes 5% → 150%.
        // (The mock projects its cumulative index with the current rate, so the
        // spike back-fills the elapsed window — exactly what a rate shock plus
        // sparse snapshots looks like to the index.)
        _advanceTimeAndIndex((DEFAULT_SWAP_TERM * 3) / 4);
        _setOracleRate(referenceRateOracle, 1.5e18);
        swapCore.updateMarketRateIndex(floatingMarketId);

        // The buyer now owes far more than their posted margin: p.collateralBalance
        // is only ~ notional·rate·term/(leverage·YEAR) (chapter 3), while accrued
        // floating is notional·150%·(3/4 term)/YEAR. Note the view CAPS the net at
        // the loser's posted amount (mirroring settlement's cap), so a deeply
        // underwater buyer reads exactly collateralBalance — margin fully consumed.
        (uint256 netAmount, uint8 netRecipient) = swapCore.getSwapNetAmount(swapId);
        assertEq(netRecipient, 0, "buyer owes the net");
        assertGe(netAmount, p.collateralBalance, "margin fully consumed -> liquidatable");

        // Anyone may liquidate; the caller collects the prefunded bounty.
        uint256 liqBefore = token.balanceOf(liquidator);
        vm.prank(liquidator);
        swapCore.liquidateSwap(swapId);

        assertEq(token.balanceOf(liquidator) - liqBefore, p.liquidationBounty, "bounty == prefunded amount, exactly");
        assertEq(p.liquidationBounty, (p.collateralBalance * DEFAULT_LIQ_INCENTIVE) / WAD, "sized at open: 5% of collateral");
        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "liquidation force-settles the position");
    }

    // ════════════════════════════════════════════════════════════════════════
    // CHAPTER 8 — The escrow fallback (settlement must never be blockable)
    // ════════════════════════════════════════════════════════════════════════

    /// @notice Settlement pays the buyer with Utils._transferOrEscrow: a raw
    ///         low-level transfer whose failure (revert OR `false` return — think
    ///         USDC blacklist) does NOT revert settlement. Instead the payout is
    ///         credited to escrowedCollateral[swapId] for the buyer to claim later.
    ///
    ///  WHY THIS MATTERS: settlement unlocks LP backing and clears the expired-
    ///  unsettled gate (E415). If a blacklisted receiver could make settlement
    ///  revert, one poisoned position would freeze LP entry/exit for the whole
    ///  market forever. Hence invariant #9 in contracts/CLAUDE.md: every buyer-
    ///  bound transfer path must go through _transferOrEscrow — flag any new
    ///  `safeTransfer(buyer, …)` you find in review.
    function test_08_escrowFallbackBranch() public {
        _supplyCollateral(lp1, fixedMarketId, LP_DEPOSIT);
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        Types.SwapPosition memory p = _swap(swapId);

        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        // Force the buyer-bound transfer to return false (mock-level "blacklist").
        // Partial-args mockCall: any token.transfer(buyer1, …) now returns false.
        vm.mockCall(address(token), abi.encodeWithSelector(IERC20.transfer.selector, buyer1), abi.encode(false));

        uint256 buyerBefore = token.balanceOf(buyer1);
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        Types.SettlementResult[] memory results = swapCore.makePayment(ids); // MUST NOT revert

        // The position settled, LP backing unlocked, pool credited — only the
        // buyer's payout was parked in escrow instead of transferred.
        (, , , bool settled) = _getSwapState(swapId);
        assertTrue(settled, "settlement completed despite the failed transfer");
        (, , uint256 lockedAfter) = _getPoolMetrics(fixedMarketId);
        assertEq(lockedAfter, 0, "LP backing released regardless");

        uint256 expectedPayout = p.collateralBalance - results[0].settlementAmount + p.liquidationBounty;
        assertEq(swapCore.escrowedCollateral(swapId), expectedPayout, "full payout escrowed");
        assertEq(swapCore.settlementPayouts(swapId), 0, "payout and escrow are mutually exclusive");
        assertEq(token.balanceOf(buyer1), buyerBefore, "buyer received nothing yet");

        // "Blacklist" lifted → the buyer (or an authorized operator; funds ALWAYS
        // route to swap.userAddress, never to msg.sender) claims the escrow.
        vm.clearMockedCalls();
        vm.prank(buyer1);
        uint256 claimed = swapCore.claimEscrow(swapId);

        assertEq(claimed, expectedPayout, "claim returns the escrowed amount");
        assertEq(token.balanceOf(buyer1) - buyerBefore, expectedPayout, "delivered on claim");
        assertEq(swapCore.escrowedCollateral(swapId), 0, "escrow zeroed (no double claim)");
    }

    // ════════════════════════════════════════════════════════════════════════
    // CHAPTER 9 — Guard-rail tour (one-liner reverts, with pointers)
    // ════════════════════════════════════════════════════════════════════════

    /// @notice Rapid-fire demos of the cheap-to-show guards. Each dedicated suite
    ///         digs much deeper — treat these as an index, not the coverage.
    function test_09_guardRailTour() public {
        // E413 — same-block deposit→withdraw lock (flash-loan NAV protection).
        // Deep dive: SlippageProtection.t.sol / LpProfitVest.t.sol.
        _supplyCollateral(lp1, fixedMarketId, 100_000e6);
        vm.prank(lp1);
        vm.expectRevert(Errors.E413.selector);
        swapCore.withdrawCollateral(fixedMarketId, 50_000e6, lp1, lp1, 0, 0);

        // E411 — supply-side share slippage: demand more shares than the deposit mints.
        _mintAndApprove(lp2, 1_000e6);
        vm.prank(lp2);
        vm.expectRevert(Errors.E411.selector);
        swapCore.supplyCollateral(fixedMarketId, 1_000e6, lp2, 2_000e6);

        // E506 — settlement before maturity (makePayment path; early exit has its
        // own maturity-boundary rules — ExitSwapEarlyMaturityBoundary.t.sol).
        bytes32 youngSwap = _buySwap(buyer1, fixedMarketId, 1_000e6);
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = youngSwap;
        vm.expectRevert(Errors.E506.selector);
        swapCore.makePayment(ids);

        // E507 — liquidating a healthy position. Deep dive: Liquidation.t.sol.
        vm.prank(liquidator);
        vm.expectRevert(Errors.E507.selector);
        swapCore.liquidateSwap(youngSwap);

        // E500 — settling a swap id that does not exist (a caller bug — contrast
        // with already-settled ids, which are SKIPPED: MakePaymentIdempotent.t.sol).
        ids[0] = bytes32(uint256(0xdead));
        vm.expectRevert(Errors.E500.selector);
        swapCore.makePayment(ids);

        // E201 — LP whitelist. The flag is immutable per market, so create a small
        // whitelisted pair inline (reusing the suite oracles/token; the Cumulative
        // convention matches the oracle's already-locked one, avoiding E607).
        // Deep dive: MarketLpWhitelist.t.sol.
        (bytes32 wlFixedId, ) = swapCore.createMarket(
            address(referenceRateOracle),
            address(baseSwapRateOracle), // fixedBaseSwapRateOracle
            address(floatingBaseSwapRateOracle), // floatingBaseSwapRateOracle
            address(token),
            DEFAULT_LIQ_THRESHOLD, // (the misnamed leverageMultiplier again)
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
            true, // ← lpWhitelistEnabled
            1,
            Types.RateConvention.Cumulative,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
        vm.prank(lp2); // never whitelisted
        vm.expectRevert(Errors.E201.selector);
        swapCore.supplyCollateral(wlFixedId, 1_000e6, lp2, 0);

        // E304 — buying on a terminated market. We terminate the SPARE inline
        // market (this contract is its creator → marketOwner), not the main pair.
        // Termination is one-way and only blocks NEW swaps — existing positions
        // still settle. Deep dive: MarketAdminControls.t.sol.
        swapCore.terminateMarket(wlFixedId);
        vm.prank(buyer1);
        vm.expectRevert(Errors.E304.selector);
        swapCore.buySwap(wlFixedId, 1_000e6, buyer1, type(int256).max, 0, type(uint256).max);
    }
}
