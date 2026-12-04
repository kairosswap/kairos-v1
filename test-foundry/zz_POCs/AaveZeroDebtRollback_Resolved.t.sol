// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import { SwapFormulas } from "../../contracts/lib/SwapFormulas.sol";
import { ICumulativeRateOracle } from "../../contracts/interfaces/External.sol";
import { CumulativeIndexBorrowAave, IAavePool } from "../../contracts/oracles/cumulativeIndex/CumulativeIndexBorrowAave.sol";
import { IndexBaseRateV1, RawIndexBaseRateV1 } from "../../contracts/oracles/BaseRateAverageIndex/IndexBaseRateV1.sol";
import { AaveBaseBorrowRateMinimum } from "../../contracts/oracles/BaseRateAverageIndex/AaveBaseBorrowRateMinimum.sol";
import { IBaseRateMinimum } from "../../contracts/oracles/BaseRateAverageIndex/IBaseRateMinimum.sol";

/// @dev Model of the Aave V3 reserve state the adapters read. The view projects the stored index
///      at the current borrow rate from `lastUpdateTimestamp`; a reserve action (`updateState`)
///      persists that projection only while scaled variable debt is nonzero but always stamps the
///      timestamp — `ReserveLogic._updateIndexes`. The pool doubles as its own variable debt token.
contract AaveZeroDebtReserveModel {
    uint256 internal constant RAY = 1e27;

    uint256 public storedIndex = RAY;
    uint256 public lastUpdateTimestamp;
    int256 public rateWad; // current variable borrow rate; R0 at zero utilization
    uint256 public scaledDebt;
    bool public down; // pool views revert
    bool public debtTokenDown; // scaledTotalSupply reverts
    bool public unlisted;

    constructor(int256 rateWad_, uint256 scaledDebt_) {
        rateWad = rateWad_;
        scaledDebt = scaledDebt_;
        lastUpdateTimestamp = block.timestamp;
    }

    function setDown(bool v) external { down = v; }
    function setDebtTokenDown(bool v) external { debtTokenDown = v; }
    function setUnlisted(bool v) external { unlisted = v; }

    function projected() public view returns (uint256) {
        return SwapFormulas.calculateNewRateIndex(storedIndex, rateWad, block.timestamp - lastUpdateTimestamp);
    }

    /// @notice Any reserve action: supply, withdraw, flash loan, borrow, repay.
    function checkpoint() public {
        if (scaledDebt != 0) storedIndex = projected();
        lastUpdateTimestamp = block.timestamp;
    }

    function borrow(uint256 scaledAmount) external { checkpoint(); scaledDebt += scaledAmount; }
    function repayAll() external { checkpoint(); scaledDebt = 0; }

    // IAavePool
    function getReserveNormalizedVariableDebt(address) external view returns (uint256) {
        require(!down, "pool down");
        return projected();
    }

    function getReserveData(address) external view returns (IAavePool.ReserveDataLegacy memory r) {
        require(!down, "pool down");
        if (unlisted) return r;
        r.variableBorrowIndex = uint128(storedIndex);
        r.variableDebtTokenAddress = address(this);
    }

    // IAaveVariableDebtToken
    function scaledTotalSupply() external view returns (uint256) {
        require(!debtTokenDown, "debt token down");
        return scaledDebt;
    }
}

contract AaveZeroDebtStrategyModel {
    uint256 public immutable r0Ray;
    constructor(uint256 r0Ray_) { r0Ray = r0Ray_; }
    function getBaseVariableBorrowRate(address) external view returns (uint256) { return r0Ray; }
}

contract AaveZeroDebtDataProviderModel {
    address public immutable strategy;
    address public variableDebtToken;
    constructor(address strategy_, address variableDebtToken_) { strategy = strategy_; variableDebtToken = variableDebtToken_; }
    function setVariableDebtToken(address t) external { variableDebtToken = t; }
    function getInterestRateStrategyAddress(address) external view returns (address) { return strategy; }
    function getReserveTokensAddresses(address) external view returns (address, address, address) {
        return (address(0), address(0), variableDebtToken);
    }
}

