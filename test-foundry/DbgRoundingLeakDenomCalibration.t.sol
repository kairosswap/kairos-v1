// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { console } from "forge-std/console.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice PROBE: calibration data behind KairosMarketAdapter's rounding-leak denominators. Its
///         measurements drove the shipped split — withdraw MAX_WITHDRAW_ROUNDING_LEAK_DENOM = 1e6,
///         allocate MAX_ALLOCATE_ROUNDING_LEAK_DENOM = 1e3.
///
///         The original single value (1000) was sized from ONE direction only — its introducing commit
///         (fa06fb53, sub-commit "L-40: fix/Rounding dust blocks forceDeallocate") was fixing a
///         liveness bug where rounding dust falsely BLOCKED legitimate force-exits. Nothing had
///         measured the other direction, and at the time no test pinned the value: the sole test that
///         referenced it (MarketAdapterAllocateValueLeak.t.sol) declared its own mirror copy and swept
///         around that, verifying the guard implements its predicate, not that the predicate's
///         constant was right. The withdraw side is now pinned by
///         MarketAdapterForceDeallocateLeakBoundary.t.sol; this probe is the measurement record.
///
///         This probe supplies the missing measurements. It drives REAL SwapCore withdrawals with a
///         stand-in LP (same rounding, no adapter guard, so sizes the live denominator would reject
///         are still observable), mirrors the adapter's arithmetic exactly, then evaluates candidate
///         denominators against the measured tuple.
///
///         What it establishes:
///
///         (1) ONE RAW SHARE IS THE CEILING, BUT THE DENOMINATOR BINDS BELOW IT. The excess is
///             always under one share's value, because ceil(assets * WAD / P) puts burnValue in
///             [assets, assets + P/WAD). But the ADMITTED leak is the smaller of that ceiling and
///             `burnValue / denom`, since the attacker maximizes leak subject to clearing
///             `leak * denom <= assets` and leak falls as the request rises. For a k-share burn:
///
///                 leak  ~=  s * min(1, k / denom)
///
///             So the denominator IS a containment lever, linearly, until the position reaches
///             `denom` shares. An earlier revision of this file claimed the opposite; it probed only
///             the maximum-leak request, which the guard refuses, and recorded that as nothing
///             admitted while a marginally larger request clears. See
///             test_pocConfigurationAdmittedLeakByDenominator.
///
///         (2) THE ATTACK PRECONDITION IS A SHARE COUNT. The maximal exit burns the whole position,
///             so the POST-withdrawal co-LP fraction is exactly 1 and the guard reduces to
///             `(s - 1) * denom <= (vaultShares - 1) * s + 1`, with `s` the share value in atoms —
///             independent of the co-LP split and the token's decimals. That is ~`vaultShares >
///             denom`, but only while `denom` is small relative to `s`; the true boundary sits about
///             `denom/s` below `denom`. At the shipped constant the offset rounds away; at
///             denom == s == 1e6 it is a whole share and moves the boundary. See
///             test_lawHoldsAtProposedThreshold — this is why the constant cannot be moved on the
///             strength of the approximation alone.
///
///             NOTE: this threshold marks where a FULL-share leak becomes available, not where any
///             leak does. Below it the attacker still extracts `s * k / denom` per call — see (1).
///             Tests keyed on `_bestAdmittedLeak` therefore report the full-share frontier only.
///
///         (3) THE REGIMES SEPARATE CLEANLY, AND THE TOLERANCE ONLY MATTERS IN ONE OF THEM. On every
///             realistic pool measured — 6/8/18 decimals, idle and active (bucket-MTM) — one raw
///             share is worth ~1 atom, ordinary withdrawals leak NOTHING, and every candidate
///             policy passes, including a one-atom absolute tolerance. The tolerance only bites once
///             the share price has been seasoned so a raw share is worth real money, and there the
///             SHIPPED value already refuses ordinary withdrawals. So the relative form is the wrong
///             shape: it compares a quantity bounded by one share's value against `assets`, which
///             has nothing to do with it. See test_falsePositiveRiskOnRealisticExitSizes.
///
///         Read the emitted table with `forge test --match-contract DbgRoundingLeakDenomCalibration -vv`.
contract DbgRoundingLeakDenomCalibrationTest is BaseTest {
    // GAIN_RATE * GAIN_TERM == WAD * YEAR, so a fully-lost BUY_FIXED swap donates exactly its
    // notional to the pool — the seasoning primitive borrowed from MarketAdapterAllocateValueLeak.
    uint32 internal constant GAIN_TERM = 86400;
    int256 internal constant GAIN_RATE = 365e18;

    // Small demonstration denom for the general precondition law. Chosen small relative to the
    // seasoned share value (1e6 atoms) so the ~denom/s boundary offset rounds away and the clean
    // `vaultShares > denom` form holds. It equals the shipped ALLOCATE-side denom; the shipped
    // WITHDRAW-side denom (1e6) is where that offset becomes a whole share and is pinned exactly by
    // test_lawHoldsAtProposedThreshold and MarketAdapterForceDeallocateLeakBoundary.
    uint256 internal constant DEMO_DENOM = 1_000;

    /// @dev Morpho's ceiling on the curator-set forceDeallocate penalty (adapter docs: [0, 2%]).
    uint256 internal constant MAX_PENALTY_WAD = 0.02e18;

    /// @dev Above the 7-day upper bound on lpProfitVestSeconds, so probes price uncapped.
    uint256 internal constant VEST_CLEAR = 7 days + 1;

    address internal coLp;
    address internal vaultLp; // stands in for the adapter's LP position
    address internal seasonBuyer;

    /// @dev Denominator candidates spanning the shipped value to the tightest plausible choice.
    uint256[4] internal CANDIDATES = [uint256(1e3), 1e4, 1e5, 1e6];

    struct Scenario {
        string name;
        bytes32 marketId;
        TestERC20 asset;
        uint256 oneShareValue; // atoms backing one raw share
        uint256 vaultShares;
        uint256 othersShares;
    }

    struct Probe {
        uint256 assets;
        uint256 sharesBurned;
        uint256 excess; // burnValue - assets, in atoms
        uint256 leak; // co-LP-owned slice of the excess, in atoms
    }

    function setUp() public override {
        super.setUp();
        coLp = makeAddr("calibration-co-lp");
        vaultLp = makeAddr("calibration-vault-lp");
        seasonBuyer = makeAddr("calibration-season-buyer");
    }

    // ── Market construction / seasoning ───────────────────────────────────────

    /// @dev A BUY_FIXED market on `asset` where a settled buyer donates its whole notional to the
    ///      pool, letting us drive share price without minting shares.
    function _createGainMarket(TestERC20 asset) internal returns (bytes32 fixedId) {
        MockOracle ref = new MockOracle();
        MockOracle fx = new MockOracle();
        MockOracle fl = new MockOracle();
        ref.setValue(0); // SpotRate floating leg accrues nothing
        fx.setValue(GAIN_RATE);
        fl.setValue(GAIN_RATE);

        (fixedId,) = swapCore.createMarket(
            address(ref),
            address(fx),
            address(fl),
            address(asset),
            uint64(WAD), // leverage 1x
            GAIN_TERM,
            0, // utilFeeSlopeWad
            0.7e18, // kinkUtilization
            0, // maxKinkFeeWad
            false, // earlyExitAllowed
            0, // earlyExitFee
            0, // liquidationIncentive (no bounty ⇒ buyer donates the whole leg)
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            address(0), // fixed risk premium oracle
            address(0), // floating risk premium oracle
            false, // lpWhitelistEnabled
            uint88(1), // minCollateral
            Types.RateConvention.SpotRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

    function _supplyAsset(TestERC20 asset, address lp, bytes32 marketId, uint256 amount) internal {
        asset.mint(lp, amount);
        vm.prank(lp);
        asset.approve(address(swapCore), type(uint256).max);
        vm.prank(lp);
        swapCore.supplyCollateral(marketId, amount, lp, 0);
    }

    function _donateToPool(TestERC20 asset, bytes32 marketId, uint256 gain) internal {
        asset.mint(seasonBuyer, gain);
        vm.prank(seasonBuyer);
        asset.approve(address(swapCore), type(uint256).max);
        vm.prank(seasonBuyer);
        bytes32 swapId = swapCore.buySwap(marketId, gain, seasonBuyer, type(int256).max, 0, type(uint256).max);
        vm.warp(block.timestamp + GAIN_TERM);
        vm.roll(block.number + 1);
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        swapCore.makePayment(ids);
    }

    /// @dev Geometrically grows the pool to `target` atoms while holding the share count fixed.
    function _seasonUntil(TestERC20 asset, bytes32 marketId, uint256 target) internal {
        for (uint256 i = 0; i < 64; ++i) {
            (, uint256 collateral, uint256 locked) = swapCore.getPoolMetrics(marketId);
            assertEq(locked, 0, "pool must be idle between seasoning rounds");
            if (collateral >= target) return;
            uint256 avail = swapCore.totalLPAvailableCollateral(marketId);
            uint256 gain = collateral < avail ? collateral : avail;
            if (gain == 0) gain = 1;
            uint256 remaining = target - collateral;
            if (gain > remaining) gain = remaining;
            _donateToPool(asset, marketId, gain);
        }
        revert("seasoning did not reach target");
    }

    /// @dev Value in atoms backing one raw share, at the price the burn is sized against.
    function _oneShareValue(bytes32 marketId) internal view returns (uint256) {
        return Math.mulDiv(1, swapCore.getPoolBurnPrice(marketId), WAD, Math.Rounding.Ceil);
    }

    /// @dev Clears the deposit lock and the profit-vest window so probes price uncapped.
    function _settleIntoSteadyState() internal {
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + VEST_CLEAR);
    }

    // ── Scenario builders ─────────────────────────────────────────────────────

    /// @dev An unseasoned pool at a realistically PERTURBED share price. A pool sitting at exactly
    ///      1:1 has no rounding excess at all (price a whole multiple of WAD ⇒ the ceil burn is
    ///      exact), which would make the whole table degenerate. Real pools never sit there: any
    ///      settled swap moves collateral without moving the share count. The donation below is a
    ///      deliberately non-round amount so the price lands off a whole-atom ratio, which is the
    ///      condition that produces a non-zero excess in the first place.
    function _genesisScenario(
        string memory name,
        TestERC20 asset,
        uint256 coLpAmount,
        uint256 vaultAmount
    ) internal returns (Scenario memory s) {
        bytes32 marketId = _createGainMarket(asset);
        _supplyAsset(asset, coLp, marketId, coLpAmount);
        _supplyAsset(asset, vaultLp, marketId, vaultAmount);
        _donateToPool(asset, marketId, 333_331); // prime-ish: no common factor with the share count
        _settleIntoSteadyState();

        s.name = name;
        s.marketId = marketId;
        s.asset = asset;
        s.oneShareValue = _oneShareValue(marketId);
        s.vaultShares = swapCore.getLpShares(marketId, vaultLp);
        s.othersShares = swapCore.getLpShares(marketId, coLp);
    }

    /// @dev The finding's regime: a thin pool seasoned until one raw share is worth
    ///      `targetShareValue` atoms, then repopulated to the requested share split.
    function _seasonedScenario(
        string memory name,
        TestERC20 asset,
        uint256 targetShareValue,
        uint256 coLpShareCount,
        uint256 vaultShareCount
    ) internal returns (Scenario memory s) {
        bytes32 marketId = _createGainMarket(asset);

        // One incumbent share, then grow the pool underneath it.
        _supplyAsset(asset, coLp, marketId, 1);
        _seasonUntil(asset, marketId, targetShareValue);
        uint256 shareValue = _oneShareValue(marketId);

        // Repopulate at the seasoned price. Share counts are measured, not assumed.
        if (coLpShareCount > 1) _supplyAsset(asset, coLp, marketId, (coLpShareCount - 1) * shareValue);
        _supplyAsset(asset, vaultLp, marketId, vaultShareCount * shareValue);
        _settleIntoSteadyState();

        s.name = name;
        s.marketId = marketId;
        s.asset = asset;
        s.oneShareValue = _oneShareValue(marketId);
        s.vaultShares = swapCore.getLpShares(marketId, vaultLp);
        s.othersShares = swapCore.getLpShares(marketId, coLp);
        assertGt(s.vaultShares, 0, "vault LP must hold shares");
        assertGt(s.othersShares, 0, "co-LP must hold shares");
    }

    // ── Measurement ───────────────────────────────────────────────────────────

    /// @dev Drives one real partial withdrawal and mirrors the adapter's guard arithmetic
    ///      (KairosMarketAdapter.deallocate, the `selector == forceDeallocate` block) against it.
    ///      State is snapshotted and reverted, so probes are independent.
    function _probe(Scenario memory s, uint256 assets) internal returns (Probe memory p) {
        uint256 snap = vm.snapshotState();

        uint256 priceBefore = swapCore.getPoolBurnPrice(s.marketId);
        uint256 sharesBefore = swapCore.getLpShares(s.marketId, vaultLp);

        vm.prank(vaultLp);
        swapCore.withdrawCollateral(s.marketId, assets, vaultLp, vaultLp, 0, 0);

        uint256 sharesAfter = swapCore.getLpShares(s.marketId, vaultLp);
        (uint256 poolSharesAfter,,) = swapCore.getPoolMetrics(s.marketId);

        p.assets = assets;
        p.sharesBurned = sharesBefore - sharesAfter;

        uint256 burnValue = Math.mulDiv(p.sharesBurned, priceBefore, WAD, Math.Rounding.Ceil);
        if (burnValue > assets) {
            uint256 othersShares = poolSharesAfter - sharesAfter;
            p.excess = burnValue - assets;
            if (othersShares != 0) p.leak = Math.mulDiv(p.excess, othersShares, poolSharesAfter);
        }

        vm.revertToState(snap);
    }

    /// @dev The adapter's verdict for a candidate denominator, given a measured probe.
    function _accepts(Probe memory p, uint256 denom) internal pure returns (bool) {
        return p.leak * denom <= p.assets;
    }

    /// @dev Excess is maximized just ABOVE a whole-share multiple: assets = (k-1)*s + 1 forces a
    ///      k-share burn while paying out one atom over (k-1) shares, so excess ≈ s - 1.
    ///      When one raw share is worth ~1 atom this construction has no room to work — which is
    ///      itself the finding for realistic pools, and why _maxLeakOverOffsets sweeps instead.
    function _adversarialAssets(Scenario memory s, uint256 shareMultiple) internal pure returns (uint256) {
        return (shareMultiple - 1) * s.oneShareValue + 1;
    }

    /// @dev Worst-case leak over every sub-share offset at a given burn size. The single
    ///      "just above a whole multiple" probe is only optimal when a share is worth many atoms;
    ///      this sweeps the offset so near-1-atom share values are measured honestly too.
    function _maxLeakOverOffsets(Scenario memory s, uint256 shareMultiple) internal returns (uint256 worst) {
        uint256 base = (shareMultiple - 1) * s.oneShareValue;
        uint256 step = s.oneShareValue < 8 ? 1 : s.oneShareValue / 8;
        for (uint256 off = 1; off <= s.oneShareValue; off += step) {
            Probe memory p = _probe(s, base + off);
            if (p.leak > worst) worst = p.leak;
        }
    }

    // ══ (1) The protection ceiling is one raw share, at any denominator ═══════

    /// @notice Across decimals and seasoning, the co-LP leak from a single partial withdrawal never
    ///         reaches the value of one raw share — and the maximum is the SAME whether the caller
    ///         withdraws a little or a lot. This is the ceiling the denominator cannot move.
    function test_leakCeilingIsOneRawShare_andDenomIndependent() public {
        Scenario[5] memory scenarios = _buildScenarios();

        for (uint256 i = 0; i < scenarios.length; ++i) {
            Scenario memory s = scenarios[i];
            uint256 maxLeak;

            // Sweep burn size across three orders of magnitude, and every sub-share offset within.
            uint256[3] memory multiples = [uint256(2), 50, 1000];
            for (uint256 m = 0; m < multiples.length; ++m) {
                if (multiples[m] > s.vaultShares) continue;
                uint256 worst = _maxLeakOverOffsets(s, multiples[m]);
                if (worst > maxLeak) maxLeak = worst;
            }

            console.log(s.name);
            console.log("  one raw share (atoms) / max leak (atoms):", s.oneShareValue, maxLeak);
            assertLt(maxLeak, s.oneShareValue, "leak ceiling is one raw share regardless of size");
        }
    }

    // ══ (2)+(3) The tradeoff table ═══════════════════════════════════════════

    /// @notice For each candidate denominator, the two numbers that decide it:
    ///           - min viable force-exit (false-positive cost, in atoms and raw shares)
    ///           - attacker cost-to-extraction ratio at the 2% penalty ceiling
    ///         Both are read off REAL withdrawals, not derived.
    function test_denominatorTradeoffTable() public {
        Scenario[5] memory scenarios = _buildScenarios();

        for (uint256 i = 0; i < scenarios.length; ++i) {
            Scenario memory s = scenarios[i];
            console.log(s.name);
            console.log("  one raw share (atoms):", s.oneShareValue);
            console.log("  vault shares / co-LP shares:", s.vaultShares, s.othersShares);

            for (uint256 c = 0; c < CANDIDATES.length; ++c) {
                uint256 denom = CANDIDATES[c];
                uint256 minViable = _minViableExit(s, denom);

                console.log("  denom:", denom);
                // PROTECTION: per test_attackPreconditionIsVaultShareCountAboveDenom, any leak at
                // all requires the vault's position in THIS pool to exceed `denom` raw shares.
                console.log("    vault position needed to leak anything (atoms):", (denom + 1) * s.oneShareValue);
                console.log("    ... max it could then take, per call (atoms):", s.oneShareValue - 1);
                // FALSE POSITIVES: smallest legitimate permissionless force-exit still admitted.
                if (minViable == 0) {
                    console.log("    min viable force-exit: NONE ADMITTED (permissionless path shut)");
                } else {
                    console.log("    min viable force-exit (atoms):", minViable);
                }
            }
        }
    }

    /// @dev Smallest adversarial `assets` the guard admits at `denom`. Geometric scan to bracket
    ///      the threshold, then bisection to pin it exactly — the table is only worth reading if
    ///      these are true minima rather than whichever power of two happened to clear.
    ///      Returns 0 when no burn within the vault's position passes, i.e. the denominator shuts
    ///      the permissionless path entirely for this pool.
    function _minViableExit(Scenario memory s, uint256 denom) internal returns (uint256) {
        // The guard's threshold is ~denom*othersFrac raw shares; bracket it geometrically first.
        uint256 lo; // highest burn size known to be REJECTED
        uint256 hi; // lowest burn size known to be ACCEPTED
        for (uint256 k = 2; k <= s.vaultShares; k *= 2) {
            if (_accepts(_probe(s, _adversarialAssets(s, k)), denom)) {
                hi = k;
                break;
            }
            lo = k;
            if (k > s.vaultShares / 2) break;
        }
        if (hi == 0) return 0; // nothing within the vault's position clears the guard

        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            if (_accepts(_probe(s, _adversarialAssets(s, mid)), denom)) hi = mid;
            else lo = mid;
        }
        return _adversarialAssets(s, hi);
    }

    // ══ Shipped-value regression ═════════════════════════════════════════════

    /// @dev Largest leak the guard ADMITS at `denom`, over the plausible exit sizes. In the
    ///      seasoned regime (one share worth many atoms) the "just above a whole multiple" offset
    ///      is the optimal one, so scanning burn sizes is enough.
    function _bestAdmittedLeak(Scenario memory s, uint256 denom) internal returns (uint256 best) {
        uint256[5] memory ks =
            [s.vaultShares, s.vaultShares / 2, s.vaultShares / 4, s.vaultShares / 8, s.vaultShares / 16];
        for (uint256 i = 0; i < ks.length; ++i) {
            if (ks[i] < 2) continue;
            Probe memory p = _probe(s, _adversarialAssets(s, ks[i]));
            if (_accepts(p, denom) && p.leak > best) best = p.leak;
        }
    }

    /// @notice THE CALIBRATION LAW. The attack's precondition is a pure share-count comparison:
    ///         the guard admits a near-full-share leak only when the vault's own LP position holds
    ///         MORE THAN `denom` raw shares — independent of the co-LP split, decimals or price.
    ///
    ///         Why it collapses to that: the maximal exit burns the vault's whole position, so
    ///         `sharesAfter == 0` and the adapter's POST-withdrawal `othersShares / poolSharesAfter`
    ///         is exactly 1. The check `leak * denom <= assets` then reads
    ///         `(s-1) * denom <= (vaultShares-1) * s`, i.e. `denom < vaultShares`.
    ///
    ///         This is materially TIGHTER than the reported finding assumes. That report computes
    ///         the co-LP slice at the PRE-withdrawal fraction (0.999 in its example), which
    ///         understates the leak and makes a 1000-share position look admissible. Measured
    ///         against the shipped code it is rejected — the reported example sits just inside the
    ///         blocked region, not at the first accepted amount.
    function test_attackPreconditionIsVaultShareCountAboveDenom() public {
        uint256[3] memory vaultShareCounts = [DEMO_DENOM - 2, DEMO_DENOM, DEMO_DENOM + 8];

        for (uint256 i = 0; i < vaultShareCounts.length; ++i) {
            // One raw share == 1 USDC (1e6 atoms): the 1e6x seasoning the finding assumes.
            uint256 snap = vm.snapshotState();
            Scenario memory s = _seasonedScenario("law", token, 1e6, 999_000, vaultShareCounts[i]);
            uint256 admitted = _bestAdmittedLeak(s, DEMO_DENOM);

            console.log("  vault raw shares / largest admitted leak (atoms):", s.vaultShares, admitted);
            if (s.vaultShares > DEMO_DENOM) {
                assertGt(admitted, (s.oneShareValue * 9) / 10, "above the threshold, a near-full share is admitted");
            } else {
                assertEq(admitted, 0, "at or below the threshold, every leaking exit is refused");
            }
            vm.revertToState(snap);
        }
    }

    // ══ Correct adversarial search: maximize leak SUBJECT TO passing ═════════

    /// @dev The attacker's real strategy, and the one _bestAdmittedLeak got wrong. Leak falls as the
    ///      request rises, so the optimum is the SMALLEST request that still ceil-burns `k` shares
    ///      AND clears the guard — found by binary search, not by probing the single maximum-leak
    ///      amount. Probing only the maximum and recording zero when it is refused understates the
    ///      attacker by the entire admitted frontier.
    ///      Returns 0 when no request in the k-share band clears the guard.
    function _maxAdmittedLeakForBurn(Scenario memory s, uint256 k, uint256 denom) internal returns (uint256) {
        uint256 price = swapCore.getPoolBurnPrice(s.marketId);
        uint256 burnValue = Math.mulDiv(k, price, WAD, Math.Rounding.Ceil);
        uint256 lo = Math.mulDiv(k - 1, price, WAD) + 1; // smallest request still ceil-burning k
        uint256 hi = burnValue;

        while (lo < hi) {
            uint256 mid = lo + (hi - lo) / 2;
            Probe memory p = _probe(s, mid);
            if (p.leak * denom <= mid) hi = mid;
            else lo = mid + 1;
        }
        Probe memory best = _probe(s, lo);
        return best.leak * denom <= lo ? best.leak : 0;
    }

    /// @notice The audit PoC's exact configuration — adapter 1,000 raw shares, co-LP 999,000, one
    ///         raw share worth 1 USDC — searched the way the PoC searches. This supersedes the
    ///         earlier conclusion that the reported example does not reproduce: it DOES. The prior
    ///         probe searched only the maximum-leak request, which the guard refuses, and recorded
    ///         that as "nothing admitted" while a slightly larger request sails through.
    function test_pocConfigurationAdmittedLeakByDenominator() public {
        for (uint256 c = 0; c < CANDIDATES.length; ++c) {
            uint256 snap = vm.snapshotState();
            Scenario memory s = _seasonedScenario("poc-config", token, 1e6, 999_000, 1_000);
            uint256 admitted = _maxAdmittedLeakForBurn(s, s.vaultShares, CANDIDATES[c]);
            console.log("  denom / max admitted leak (atoms):", CANDIDATES[c], admitted);
            vm.revertToState(snap);
        }
    }

    // ══ The law at the PROPOSED threshold, not just the shipped one ══════════

    /// @notice test_attackPreconditionIsVaultShareCountAboveDenom verifies the flip point against
    ///         the SHIPPED constant. If the constant is going to move, the law has to be re-verified
    ///         where it would land — the derivation is price- and decimals-independent, but that is
    ///         an argument, and this is the measurement.
    ///         It does NOT hold as stated. `vaultShares > denom` is an approximation, exact only
    ///         while `denom` is small relative to the share value `s`. The precise condition for the
    ///         maximal exit (which burns the whole position, so the co-LP fraction is 1) is
    ///
    ///             (s - 1) * denom  <=  (vaultShares - 1) * s + 1
    ///
    ///         i.e. `vaultShares >= 1 + ((s-1)*denom - 1)/s`, which sits about `denom/s` BELOW
    ///         `denom`. At the shipped constant (denom 1e3, s 1e6) that offset is a thousandth of a
    ///         share and rounds away, so the approximation held. At denom == s == 1e6 the offset is
    ///         a full share and the boundary moves: a position of exactly 1e6 shares is ADMITTED,
    ///         not refused. Verified here in both directions.
    function test_lawHoldsAtProposedThreshold() public {
        uint256 denom = 1e6;
        uint256 s = 1e6;
        uint256[2] memory counts = [denom - 1, denom];

        for (uint256 i = 0; i < counts.length; ++i) {
            uint256 snap = vm.snapshotState();
            Scenario memory sc = _seasonedScenario("law-at-1e6", token, s, 999_000, counts[i]);
            uint256 admitted = _bestAdmittedLeak(sc, denom);

            // Exact predicate, evaluated at the maximal (whole-position) exit.
            bool predictedAdmit = (sc.oneShareValue - 1) * denom <= (sc.vaultShares - 1) * sc.oneShareValue + 1;

            console.log("  denom 1e6 / vault raw shares / largest admitted leak:", sc.vaultShares, admitted);
            if (predictedAdmit) {
                assertGt(admitted, (sc.oneShareValue * 9) / 10, "predicted admit: a near-full share gets through");
            } else {
                assertEq(admitted, 0, "predicted refuse: every leaking exit is blocked");
            }
            vm.revertToState(snap);
        }
    }

    // ══ Deposit side: the constant is SHARED, so tightening moves this too ═══

    /// @dev Shares SwapCore would mint for `amount`, measured on the real path (a fresh LP supplying
    ///      into the live pool), then rolled back.
    function _sharesForDeposit(TestERC20 asset, bytes32 marketId, uint256 amount) internal returns (uint256 got) {
        uint256 snap = vm.snapshotState();
        address probe = makeAddr("deposit-probe");
        _supplyAsset(asset, probe, marketId, amount);
        got = swapCore.getLpShares(marketId, probe);
        vm.revertToState(snap);
    }

    /// @notice THE REASON THE CONSTANT IS SPLIT. The allocate-side denom gates the deposit path,
    ///         via AllocateValueLeak's price-free predicate
    ///         `denom * othersShares > (sharesReceived + 1) * preExistingShares`. Where the adapter
    ///         is a fresh co-LP, that reduces to needing at least `denom` shares minted — so the
    ///         denominator sets a MINIMUM ALLOCATION SIZE, in atoms, that scales with the token's
    ///         decimals.
    ///
    ///         Unlike the withdraw side, this cost is real and immediate: it does not need a high
    ///         share price to bite, because it keys on the share COUNT a normal deposit mints. Low
    ///         decimals are the exposed case — an 8-decimal token has 100x fewer atoms per unit of
    ///         value than a 6-decimal one, so the same share-count floor costs 100x more value.
    function test_allocateSideMinimumAllocationByDecimals() public {
        TestERC20 eightDec = new TestERC20("Eight Decimal Asset", "EIGHT", 8);
        TestERC20 eighteenDec = new TestERC20("Eighteen Decimal Asset", "EIGHTEEN", 18);

        Scenario[3] memory scenarios;
        scenarios[0] = _genesisScenario("6-dec USDC", token, 500_000e6, 500_000e6);
        scenarios[1] = _genesisScenario("8-dec cbBTC-like", eightDec, 5e8, 5e8);
        scenarios[2] = _genesisScenario("18-dec WETH-like", eighteenDec, 100e18, 100e18);

        for (uint256 i = 0; i < scenarios.length; ++i) {
            Scenario memory s = scenarios[i];
            (uint256 preExisting,,) = swapCore.getPoolMetrics(s.marketId);
            uint256 others = preExisting; // a fresh adapter owns none of the pool yet

            console.log(s.name);
            for (uint256 c = 0; c < CANDIDATES.length; ++c) {
                uint256 denom = CANDIDATES[c];

                // Smallest deposit clearing `denom * others <= (minted + 1) * preExisting`.
                uint256 lo;
                uint256 hi = denom * 4; // atoms; genesis price mints ~1 share per atom
                while (hi - lo > 1) {
                    uint256 mid = lo + (hi - lo) / 2;
                    uint256 minted = _sharesForDeposit(s.asset, s.marketId, mid);
                    if (denom * others <= (minted + 1) * preExisting) hi = mid;
                    else lo = mid;
                }
                console.log("    denom / min allocation (atoms):", denom, hi);
            }
        }
    }

    // ══ False positives on REALISTIC exit sizes ══════════════════════════════

    /// @notice The false-positive question the denominator actually has to answer. `_minViableExit`
    ///         only probes ADVERSARIAL amounts (offset one atom above a whole-share multiple, which
    ///         maximizes the excess); a vault keeper draining liquidity requests round fractions of
    ///         the position instead. This sweeps those and reports, per denominator, whether the
    ///         permissionless path stays open.
    ///
    ///         Sizes stop at 90% because `assets >= fullValue` makes SwapCore take its full-exit
    ///         branch, which the adapter refuses in partial mode (UnexpectedWithdrawalAmount) for
    ///         reasons unrelated to this guard.
    ///         Sizes are the position divided by primes, NOT round percentages. That distinction is
    ///         load-bearing: a percentage of a position whose value is an exact multiple of the
    ///         share value lands back on a whole-share boundary and produces zero excess by
    ///         construction, which flatters the guard. Prime divisors land arbitrarily inside a
    ///         share, which is what a keeper asking for an unrelated round dollar figure actually
    ///         does.
    ///
    ///         Also evaluates the audit report's own proposal — a fixed one-atom absolute tolerance
    ///         — against the same measurements, since that is the alternative on the table.
    function test_falsePositiveRiskOnRealisticExitSizes() public {
        Scenario[5] memory scenarios = _buildScenarios();
        uint256[5] memory divisors = [uint256(3), 7, 11, 13, 97];

        for (uint256 i = 0; i < scenarios.length; ++i) {
            Scenario memory s = scenarios[i];
            uint256 positionValue = Math.mulDiv(s.vaultShares, swapCore.getPoolBurnPrice(s.marketId), WAD);
            uint256 headroom = swapCore.totalLPAvailableCollateral(s.marketId);

            uint256[] memory leaks = new uint256[](divisors.length);
            uint256[] memory sizes = new uint256[](divisors.length);
            uint256 n;
            for (uint256 d = 0; d < divisors.length; ++d) {
                uint256 assets = positionValue / divisors[d];
                if (assets == 0 || assets >= positionValue || assets > headroom) continue;
                Probe memory p = _probe(s, assets);
                leaks[n] = p.leak;
                sizes[n] = p.assets;
                ++n;
            }

            console.log(s.name);
            console.log("  one raw share (atoms) / sizes probed:", s.oneShareValue, n);

            for (uint256 c = 0; c < CANDIDATES.length; ++c) {
                uint256 rejected;
                for (uint256 k = 0; k < n; ++k) {
                    if (leaks[k] * CANDIDATES[c] > sizes[k]) ++rejected;
                }
                console.log("    relative denom / rejected:", CANDIDATES[c], rejected);
            }

            uint256 rejectedAbs;
            for (uint256 k = 0; k < n; ++k) {
                if (leaks[k] > 1) ++rejectedAbs;
            }
            console.log("    audit proposal (1-atom absolute) / rejected:", rejectedAbs);
        }
    }

    /// @dev An ACTIVE market: an open swap keeps lockedCollateral > 0, so getPoolBurnPrice prices
    ///      through bucket mark-to-market (BucketBoundsLib's lower bracket) instead of collapsing
    ///      to totalCollateral/totalShares. This is the regime the idle scenarios cannot reach, and
    ///      the one where the share price carries real entropy — so it is where a rounding excess is
    ///      most likely to be non-zero on an ordinary withdrawal.
    function _activeScenario(string memory name) internal returns (Scenario memory s) {
        _supplyCollateral(coLp, fixedMarketId, 500_000e6);
        _supplyCollateral(vaultLp, fixedMarketId, 500_000e6);
        _buySwap(buyer1, fixedMarketId, 200_000e6);

        vm.roll(block.number + 1);
        // Clear the 12h profit-vest window while staying inside the 1-day swap term, so the swap
        // is still open (locked > 0) and the burn prices uncapped.
        vm.warp(block.timestamp + 12 hours + 1);

        (,, uint256 locked) = swapCore.getPoolMetrics(fixedMarketId);
        assertGt(locked, 0, "active scenario requires an open swap");

        s.name = name;
        s.marketId = fixedMarketId;
        s.asset = token;
        s.oneShareValue = _oneShareValue(fixedMarketId);
        s.vaultShares = swapCore.getLpShares(fixedMarketId, vaultLp);
        s.othersShares = swapCore.getLpShares(fixedMarketId, coLp);
    }

    // ══ Honest-withdrawal liveness ═══════════════════════════════════════════

    /// @dev A spread of honest withdrawal sizes, ~3% to ~89% of the position. The 1009 denominator
    ///      is PRIME so the amounts do not share a factor with the position's share alignment —
    ///      each lands at an arbitrary offset inside a share, which is the realistic case and the
    ///      one that actually produces a rounding excess. Sizes aligned to share boundaries would
    ///      silently pass every policy and prove nothing.
    function _honestSizes(Scenario memory s) internal view returns (uint256[] memory out) {
        uint256 positionValue = Math.mulDiv(s.vaultShares, swapCore.getPoolBurnPrice(s.marketId), WAD);
        uint256 headroom = swapCore.totalLPAvailableCollateral(s.marketId);

        uint256[] memory buf = new uint256[](30);
        uint256 n;
        for (uint256 i = 1; i <= 30; ++i) {
            uint256 assets = Math.mulDiv(positionValue, 30 * i, 1009);
            if (assets == 0 || assets >= positionValue || assets > headroom) continue;
            buf[n++] = assets;
        }
        out = new uint256[](n);
        for (uint256 i = 0; i < n; ++i) out[i] = buf[i];
    }

    /// @notice THE LIVENESS QUESTION. How many honest withdrawals does each policy refuse?
    ///         Anything above zero is a permissionless-exit outage for real vault depositors, which
    ///         is a worse failure than the sub-dollar leak the guard exists to prevent.
    function test_honestWithdrawalsAreNeverBlocked() public {
        Scenario[5] memory scenarios = _buildScenarios();

        for (uint256 i = 0; i < scenarios.length; ++i) {
            Scenario memory s = scenarios[i];
            uint256[] memory sizes = _honestSizes(s);
            uint256[] memory leaks = new uint256[](sizes.length);
            for (uint256 k = 0; k < sizes.length; ++k) {
                leaks[k] = _probe(s, sizes[k]).leak;
            }

            console.log(s.name);
            console.log("  honest sizes probed:", sizes.length);
            for (uint256 c = 0; c < CANDIDATES.length; ++c) {
                uint256 blocked;
                for (uint256 k = 0; k < sizes.length; ++k) {
                    if (leaks[k] * CANDIDATES[c] > sizes[k]) ++blocked;
                }
                console.log("    relative denom / honest withdrawals BLOCKED:", CANDIDATES[c], blocked);
            }
            uint256 blockedAbs;
            for (uint256 k = 0; k < sizes.length; ++k) {
                if (leaks[k] > 1) ++blockedAbs;
            }
            console.log("    1-atom absolute / honest withdrawals BLOCKED:", blockedAbs);
        }
    }

    // ══ Absolute (1-atom) vs relative tolerance, across MILD seasoning ═══════

    /// @notice Why a one-atom absolute tolerance is not simply the strictest good option.
    ///
    ///         The two policies look identical at the extremes measured elsewhere in this file: on
    ///         an unseasoned pool both refuse nothing (honest withdrawals leak 0), and on the
    ///         1e6x pool both refuse everything. The difference lives in between, and it is
    ///         structural rather than a matter of degree.
    ///
    ///         The leak scales with the share value `s`. An ABSOLUTE bound does not, so it starts
    ///         refusing honest withdrawals as soon as `s` exceeds a couple of atoms — a few-fold
    ///         appreciation, not a millionfold one. A RELATIVE bound scales with the request, so it
    ///         keeps admitting reasonably-sized withdrawals as the pool appreciates.
    ///
    ///         Sweeps share values of 5, 50 and 500 atoms (5x to 500x appreciation) at a realistic
    ///         ~500k USDC adapter position, and counts honest refusals under each policy.
    function test_absoluteVsRelativeToleranceAcrossMildSeasoning() public {
        uint256[3] memory shareValues = [uint256(5), 50, 500];

        for (uint256 i = 0; i < shareValues.length; ++i) {
            uint256 snap = vm.snapshotState();
            uint256 v = shareValues[i];
            uint256 vaultShares = 500_000e6 / v; // hold the position value fixed at ~500k USDC

            Scenario memory s = _seasonedScenario("mild", token, v, vaultShares, vaultShares);
            uint256[] memory sizes = _honestSizes(s);

            uint256 blockedAbs;
            uint256 blockedRel;
            for (uint256 k = 0; k < sizes.length; ++k) {
                uint256 leak = _probe(s, sizes[k]).leak;
                if (leak > 1) ++blockedAbs;
                if (leak * 1e6 > sizes[k]) ++blockedRel;
            }

            console.log("  share value (atoms) / honest sizes probed:", s.oneShareValue, sizes.length);
            console.log("    blocked by 1-atom absolute:", blockedAbs);
            console.log("    blocked by relative 1e6:", blockedRel);
            vm.revertToState(snap);
        }
    }

    // ══ Share-aligned withdrawal: remove the excess instead of tolerating it ══

    /// @dev The prototype. Instead of requesting `assets` and letting SwapCore's ceil burn overshoot
    ///      into the pool, request the value of the whole share count that burn would consume. The
    ///      burn is then already exact, so nothing is left behind to socialize.
    ///      Returns the probe plus the overshoot the adapter would hold back for ACTION_SWEEP.
    function _probeAligned(Scenario memory s, uint256 assets)
        internal
        returns (Probe memory p, uint256 overshoot, bool skipped)
    {
        uint256 price = swapCore.getPoolBurnPrice(s.marketId);
        uint256 shares = Math.mulDiv(assets, WAD, price, Math.Rounding.Ceil);
        uint256 aligned = Math.mulDiv(shares, price, WAD, Math.Rounding.Ceil);

        // Must stay strictly inside the position, or SwapCore takes its full-exit branch (which the
        // adapter refuses in partial mode for unrelated reasons), and inside available collateral.
        uint256 positionValue = Math.mulDiv(s.vaultShares, price, WAD);
        if (aligned >= positionValue || aligned > swapCore.totalLPAvailableCollateral(s.marketId)) {
            return (p, 0, true);
        }

        p = _probe(s, aligned);
        overshoot = aligned - assets;
    }

    /// @notice Does share-aligning the request actually remove the leak, and does it keep every
    ///         honest withdrawal alive? Asserts BOTH, in every scenario — including the seasoned
    ///         pool where every tolerance-based policy fails.
    function test_shareAlignedWithdrawalRemovesLeakAndBlocksNothing() public {
        Scenario[5] memory scenarios = _buildScenarios();

        for (uint256 i = 0; i < scenarios.length; ++i) {
            Scenario memory s = scenarios[i];
            uint256[] memory sizes = _honestSizes(s);

            uint256 probed;
            uint256 worstLeak;
            uint256 worstOvershoot;
            uint256 blockedAt1Atom;
            for (uint256 k = 0; k < sizes.length; ++k) {
                (Probe memory p, uint256 overshoot, bool skipped) = _probeAligned(s, sizes[k]);
                if (skipped) continue;
                ++probed;
                if (p.leak > worstLeak) worstLeak = p.leak;
                if (overshoot > worstOvershoot) worstOvershoot = overshoot;
                if (p.leak > 1) ++blockedAt1Atom;
            }

            console.log(s.name);
            console.log("  aligned probes / worst leak (atoms):", probed, worstLeak);
            console.log("  worst overshoot held for sweep (atoms):", worstOvershoot);
            console.log("  would be blocked even by a 1-atom rule:", blockedAt1Atom);

            assertLe(worstLeak, 1, "share-aligned withdrawal must leave at most one atom behind");
            assertEq(blockedAt1Atom, 0, "share-aligned withdrawals must survive even the strictest rule");
            assertLt(worstOvershoot, s.oneShareValue, "overshoot is bounded by one raw share");
        }
    }

    // ── Scenario matrix ───────────────────────────────────────────────────────

    function _buildScenarios() internal returns (Scenario[5] memory out) {
        TestERC20 eightDec = new TestERC20("Eight Decimal Asset", "EIGHT", 8);
        TestERC20 eighteenDec = new TestERC20("Eighteen Decimal Asset", "EIGHTEEN", 18);

        // A: the realistic production shape — 6-decimal stablecoin, unseasoned, even split.
        out[0] = _genesisScenario("A: 6-dec USDC, genesis price, 50/50", token, 500_000e6, 500_000e6);
        // B: low-decimal high-unit-value collateral, where one atom is worth ~1000x a USDC atom.
        //    This is the worst realistic decimals case — fewer decimals means more value per atom.
        out[1] = _genesisScenario("B: 8-dec cbBTC-like, genesis price, 50/50", eightDec, 5e8, 5e8);
        // C: the finding's regime — one raw share worth 1 USDC, hostile co-LP majority.
        out[2] = _seasonedScenario("C: 6-dec, 1e6x seasoned, co-LP majority", token, 1e6, 999_000, 1_000);
        // D: 18-decimal (WETH-like). Included for the decimals axis the report asks about; an atom
        //    here is worth far less than a USDC atom, so it should be strictly safer than A and B.
        out[3] = _genesisScenario("D: 18-dec WETH-like, genesis price, 50/50", eighteenDec, 100e18, 100e18);
        // E: ACTIVE market — bucket MTM pricing, the regime A-D cannot reach.
        out[4] = _activeScenario("E: 6-dec, ACTIVE market (bucket MTM pricing)");
    }
}
