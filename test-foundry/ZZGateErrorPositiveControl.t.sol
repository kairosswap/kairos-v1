// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/lib/Utils.sol";

/// Positive control for the mayContainMatured gate: how much does a matured unsettled
/// bystander actually distort the exact marginal mark? Measures the burn-price step
/// across a forced exit - the continuity property the vest exists to preserve.
/// Run once with the gate ON and once with it forced OFF.
contract GateErrorPositiveControl is BaseTest {
    MockOracle internal refO;
    MockOracle internal baseO;
    MockOracle internal floatBaseO;
    MockOracle internal rpO;
    bytes32 internal mkt;

    uint32 internal constant TERM = uint32(10 * 365 days);
    uint32 internal constant INTERVAL = uint32((uint256(TERM) + 5) / 6);
    uint32 internal constant NBUCKETS = 7;
    uint64 internal constant LEVERAGE = 1e18;
    uint256 internal constant LP_AMOUNT = 20_000_000e6;

    function setUp() public override {
        super.setUp();
        refO = new MockOracle(); baseO = new MockOracle();
        floatBaseO = new MockOracle(); rpO = new MockOracle();
        refO.setValue(0.05e18);
        baseO.setValue(0.05e18); baseO.setCompoundedQuote(true);
        floatBaseO.setValue(0.05e18); rpO.setValue(0);
        bytes32 f;
        (f, mkt) = swapCore.createMarket(
            address(refO), address(baseO), address(floatBaseO), address(token),
            LEVERAGE, TERM, 0, 0.7e18, 0, true, 0, DEFAULT_LIQ_INCENTIVE,
            NBUCKETS, INTERVAL, address(rpO), address(rpO), false, 1,
            Types.RateConvention.Cumulative, 0, false, address(0), 0, type(uint256).max
        );
        f;
        uint256 aligned = ((block.timestamp / uint256(INTERVAL)) + 1) * uint256(INTERVAL);
        vm.warp(aligned);
        swapCore.updateMarketRateIndex(mkt);
        _supplyCollateral(lp1, mkt, LP_AMOUNT);
    }

    function _run(uint256 bystanderNotional, uint256 whaleNotional, string memory label) internal {
        uint256 t0 = block.timestamp;
        _buySwap(buyer1, mkt, bystanderNotional); // matures, left unsettled

        vm.warp(t0 + uint256(NBUCKETS) * uint256(INTERVAL));
        swapCore.updateMarketRateIndex(mkt);
        bytes32 whale = _buySwap(buyer2, mkt, whaleNotional);

        vm.warp(block.timestamp + 1 days);
        refO.setValue(2.5e18);
        baseO.setValue(0.001e18);
        floatBaseO.setValue(0.001e18);
        swapCore.updateMarketRateIndex(mkt);

        uint256 burnPre = swapCore.getPoolBurnPrice(mkt);
        vm.prank(liquidator);
        swapCore.liquidateSwap(whale);
        uint256 burnPost = swapCore.getPoolBurnPrice(mkt);
        uint256 reserve = swapCore.vestingOutstanding(mkt);

        emit log_string(label);
        emit log_named_uint("  bystander notional", bystanderNotional);
        emit log_named_uint("  reserve booked", reserve);
        emit log_named_uint("  burn price PRE ", burnPre);
        emit log_named_uint("  burn price POST", burnPost);
        if (burnPost > burnPre) {
            emit log_named_uint("  >>> BURN PRICE STEPPED UP by", burnPost - burnPre);
        } else {
            emit log_named_uint("  burn price did not step up; delta down", burnPre - burnPost);
        }
    }

    function test_dustBystander() public { _run(100e6, 39_000_000e6, "DUST bystander ($100)"); }
    function test_largeBystander() public { _run(10_000_000e6, 20_000_000e6, "LARGE bystander (10M notional)"); }
    function test_hugeBystander() public { _run(30_000_000e6, 9_000_000e6, "HUGE bystander (30M notional)"); }
}