/// @notice Adapter-level regression: `CumulativeIndexBorrowAave` reports the index Aave will
///         persist (stored at zero scaled debt, projected otherwise) and `AaveBaseBorrowRateMinimum`
///         suspends the R0 floor while the index cannot accrue.
contract AaveZeroDebtAdapterResolvedTest is Test {
    uint256 internal constant RAY = 1e27;
    int256 internal constant R0 = 0.01e18;
    uint256 internal constant R0_RAY = 0.01e27;
    // Warps use explicit arithmetic on this anchor: `block.timestamp + x` re-reads can be
    // folded across vm.warp calls within one function.
    uint256 internal constant START = 1_700_000_000;

    AaveZeroDebtReserveModel internal reserve;
    CumulativeIndexBorrowAave internal adapter;
    AaveZeroDebtDataProviderModel internal dataProvider;
    AaveBaseBorrowRateMinimum internal minimum;
    address internal asset = address(0xA55E7);

    function setUp() public {
        vm.warp(START);
        reserve = new AaveZeroDebtReserveModel(R0, 0);
        adapter = new CumulativeIndexBorrowAave(address(reserve), asset, "modeled Aave borrow index");
        dataProvider = new AaveZeroDebtDataProviderModel(address(new AaveZeroDebtStrategyModel(R0_RAY)), address(reserve));
        minimum = new AaveBaseBorrowRateMinimum(address(dataProvider), asset);
    }

    function test_zeroDebt_reportsStoredIndexAndNeverRollsBack() public {
        uint256 t = START + 1 hours;
        vm.warp(t);
        // Positive control: the raw Aave view projects at R0, and a reserve action discards it.
        assertGt(reserve.projected(), RAY, "raw view projects at R0");
        assertEq(_index(), RAY, "adapter reports the stored index at zero debt");
        reserve.checkpoint();
        assertEq(reserve.projected(), RAY, "checkpoint rolled the raw view back");
        assertEq(_index(), RAY, "adapter unchanged across the rollback");
        t += 1 days;
        vm.warp(t);
        assertGt(reserve.projected(), RAY);
        assertEq(_index(), RAY, "still flat: nothing is persisted at zero debt");
    }

    function test_nonzeroDebt_forwardsTheProjectionAavePersists() public {
        reserve.borrow(1e6);
        vm.warp(START + 1 days);
        uint256 projected = reserve.projected();
        assertGt(projected, RAY);
        assertEq(_index(), projected, "projection forwarded verbatim");
        reserve.checkpoint();
        assertEq(reserve.storedIndex(), projected, "Aave persisted exactly the projection");
        assertEq(_index(), projected, "no jump across the update");
    }

    function test_debtTransitions_keepTheAdapterMonotone() public {
        reserve.borrow(1e6);
        uint256 t = START + 3 days;
        vm.warp(t);
        uint256 last = _index();
        reserve.repayAll(); // persists the accrual to here, then debt = 0
        assertEq(_index(), last, "repay checkpoint persists the accrued index");
        for (uint256 i = 0; i < 5; i++) {
            t += 2 hours;
            vm.warp(t);
            assertGt(reserve.projected(), reserve.storedIndex(), "raw view keeps projecting");
            assertEq(_index(), last, "flat while debt is zero");
            reserve.checkpoint(); // raw view rolls back; the adapter has nothing to roll back
            assertEq(_index(), last);
        }
        reserve.borrow(1);
        t += 1 days;
        vm.warp(t);
        assertGt(_index(), last, "accrual resumes from the stored index once debt exists");
    }

    function test_minimum_floorTracksScaledDebt() public {
        (uint256 minWad, bool ok) = minimum.getMinimumWad();
        assertTrue(ok);
        assertEq(minWad, 0, "zero floor at zero debt");
        reserve.borrow(1);
        (minWad, ok) = minimum.getMinimumWad();
        assertTrue(ok);
        assertEq(minWad, uint256(R0), "R0 floor while the index accrues");
        reserve.repayAll();
        (minWad, ok) = minimum.getMinimumWad();
        assertTrue(ok);
        assertEq(minWad, 0, "floor suspended again once debt is gone");
    }

    function test_unlistedReserve_rejectedAtConstruction() public {
        dataProvider.setVariableDebtToken(address(0));
        vm.expectRevert(AaveBaseBorrowRateMinimum.ReserveNotListed.selector);
        new AaveBaseBorrowRateMinimum(address(dataProvider), asset);

        reserve.setUnlisted(true);
        vm.expectRevert(bytes("Reserve not listed"));
        new CumulativeIndexBorrowAave(address(reserve), asset, "unlisted");
    }

    function test_failClosed() public {
        bool ok;
        // Zero debt: the stored-index read fails.
        reserve.setUnlisted(true);
        (, ok) = adapter.getCumulativeIndex();
        assertFalse(ok, "delisted reserve: adapter invalid");
        reserve.setUnlisted(false);
        reserve.setDown(true);
        (, ok) = adapter.getCumulativeIndex();
        assertFalse(ok, "reverting pool at zero debt: adapter invalid");
        reserve.setDown(false);

        // Either branch: the debt-token read fails.
        reserve.setDebtTokenDown(true);
        (, ok) = adapter.getCumulativeIndex();
        assertFalse(ok, "reverting debt token: adapter invalid");
        (, ok) = minimum.getMinimumWad();
        assertFalse(ok, "reverting debt token: minimum invalid");
        reserve.setDebtTokenDown(false);

        // Nonzero debt: the projection read fails; the floor still reads its strategy.
        reserve.borrow(1);
        reserve.setDown(true);
        (, ok) = adapter.getCumulativeIndex();
        assertFalse(ok, "reverting pool at nonzero debt: adapter invalid");
        (uint256 minWad, bool minOk) = minimum.getMinimumWad();
        assertTrue(minOk);
        assertEq(minWad, uint256(R0));
    }

    function _index() internal view returns (uint256 idx) {
        bool ok;
        (idx, ok) = adapter.getCumulativeIndex();
        assertTrue(ok);
    }
}

