// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import { Types } from "../contracts/interfaces/Types.sol";
import { SwapFormulas } from "../contracts/lib/SwapFormulas.sol";
import { BucketBoundsLib } from "../contracts/lib/BucketBoundsLib.sol";
import { PoolInternalsLib } from "../contracts/lib/PoolInternalsLib.sol";
import { RateIndexLib } from "../contracts/lib/RateIndexLib.sol";
import { Utils } from "../contracts/lib/Utils.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { MockOracle } from "./mocks/MockOracle.sol";
import { BucketFuzzBase } from "./base/BucketFuzzBase.sol";

/// @title BucketBoundsSpreadContainmentTest
/// @notice The property the forced-exit leak check rests on (E422, VirtualShareLib.withdraw): the
///         EXACT netted mark a book is reported at — the un-margined legs behind
///         getVirtualSharePrice(Conservative) — never sits more than `spread` above the burn basis
///         `poolBounds` returns. Per mark, `accExact <= accruedLower + accruedSpread` and
///         `fairExact <= fairLower + fairSpread`; pool-wide, `min(exact) <= pnlLower + spread` under
///         the binding-leg rule `_burnQuote` applies. On a netted bucket it holds by construction
///         (the spread IS the netting margin the lower leg subtracts); on a bracketed bucket the
///         aggregate mark's netting residual has to sit inside the corner gap plus overshoots, which
///         nothing else pins. Runs the PRODUCTION fold on a storage bucket carrying every moment
///         addSwapToBucket keeps — the hot copy, the box decode and the mass-cap fold all read it —
///         across rate types, conventions, bands (netted and bracketed routes) and cap regimes.
contract BucketBoundsSpreadContainmentTest is BucketFuzzBase {
    uint32 internal constant NUM_BUCKETS = 25;

    mapping(uint256 => Types.Bucket) internal buckets;
    Types.Market internal market;
    RateIndexLib.RateIndex internal rateIndex; // read only on the expired route, which the generator avoids
    MockOracle internal baseOracle;

    function setUp() public {
        baseOracle = new MockOracle();
        market.swapTerm = TERM;
        market.numBuckets = NUM_BUCKETS;
        market.bucketInterval = uint32(INTERVAL);
        market.baseSwapRateOracle = address(baseOracle);
        market.referenceRateOracle = address(baseOracle);
    }

    /// forge-config: default.fuzz.runs = 2000
    function testFuzz_reportedMarkWithinSpread(uint256 seed) public {
        Scenario memory s = _scenario(seed);
        // Active buckets only: the expired route prices an exact point (spread 0) off a reference
        // index history this harness does not carry.
        if (s.currentTime >= T0 + TERM) s.currentTime = T0 + TERM - 1;
        uint256 count = 1 + (seed % 5);
        Member[] memory members = new Member[](count);
        for (uint256 m = 0; m < count; m++) {
            members[m] = _member(uint256(keccak256(abi.encode(seed, m))), s);
        }
        _check(members, s, seed % Utils.NUM_RATE_BANDS);
    }

    /// The cap-after-netting finding's shape: a deeply-capped loser netted against a winner, the
    /// aggregate mark understating the accrued leg inside a wide bracket.
    function test_findingShape_cappedLoserNettedAgainstWinner() public {
        Scenario memory s;
        s.rateType = Types.RateType.BUY_FIXED;
        s.convention = Types.RateConvention.Cumulative;
        s.currentTime = T0 + TERM - 1;
        s.leverage = 12e18;
        s.liqIncentive = 0.05e18;
        s.projectedRate = 0.05e18;
        s.oracleIndex = RAY + (RAY * 30 / 100) * TERM / YEAR;

        Member[] memory members = new Member[](2);
        members[0] = Member(1_000_000e6, 0.02e18, 0, 0, T0, RAY);
        members[1] = Member(1_000_000e6, 0.60e18, 0, 0, T0, RAY);

        _check(members, s, 3);
    }

    /// The dust route (both sides under totalCollateral / DUST_BUCKET_DIVISOR) prices the bucket at
    /// its full collateral bracket and charges NO spread: that width is the discount every burn
    /// accepts, and charging it as forfeitable slack would let a few dust swaps close the
    /// permissionless exit (MarketAdapterDustHatch). The exact marks sit inside the bracket.
    function test_dustRouteChargesNoSpread() public {
        Scenario memory s;
        s.rateType = Types.RateType.BUY_FIXED;
        s.convention = Types.RateConvention.Cumulative;
        s.currentTime = T0 + TERM - 1;
        s.leverage = 12e18;
        s.liqIncentive = 0.05e18;
        s.projectedRate = 0.05e18;
        s.oracleIndex = RAY + (RAY * 30 / 100) * TERM / YEAR;

        Member[] memory members = new Member[](2);
        members[0] = Member(1_000_000e6, 0.02e18, 0, 0, T0, RAY);
        members[1] = Member(1_000_000e6, 0.60e18, 0, 0, T0, RAY);
        uint256 id = _prime(members, s, 3);

        Types.Bucket memory b = buckets[id];
        uint256 poolTc = Math.max(b.totalBuyerCollateral, b.totalPoolBacking) * BucketBoundsLib.DUST_BUCKET_DIVISOR;
        (int256 mintUpper, int256 accLo, int256 fairLo, bool capBinds, uint256 accSp, uint256 fairSp, uint256 dustW) =
            BucketBoundsLib.poolBounds(buckets, market, rateIndex, s.oracleIndex, s.convention, poolTc);

        assertEq(mintUpper, int256(b.totalBuyerCollateral), "mint at +buyer collateral");
        assertEq(accLo, -int256(b.totalPoolBacking), "accrued burn leg at -pool backing");
        assertEq(fairLo, accLo, "fair burn leg at -pool backing");
        assertFalse(capBinds, "dust buckets are not cap-classified");
        assertEq(accSp, 0, "accrued spread charged on the dust route");
        assertEq(fairSp, 0, "fair spread charged on the dust route");
        assertEq(dustW, b.totalBuyerCollateral + b.totalPoolBacking, "dust width is the bucket's collateral bracket");

        (int256 accExact, int256 fairExact) = _exactMarks(id, s);
        assertGe(accExact, accLo, "accrued: exact mark below the bracket");
        assertLe(accExact, mintUpper, "accrued: exact mark above the bracket");
        assertGe(fairExact, fairLo, "fair: exact mark below the bracket");
        assertLe(fairExact, mintUpper, "fair: exact mark above the bracket");
    }

    function _check(Member[] memory members, Scenario memory s, uint256 band) internal {
        uint256 id = _prime(members, s, band);

        // poolTotalCollateral 0 disables the dust short-circuit, so every bucket takes the tight path.
        (int256 mintUpper, int256 accLo, int256 fairLo,, uint256 accSp, uint256 fairSp, uint256 dustW) =
            BucketBoundsLib.poolBounds(buckets, market, rateIndex, s.oracleIndex, s.convention, 0);
        (int256 accExact, int256 fairExact) = _exactMarks(id, s);
        assertEq(dustW, 0, "no dust width off the tight path");

        assertLe(accExact, accLo + int256(accSp), "accrued: exact mark above lower + spread");
        assertLe(fairExact, fairLo + int256(fairSp), "fair: exact mark above lower + spread");
        assertGe(mintUpper, accExact, "accrued: exact mark above the mint upper");

        int256 pnlLower = fairLo < accLo ? fairLo : accLo;
        uint256 spread = accLo < fairLo ? accSp : (fairLo < accLo ? fairSp : Math.min(accSp, fairSp));
        int256 reported = fairExact < accExact ? fairExact : accExact;
        assertLe(reported, pnlLower + int256(spread), "pool: reported mark above burn basis + spread");
    }

    /// Builds and installs the bucket, then sets the market and clock the fold reads.
    function _prime(Member[] memory members, Scenario memory s, uint256 band) internal returns (uint256 id) {
        (Types.Bucket memory built,) = _build(members, s);
        id = _install(built, members, s, band);
        market.rateType = s.rateType;
        market.leverageMultiplier = uint64(s.leverage);
        market.liquidationIncentive = s.liqIncentive;
        baseOracle.setValue(s.projectedRate);
        vm.warp(s.currentTime);
    }

    /// The exact marks off the installed storage bucket, exactly as calculateTotalUnrealizedPnL
    /// values an active bucket.
    function _exactMarks(uint256 id, Scenario memory s) internal view returns (int256 accExact, int256 fairExact) {
        Types.Bucket memory b = buckets[id];
        bool compound = Utils.compoundedAccrualBasis(s.convention, s.rateType);
        accExact = SwapFormulas.calculateBucketUnrealizedPnL(
            b, TERM, s.rateType, 0, s.oracleIndex, 0, s.convention, true, compound, s.currentTime
        );
        fairExact = SwapFormulas.calculateBucketUnrealizedPnL(
            b, TERM, s.rateType, s.projectedRate, s.oracleIndex, 0, s.convention, false, false, s.currentTime
        );
    }

    /// @dev Writes the built bucket at `band` in the window's slot, marks it occupied, and adds the
    ///      moments addSwapToBucket keeps that _build does not: the convexity moments the exact mark
    ///      reads and the certified / cap-surplus moments the box decode and mass-cap fold read.
    function _install(Types.Bucket memory built, Member[] memory members, Scenario memory s, uint256 band)
        internal
        returns (uint256 id)
    {
        id = ((T0 / INTERVAL) % NUM_BUCKETS) * Utils.NUM_RATE_BANDS + band;
        buckets[id] = built;
        buckets[Utils.OCCUPANCY_KEY_BASE + (id >> 8)].lpNotional = 1 << (id & 255);
        Types.Bucket storage sb = buckets[id];
        for (uint256 m = 0; m < members.length; m++) {
            Member memory mem = members[m];
            uint256 absRate = SwapFormulas.abs(mem.baseRate);
            sb.weightedRateSq += Math.mulDiv(mem.notional, absRate * absRate, WAD);
            sb.weightedRateTime += mem.baseRate * SwapFormulas.safeCast(mem.notional * mem.entryTime);
            sb.weightedTimeSq += mem.notional * (mem.entryTime * mem.entryTime);
            PoolInternalsLib.certifiedMomentsOnAdd(
                sb,
                _lpRate(mem, s),
                mem.notional,
                mem.entryIndex,
                mem.utilFee + mem.riskPremium,
                m == 0,
                _buyerCap(mem, s),
                TERM,
                s.leverage
            );
        }
    }
}
