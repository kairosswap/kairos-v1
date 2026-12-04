// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Utils.sol";
import "./mocks/MockOracle.sol";

/// @notice End-to-end coverage of the early-exit FORFEIT branch at the TOP of the band ladder: a
///         >28% swap (band 8, the open high cap) exited on a book whose (18.5,28] neighbors share
///         its entry time in band 7. The remaining leg has turned buyer-favorable, so exiting
///         crystallizes value into the pool beyond the conservative (min accrued/fair) mark
///         (`jump > 0`) — the branch that actually books a vest, unlike a buyer-side liquidation
///         (its accrued-only trigger pins both marginal marks at the collateral cap, so its jump
///         is ~0).
///
///         WHAT THIS DETERMINISTICALLY GUARDS: add and removal route through the band ladder's top
///         split. The >28% swap owns band 8 (`T*9+8`) ALONE; the (18.5,28] neighbors own band 7
///         (`T*9+7`); the exit empties band 8 and leaves band 7 untouched. A ladder or routing
///         regression that collapses the top split (folding >28% into band 7) collides the occupancy
///         assertions below. The ladder is convention-uniform, so the same ids hold under any
///         convention argument.
///
///         WHAT IT DOES NOT (AND CANNOT) GUARD: the vested AMOUNT is band-insensitive here.
///         In this buyer-favorable scenario the min basis is the FAIR mark, whose marginal
///         `mark(with) - mark(without)` is linear in the bucket aggregates — so it equals the
///         swap's own standalone contribution regardless of which bucket forms the "without"
///         baseline (verified bit-identical across bucket-id choices at leverage up to the 12x
///         MAX_LEVERAGE). This test exercises the
///         forfeit vest path at the top band — coverage no other test provides.
contract EarlyExitBandConventionRegression is BaseTest {
    MockOracle internal spotRef;
    MockOracle internal spotBase;
    MockOracle internal spotFloatBase;
    MockOracle internal spotRP;

    bytes32 internal mkt; // SpotRate BUY_FIXED, early-exit enabled

    uint64 internal constant LEV = 6e18;
    uint32 internal constant TERM = 90 days;
    uint256 internal constant LP_SUPPLY = 20_000_000e6;
    uint256 internal constant OPENCAP_NOTIONAL = 500_000e6; // the >28% swap (Spot band 8) that gets early-exited
    uint256 internal constant NARROW_NOTIONAL = 2_000_000e6; // (18.5,28] neighbors (Spot band 7) in the collided bucket

    event EarlyExitValueVested(bytes32 indexed marketId, bytes32 indexed swapId, uint256 amount, uint64 dripEnd);

    function setUp() public override {
        super.setUp();
        spotRef = new MockOracle();
        spotBase = new MockOracle();
        spotFloatBase = new MockOracle();
        spotRP = new MockOracle();
        spotRef.setValue(0.05e18);
        spotBase.setValue(0.30e18); // BUY_FIXED baseRate starts >28% -> Spot band 8 (open cap)
        // Spot conventions forbid a compounded fixed-side quote (E613); leave it raw (default false).
        spotFloatBase.setValue(0.30e18);
        spotRP.setValue(0);

        (mkt,) = swapCore.createMarket(
            address(spotRef),
            address(spotBase),
            address(spotFloatBase),
            address(token),
            LEV,
            TERM,
            0.01e18, // utilFeeSlope — banding keys on baseRate (Utils.lpRateOf), so fees never move the band
            0.7e18,
            0.05e18,
            true, // earlyExitAllowed
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            11, // numBuckets: 11*13=143d >= 90d+13d (E705)
            15 days, // bucketInterval: 15*6=90d >= 90d (E729)
            address(spotRP),
            address(spotRP),
            false,
            1,
            Types.RateConvention.SpotRate,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0),
            0,
            type(uint256).max
        );
        _supplyCollateral(lp1, mkt, LP_SUPPLY);
        // Season the seed so subsequent buys price as seasoned (near-zero utilization fee).
        _advanceTime(1 hours + 1);
        vm.roll(block.number + 1);
    }

    function _baseRateAndEntry(bytes32 id) internal view returns (int256 baseRate, uint256 entryTs) {
        (,,,,,, baseRate,, entryTs,,,,,) = swapCore.swapPositions(id);
    }

    function _exitEarly(bytes32 swapId, address buyer) internal {
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({swapId: swapId, minExitAmount: 0});
        vm.prank(buyer);
        swapCore.exitSwapEarly(reqs, buyer);
    }

    function test_earlyExitForfeit_above28pct_topBandRouting() public {
        // Seed the band-7 (18.5,28] bucket with neighbors at 24% base.
        _setOracleRate(spotBase, 0.24e18);
        bytes32 n1 = _buySwap(buyer1, mkt, NARROW_NOTIONAL);
        bytes32 n2 = _buySwap(buyer2, mkt, NARROW_NOTIONAL);

        // The swap under test: 30% base -> Spot band 8 (open cap), same entry time as the neighbors.
        _setOracleRate(spotBase, 0.30e18);
        bytes32 s1 = _buySwap(buyer3, mkt, OPENCAP_NOTIONAL);

        (int256 rate, uint256 entryTs) = _baseRateAndEntry(s1);
        assertGt(rate, 0.28e18, "precondition: s1 baseRate above 28% (Spot band 8)");
        (int256 nRate,) = _baseRateAndEntry(n1);
        assertLe(nRate, 0.28e18, "precondition: neighbor baseRate in (18.5,28] (band 7)");
        assertGt(nRate, 0.185e18, "precondition: neighbor baseRate above 18.5%");

        uint256 band8 = Utils.getBucketId(entryTs, rate, 15 days, 11, Types.RateConvention.SpotRate);
        uint256 band7 = Utils.getBucketId(entryTs, nRate, 15 days, 11, Types.RateConvention.SpotRate);
        assertEq(band8, band7 + 1, "same window, adjacent top bands");

        // Add path routes through the top split: s1 alone in band 8, neighbors in band 7. A ladder
        // regression folding >28% into band 7 would collide s1 with the neighbors and leave band 8 empty.
        assertEq(_bucketAt(mkt, band8).lpNotional, OPENCAP_NOTIONAL, "s1 alone in band 8");
        assertEq(_bucketAt(mkt, band7).lpNotional, 2 * NARROW_NOTIONAL, "neighbors occupy band 7");

        // Turn the remaining leg buyer-favorable so exiting forfeits value into the pool (jump > 0).
        _advanceTime(30 days);
        _setOracleRate(spotBase, 0.60e18);

        vm.recordLogs();
        _exitEarly(s1, buyer3);

        // The forfeit engaged: the early-exit vest path ran to completion on a >28% SpotRate swap and
        // withheld a positive amount (this is the path that consumes _swapMarginalMtmPnL).
        uint256 booked = _earlyExitValueVested(mkt, s1);
        assertGt(booked, 0, "forfeit must vest a positive amount (jump > 0)");

        // Removal routes through the same top split: band-8 emptied, band-7 neighbors intact.
        assertEq(_bucketAt(mkt, band8).lpNotional, 0, "band-8 bucket emptied by the exit");
        assertEq(_bucketAt(mkt, band7).lpNotional, 2 * NARROW_NOTIONAL, "band-7 neighbors untouched");
    }

    function _earlyExitValueVested(bytes32 marketId, bytes32 swapId) internal returns (uint256 amount) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = EarlyExitValueVested.selector;
        bool found;
        for (uint256 i = 0; i < logs.length; i++) {
            if (
                logs[i].topics.length == 3 && logs[i].topics[0] == sig && logs[i].topics[1] == marketId
                    && logs[i].topics[2] == swapId
            ) {
                (amount,) = abi.decode(logs[i].data, (uint256, uint64));
                found = true;
                break;
            }
        }
        require(found, "EarlyExitValueVested not emitted for swap");
    }
}