/// @notice End-to-end regression for the zero-debt rollback finding, on the configuration that
///         drained the whole BUY_FLOATING pool backing pre-fix (20-minute term, 12x, five-minute
///         projection window). The reserve is live when the market is listed, then every borrower
///         repays; the attacker replays the open-at-peak / checkpoint / wait sequence and extracts
///         nothing, because the adapter never reports the projection and the floor is suspended.
contract AaveZeroDebtRollbackResolvedTest is BaseTest {
    uint256 internal constant RAY = 1e27;
    int256 internal constant R0 = 0.01e18;
    uint256 internal constant R0_RAY = 0.01e27;
    uint256 internal constant WINDOW = 5 minutes;
    uint256 internal constant RECOVERY_OVERSHOOT = 10 seconds;
    uint32 internal constant TERM = 20 minutes;
    uint64 internal constant LEVERAGE = 12e18;
    uint256 internal constant LP_AMOUNT = 1_000e6;
    // Warps use explicit arithmetic on this anchor: `block.timestamp + x` re-reads can be
    // folded across vm.warp calls within one function.
    uint256 internal constant START = 1_700_000_000;

    AaveZeroDebtReserveModel internal reserve;
    CumulativeIndexBorrowAave internal referenceOracle;
    AaveZeroDebtDataProviderModel internal dataProvider;
    AaveBaseBorrowRateMinimum internal minimum;
    IndexBaseRateV1 internal fixedBase;
    RawIndexBaseRateV1 internal floatingBase;
    bytes32 internal fixedMarket;
    bytes32 internal floatingMarket;
    address internal attacker;

    function setUp() public override {
        super.setUp();
        attacker = makeAddr("zero-debt rollback attacker");

        vm.warp(START);
        // The reserve is borrowed against when the market is listed.
        reserve = new AaveZeroDebtReserveModel(R0, 1e6);

        vm.warp(START + WINDOW);
        referenceOracle = new CumulativeIndexBorrowAave(address(reserve), address(token), "modeled Aave borrow index");
        dataProvider = new AaveZeroDebtDataProviderModel(address(new AaveZeroDebtStrategyModel(R0_RAY)), address(reserve));
        minimum = new AaveBaseBorrowRateMinimum(address(dataProvider), address(token));
        fixedBase = new IndexBaseRateV1(
            ICumulativeRateOracle(address(referenceOracle)),
            IBaseRateMinimum(address(minimum)),
            WINDOW,
            WINDOW,
            uint64(START),
            uint192(RAY),
            "Aave R0-floored compounded base"
        );
        floatingBase = new RawIndexBaseRateV1(fixedBase);

        (fixedMarket, floatingMarket) = swapCore.createMarket(
            address(referenceOracle), address(fixedBase), address(floatingBase), address(token),
            LEVERAGE, TERM, 0, 0.7e18, 0, true, 0, 0, 2, TERM,
            address(0), address(0), false, 1, Types.RateConvention.Cumulative, 0, false, address(0), 0, type(uint256).max
        );
        _supplyCollateral(lp1, fixedMarket, LP_AMOUNT);
        _supplyCollateral(lp2, floatingMarket, LP_AMOUNT);

        // Every borrower repays: the index Aave persisted up to here is the last it will write.
        reserve.repayAll();
        // One keeper cycle later the TWAR window no longer contains any real accrual.
        vm.warp(START + 2 * WINDOW);
        fixedBase.poke();
    }

    function test_rollbackSequenceExtractsNothing() public {
        uint256 entryIndex = _liveIndex();
        uint256 t = START + 3 * WINDOW;
        vm.warp(t);

        // Positive controls: the raw Aave view still projects at R0 and a reserve action still
        // discards it — the cross-protocol condition the finding rides on is present.
        assertGt(reserve.projected(), reserve.storedIndex(), "raw view projects");
        assertEq(_liveIndex(), entryIndex, "adapter reports the stored index instead");

        // Both sides quote zero: a flat index is a zero TWAR, and the R0 floor is suspended.
        (int256 floatingQuote, bool floatingOk) = floatingBase.getRateByTenor(TERM);
        (int256 fixedQuote, bool fixedOk) = fixedBase.getRateByTenor(TERM);
        assertTrue(floatingOk && fixedOk);
        assertEq(floatingQuote, 0, "BUY_FLOATING is not paid a fixed leg the index cannot fund");
        assertEq(fixedQuote, 0, "BUY_FIXED is not charged a floored rate against a flat index");

        // The attacker still opens at the projection peak and rolls the reserve back.
        bytes32 sw = _buySwap(attacker, floatingMarket, _capacity(floatingMarket, floatingQuote));
        Types.SwapPosition memory p = _position(sw);
        assertGt(p.notionalAmount, 0, "position opened");
        assertEq(p.entryFloatingIndex, entryIndex, "entry is the persisted index, not the projection");
        assertEq(p.baseRate, 0);
        uint256 rawPeak = reserve.projected();
        reserve.checkpoint();
        assertLt(reserve.projected(), rawPeak, "checkpoint rolled the raw view back");
        assertEq(_liveIndex(), entryIndex, "adapter did not move: nothing for the clamp to freeze");

        t += WINDOW + RECOVERY_OVERSHOOT;
        vm.warp(t);
        (uint256 net,) = swapCore.getFreshSwapNetAmount(sw);
        assertEq(net, 0, "no imbalance accrues on either side");

        // Real settlement at expiry: the buyer gets exactly its margin back, the LP pool is intact.
        vm.warp(p.entryTimestamp + TERM + 1);
        swapCore.updateMarketRateIndex(floatingMarket);
        uint256 before = token.balanceOf(attacker);
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = sw;
        swapCore.makePayment(ids);
        assertEq(token.balanceOf(attacker) - before, p.collateralBalance + p.liquidationBounty, "buyer made whole, no gain");
        (, uint256 poolAfter, uint256 lockedAfter) = swapCore.getPoolMetrics(floatingMarket);
        assertEq(lockedAfter, 0);
        assertEq(poolAfter, LP_AMOUNT, "LP pool undrained");
    }

    function test_floorResumesOnceTheReserveAccruesAgain() public {
        (int256 q, bool ok) = floatingBase.getRateByTenor(TERM);
        assertTrue(ok);
        assertEq(q, 0, "floor suspended while idle");
        reserve.borrow(1);
        (q, ok) = floatingBase.getRateByTenor(TERM);
        assertTrue(ok);
        assertEq(q, R0, "R0 floor is back as soon as the index accrues");
    }

    function _capacity(bytes32 market, int256 quote) internal view returns (uint256) {
        uint256 available = swapCore.totalLPAvailableCollateral(market);
        return SwapFormulas.calculateAvailableLiquidity(available, quote, TERM, LEVERAGE) * 999_999 / 1_000_000;
    }

    function _liveIndex() internal view returns (uint256 index) {
        bool valid;
        (index, valid) = referenceOracle.getCumulativeIndex();
        assertTrue(valid);
    }

    function _position(bytes32 swapId) internal view returns (Types.SwapPosition memory position) {
        (bool ok, bytes memory data) =
            address(swapCore).staticcall(abi.encodeWithSelector(swapCore.swapPositions.selector, swapId));
        assertTrue(ok);
        position = abi.decode(data, (Types.SwapPosition));
    }
}
