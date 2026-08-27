// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import { console } from "forge-std/console.sol";
import { BucketOps } from "./BucketBoxLifecycle.t.sol";
import { BucketBoundsLib } from "../contracts/lib/BucketBoundsLib.sol";

/// @notice ORGANIC-BOOK GATE (CI-enforced; renamed out of the Dbg local-only set — its containment
///         and fire-rate asserts are regression coverage): the SHIPPED calm certificate
///         (SwapFormulas.certDualRanges) — the decoupled per-leg over-approximation that lets
///         priceBucketForPool run the narrow-band danger gate without the full corner enumeration.
///
///         Reproduces the DbgRealistic90dGas organic book (90d market, ~70% util, 11 windows,
///         1-2 bands, staggered entries, rate wiggle, 1% fee slope) through the REAL SwapCore fill,
///         mirrors the resulting SwapPositions into a BucketOps aggregate (byte-identical buckets via
///         the production add path), then per active bucket compares:
///           - enumerated dual ranges + caps (SwapFormulas.calculateBucketPnLDualRange), and
///           - the certificate ranges (SwapFormulas.certDualRanges — the production fast path).
///         Asserts (1) containment (certificate ⊇ enumerated — the soundness relation, here checked
///         on organic boxes; the arbitrary-box check is CalmCertificate.t.sol's fuzz), and
///         (2) the certificate gate fires wherever the enumerated gate fires (the payoff — a
///         regression here silently sends the whole book down the slow enumeration path).
contract CalmCertificateProbe is BaseTest {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 365 days;
    uint32 internal constant TERM = 7776000; // 90d
    uint32 internal constant BI = uint32((uint256(TERM) + 5) / 6); // 15d = TERM/6 (E729 floor)
    uint32 internal constant NBUCK = 12;
    uint256 internal constant SETUP = (1_900_000_000 / uint256(BI)) * uint256(BI);
    uint256 internal constant POOL = 100_000_000e6;
    uint64 internal constant LEV = 2e18;
    uint256 internal constant LIQ_INC = 0.05e18;

    MockOracle internal refO;
    MockOracle internal fixedO;
    MockOracle internal floatO;
    bytes32 internal mkt;
    bytes32[] internal swapIds;
    uint256 internal lastIdx;
    BucketOps internal ops;

    address internal incumbent = makeAddr("incumbent");
    address internal buyer = makeAddr("buyer");

    // ── Fill (mirrors DbgRealistic90dGas) ──────────────────────────────

    function _fund(address a, uint256 amt) internal {
        token.mint(a, amt);
        vm.prank(a);
        token.approve(address(swapCore), type(uint256).max);
    }

    function _seed() internal {
        vm.warp(SETUP);
        refO = new MockOracle();
        fixedO = new MockOracle();
        floatO = new MockOracle();
        refO.setValue(0);
        refO.setCumulativeIndex(RAY);
        lastIdx = RAY;
        fixedO.setValue(0.045e18);
        fixedO.setCompoundedQuote(true);
        floatO.setValue(0.045e18);
        (mkt,) = swapCore.createMarket(
            address(refO), address(fixedO), address(floatO), address(token),
            LEV, TERM, 0.01e18, 0.9e18, 0, true, 0, LIQ_INC, NBUCK, BI,
            address(0), address(0), false, 1,
            Types.RateConvention.Cumulative, address(0), type(uint256).max, type(uint256).max
        );
        _fund(incumbent, POOL);
        vm.prank(incumbent);
        swapCore.supplyCollateral(mkt, POOL, incumbent, 0);
        _fund(buyer, 200_000_000e6);
    }

    function _warpAndPoke(uint256 t) internal {
        vm.warp(t);
        lastIdx = RAY + uint256(0.04e18) * 1e9 * (t - SETUP) / YEAR;
        refO.setCumulativeIndex(lastIdx);
        swapCore.updateMarketRateIndex(mkt);
    }

    function _buyAt(uint256 t, int256 r, uint256 notional) internal {
        _warpAndPoke(t);
        fixedO.setValue(r);
        floatO.setValue(r);
        vm.prank(buyer);
        swapIds.push(
            swapCore.buySwap(mkt, notional, buyer, type(int256).max, type(uint256).max, type(uint256).max)
        );
    }

    function _fill(uint256 bands, uint256 notionalPerSwap) internal {
        for (uint256 k = 0; k < 10; k++) {
            uint256 base = SETUP + k * BI;
            (uint256 o1, uint256 o2) =
                k == 0 ? (uint256(BI) * 85 / 100, uint256(BI) * 95 / 100) : (uint256(BI) / 10, uint256(BI) * 6 / 10);
            for (uint256 b = 0; b < bands; b++) {
                int256 r = b == 0 ? int256(0.045e18) : int256(0.065e18);
                _buyAt(base + o1 + b * 60, r + 0.0002e18, notionalPerSwap);
            }
            for (uint256 b = 0; b < bands; b++) {
                int256 r = b == 0 ? int256(0.045e18) : int256(0.065e18);
                _buyAt(base + o2 + b * 60, r - 0.0002e18, notionalPerSwap);
            }
        }
        uint256 bBase = SETUP + 10 * BI;
        for (uint256 b = 0; b < bands; b++) {
            int256 r = b == 0 ? int256(0.045e18) : int256(0.065e18);
            _buyAt(bBase + 60 + b * 60, r + 0.0002e18, notionalPerSwap);
        }
        for (uint256 b = 0; b < bands; b++) {
            int256 r = b == 0 ? int256(0.045e18) : int256(0.065e18);
            _buyAt(bBase + 1300 + b * 60, r - 0.0002e18, notionalPerSwap);
        }
    }

    /// @dev Mirror every SwapCore position into a BucketOps aggregate — the production
    ///      addSwapToBucket path over the REAL structs, so buckets are byte-identical to
    ///      SwapCore's internal ones (which have no getter).
    function _mirror() internal {
        ops = new BucketOps();
        ops.config(Types.RateType.BUY_FIXED, BI, NBUCK, TERM, LEV);
        ops.setLiquidationIncentive(LIQ_INC);
        for (uint256 i = 0; i < swapIds.length; i++) {
            (bool ok, bytes memory d) =
                address(swapCore).staticcall(abi.encodeWithSignature("swapPositions(bytes32)", swapIds[i]));
            require(ok, "getter failed");
            ops.add(abi.decode(d, (Types.SwapPosition)));
        }
    }

    // ── Per-bucket analysis ────────────────────────────────────────────

    struct Probe {
        int256 enumAccLo;
        int256 enumAccHi;
        int256 enumFairLo;
        int256 enumFairHi;
        uint256 capBuyer;
        uint256 capPool;
        int256 certAccLo;
        int256 certAccHi;
        int256 certFairLo;
        int256 certFairHi;
        bool enumFireAcc; // accrued mark's (simplified) gate clauses pass
        bool enumFireFair; // fair mark's (simplified) gate clauses pass
        bool certFire;
    }

    function _analyze(uint256 id) internal view returns (bool active, Probe memory P) {
        Types.Bucket memory b = ops.get(id);
        if (b.lpNotional == 0) return (false, P);
        uint256 avgEntryTime = b.weightedEntryTime / b.lpNotional;
        uint256 el = block.timestamp > avgEntryTime ? block.timestamp - avgEntryTime : 0;
        if (el >= TERM) return (false, P); // expired: bracket path out of scope

        uint256[] memory tenors = new uint256[](1);
        tenors[0] = TERM - el;
        int256 fairRate = Utils.getBaseRateOracleBatch(address(fixedO), tenors)[0];

        BucketBoundsLib.Ctx memory ctx = BucketBoundsLib.Ctx({
            swapTerm: TERM,
            rateType: Types.RateType.BUY_FIXED,
            projectedRate: 0,
            oracleIndex: lastIdx,
            convention: Types.RateConvention.Cumulative,
            accruedOnly: true,
            compoundAccruedBase: true,
            currentTime: block.timestamp,
            leverageMultiplier: LEV,
            liquidationIncentive: LIQ_INC
        });
        BucketBoundsLib.Boxes memory bx = BucketBoundsLib.decodeBoxes(b, ctx);

        SwapFormulas.DualCornerParams memory dp;
        dp.notional = b.lpNotional;
        dp.rLo = bx.rLo;
        dp.rHi = bx.rHi;
        dp.iLo = bx.iLo;
        dp.iHi = bx.iHi;
        dp.fLo = bx.fLo;
        dp.fHi = bx.fHi;
        dp.tLo = bx.tLo;
        dp.tHi = bx.tHi;
        dp.swapTerm = TERM;
        dp.rateType = Types.RateType.BUY_FIXED;
        dp.oracleIndex = lastIdx;
        dp.convention = Types.RateConvention.Cumulative;
        dp.currentTime = block.timestamp;
        dp.leverageMultiplier = LEV;
        dp.accruedCompound = true;
        dp.fairProjectedRate = fairRate;

        SwapFormulas.DualResult memory r = SwapFormulas.calculateBucketPnLDualRange(dp);
        P.enumAccLo = r.accruedLo;
        P.enumAccHi = r.accruedHi;
        P.enumFairLo = r.fairLo;
        P.enumFairHi = r.fairHi;
        P.capBuyer = r.capBuyerMin;
        P.capPool = r.capPoolMin;

        (bool ok, int256 cAccLo, int256 cAccHi, int256 cFairLo, int256 cFairHi) = SwapFormulas.certDualRanges(dp);
        require(ok, "seam bail must be unreachable on the organic book");
        (P.certAccLo, P.certAccHi, P.certFairLo, P.certFairHi) = (cAccLo, cAccHi, cFairLo, cFairHi);

        bool narrow = Utils.isNarrowBand(id % Utils.NUM_RATE_BANDS, Types.RateConvention.Cumulative);
        int256 bc = SwapFormulas.safeCast(r.capBuyerMin);
        int256 pc = SwapFormulas.safeCast(r.capPoolMin);
        // Enumerated gate: verbatim priceBucketForPool condition, split PER MARK as in production.
        // Buyer side mirrors the coupled production gate (zero overshoot ⟺ no member cap can bind
        // at any rate/fee evaluation point); pool side keeps this probe's simplified -pc form on
        // BOTH marks (no _accGateCap backoff, >= where production uses >) — the fire-rate stats
        // are calibrated against this simplified form.
        bool rangeHet = r.accruedLo != r.accruedHi || r.fairLo != r.fairHi;
        P.enumFireAcc = narrow && rangeHet && r.accGainOvershoot == 0 && r.accruedLo >= -pc;
        P.enumFireFair = narrow && rangeHet && r.fairGainOvershoot == 0 && r.fairLo >= -pc;
        // Certificate gate: same caps/inequalities, certificate ranges, box-width heterogeneity
        // (decidable without enumeration).
        bool het = bx.rLo != bx.rHi || bx.iLo != bx.iHi || bx.fLo != bx.fHi || bx.tLo != bx.tHi;
        P.certFire = narrow && het && P.certAccHi <= bc && P.certAccLo >= -pc && P.certFairHi <= bc
            && P.certFairLo >= -pc;
        active = true;
    }

    // ── Scenario driver ────────────────────────────────────────────────

    /// @dev Max cap usage across the four gated sides, in bp of the respective cap
    ///      (10000 == exactly at the gate boundary; fires iff < 10000 on every side).
    function _usageBp(Probe memory P) private pure returns (uint256 u) {
        if (P.certAccHi > 0) u = _u(u, uint256(P.certAccHi) * 10000 / P.capBuyer);
        if (P.certAccLo < 0) u = _u(u, uint256(-P.certAccLo) * 10000 / P.capPool);
        if (P.certFairHi > 0) u = _u(u, uint256(P.certFairHi) * 10000 / P.capBuyer);
        if (P.certFairLo < 0) u = _u(u, uint256(-P.certFairLo) * 10000 / P.capPool);
    }

    /// @dev Same metric over the ENUMERATED ranges — separates real PnL pressure on the gate from
    ///      certificate looseness.
    function _enumUsageBp(Probe memory P) private pure returns (uint256 u) {
        if (P.enumAccHi > 0) u = _u(u, uint256(P.enumAccHi) * 10000 / P.capBuyer);
        if (P.enumAccLo < 0) u = _u(u, uint256(-P.enumAccLo) * 10000 / P.capPool);
        if (P.enumFairHi > 0) u = _u(u, uint256(P.enumFairHi) * 10000 / P.capBuyer);
        if (P.enumFairLo < 0) u = _u(u, uint256(-P.enumFairLo) * 10000 / P.capPool);
    }

    function _u(uint256 a, uint256 b) private pure returns (uint256) {
        return a > b ? a : b;
    }

    function _scan(string memory label) internal {
        console.log(label);
        uint256 total;
        uint256 enumFires;
        uint256 partialFires;
        uint256 certFires;
        uint256 worstUsage;
        uint256 worstLoose;
        for (uint256 id = 0; id < uint256(NBUCK) * Utils.NUM_RATE_BANDS; id++) {
            (bool active, Probe memory P) = _analyze(id);
            if (!active) continue;
            total++;

            // Containment: the shipped certificate must over-approximate the enumerated ranges
            // on every organic bucket (arbitrary-box containment is CalmCertificate.t.sol's fuzz).
            assertLe(P.certAccLo, P.enumAccLo, "cert accLo must under-run enum");
            assertGe(P.certAccHi, P.enumAccHi, "cert accHi must over-run enum");
            assertLe(P.certFairLo, P.enumFairLo, "cert fairLo must under-run enum");
            assertGe(P.certFairHi, P.enumFairHi, "cert fairHi must over-run enum");

            if (P.enumFireAcc && P.enumFireFair) enumFires++;
            if (P.enumFireAcc != P.enumFireFair) partialFires++;
            if (P.certFire) assertTrue(P.enumFireAcc && P.enumFireFair, "cert fire must imply both marks' enumerated fire");
            if (P.certFire) certFires++;
            uint256 usage = _usageBp(P);
            worstUsage = _u(worstUsage, usage);
            uint256 enumW = uint256(P.enumAccHi - P.enumAccLo);
            if (enumW > 0) {
                worstLoose = _u(worstLoose, uint256(P.certAccHi - P.certAccLo) * 100 / enumW);
            }
            console.log("  bucket", id);
            console.log("    cert cap usage (bp, <10000 fires):", usage);
            console.log("    enum cap usage (bp):", _enumUsageBp(P));
            console.log("    enum fires acc/fair:", P.enumFireAcc, P.enumFireFair);
            console.log("    cert fires:", P.certFire);
        }
        console.log("  == totals ==");
        console.log("  active buckets:", total);
        console.log("  enumerated gate fires (both marks):", enumFires);
        console.log("  single-mark enumerated fires:", partialFires);
        console.log("  certificate fires:", certFires);
        console.log("  worst cap usage (bp):", worstUsage);
        console.log("  worst acc looseness (cert width, % of enum width):", worstLoose);
        assertEq(certFires, enumFires, "certificate must fire wherever the enumerated gate fires on both marks");
        assertGt(certFires, 0, "scenario must exercise the netted path");
    }

    function _run(uint256 bands, uint256 notionalPerSwap, string memory label) internal {
        _seed();
        _fill(bands, notionalPerSwap);
        _mirror();
        _scan(label);
        // Mid-life: half a window later (fresh poke — production supplies poke before pricing).
        _warpAndPoke(block.timestamp + BI / 2);
        _scan("  -- +BI/2 mid-life re-scan --");
    }

    function test_certFeasibility_oneBand() public {
        _run(1, 578_000_000e6, "== calm-cert probe: 90d, ~70% util, 11 windows x 1 band ==");
    }

    function test_certFeasibility_twoBands() public {
        _run(2, 236_000_000e6, "== calm-cert probe: 90d, ~70% util, 11 windows x 2 bands ==");
    }
}
