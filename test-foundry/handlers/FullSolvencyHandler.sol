// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../../contracts/SwapCore.sol";
import "../mocks/MockOracle.sol";
import "../base/BaseTest.sol";

/// @title FullSolvencyHandler
/// @notice Stateful invariant handler that drives BOTH markets of a pair (which share one
///         `swapToken`) through the full lifecycle — supply, withdraw, buy (direction-aware),
///         settle, early-exit, liquidate — plus time/rate movement and expiry-pointer advancement
///         so the E415 gate self-heals and settlement/liquidation actually fire. Richer than the
///         existing SwapHandler (multi-market, direction-aware buys, liquidation churn), for
///         stressing pool solvency under adversarial interleavings. All actions are try/catch
///         no-ops on revert (matches fail_on_revert = false).
contract FullSolvencyHandler is Test {
    SwapCore public swapCore;
    TestERC20 public token;
    MockOracle public referenceRateOracle;

    bytes32 public fixedMarketId;
    bytes32 public floatingMarketId;

    address[] public lps;
    address[] public buyers;
    address public liquidator;

    bytes32[] public ghost_activeSwapIds;
    mapping(bytes32 => bytes32) public ghost_swapMarketId;
    mapping(string => uint256) public callCounts;

    constructor(
        SwapCore _swapCore,
        TestERC20 _token,
        MockOracle _referenceRateOracle,
        bytes32 _fixedMarketId,
        bytes32 _floatingMarketId,
        address[] memory _lps,
        address[] memory _buyers,
        address _liquidator
    ) {
        swapCore = _swapCore;
        token = _token;
        referenceRateOracle = _referenceRateOracle;
        fixedMarketId = _fixedMarketId;
        floatingMarketId = _floatingMarketId;
        lps = _lps;
        buyers = _buyers;
        liquidator = _liquidator;
    }

    function _selectMarket(uint256 seed) internal view returns (bytes32) {
        return seed % 2 == 0 ? fixedMarketId : floatingMarketId;
    }

    function _mintAndApprove(address user, uint256 amount) internal {
        token.mint(user, amount);
        vm.prank(user);
        token.approve(address(swapCore), amount);
    }

    function _removeActiveSwap(uint256 index) internal {
        uint256 last = ghost_activeSwapIds.length - 1;
        if (index != last) {
            ghost_activeSwapIds[index] = ghost_activeSwapIds[last];
        }
        ghost_activeSwapIds.pop();
    }

    function _getSwapOwner(bytes32 swapId) internal view returns (address) {
        (, address userAddress, , , , , , , , , , , , ) = swapCore.swapPositions(swapId);
        return userAddress;
    }

    // ── Actions ────────────────────────────────────────────────────────────────

    function handler_supplyCollateral(uint256 actorSeed, uint256 amount, uint256 marketSeed) external {
        callCounts["supplyCollateral"]++;
        address lp = lps[bound(actorSeed, 0, lps.length - 1)];
        bytes32 marketId = _selectMarket(marketSeed);
        amount = bound(amount, 1e6, 1_000_000e6);
        _mintAndApprove(lp, amount);
        vm.prank(lp);
        try swapCore.supplyCollateral(marketId, amount, lp, 0) {} catch {}
    }

    function handler_withdrawCollateral(uint256 actorSeed, uint256 marketSeed) external {
        callCounts["withdrawCollateral"]++;
        address lp = lps[bound(actorSeed, 0, lps.length - 1)];
        bytes32 marketId = _selectMarket(marketSeed);
        vm.roll(block.number + 1); // clear the same-block deposit/withdraw lock (E413)
        vm.prank(lp);
        try swapCore.withdrawCollateral(marketId, type(uint256).max, lp, lp, 0, 0) {} catch {}
    }

    function handler_buySwap(uint256 actorSeed, uint256 notional, uint256 marketSeed) external {
        callCounts["buySwap"]++;
        address buyer = buyers[bound(actorSeed, 0, buyers.length - 1)];
        bytes32 marketId = _selectMarket(marketSeed);
        notional = bound(notional, 100e6, 100_000e6);
        // Direction-aware slippage sentinel: BUY_FIXED disables with int256.max, BUY_FLOATING with int256.min.
        int256 rateBound = marketId == floatingMarketId ? type(int256).min : type(int256).max;
        _mintAndApprove(buyer, notional);
        vm.prank(buyer);
        try swapCore.buySwap(marketId, notional, buyer, rateBound, 0, type(uint256).max) returns (bytes32 swapId) {
            ghost_activeSwapIds.push(swapId);
            ghost_swapMarketId[swapId] = marketId;
        } catch {}
    }

    function handler_makePayment(uint256 swapSeed) external {
        callCounts["makePayment"]++;
        if (ghost_activeSwapIds.length == 0) return;
        uint256 idx = bound(swapSeed, 0, ghost_activeSwapIds.length - 1);
        bytes32 swapId = ghost_activeSwapIds[idx];
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        try swapCore.makePayment(ids) {
            _removeActiveSwap(idx);
        } catch {}
    }

    function handler_exitSwapEarly(uint256 swapSeed) external {
        callCounts["exitSwapEarly"]++;
        if (ghost_activeSwapIds.length == 0) return;
        uint256 idx = bound(swapSeed, 0, ghost_activeSwapIds.length - 1);
        bytes32 swapId = ghost_activeSwapIds[idx];
        address owner = _getSwapOwner(swapId);
        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest(swapId, 0);
        vm.prank(owner);
        try swapCore.exitSwapEarly(requests, owner) {
            _removeActiveSwap(idx);
        } catch {}
    }

    function handler_liquidateSwap(uint256 swapSeed) external {
        callCounts["liquidateSwap"]++;
        if (ghost_activeSwapIds.length == 0) return;
        uint256 idx = bound(swapSeed, 0, ghost_activeSwapIds.length - 1);
        bytes32 swapId = ghost_activeSwapIds[idx];
        vm.prank(liquidator);
        try swapCore.liquidateSwap(swapId) {
            _removeActiveSwap(idx);
        } catch {}
    }

    function handler_advanceExpiryPointer(uint256 marketSeed) external {
        callCounts["advanceExpiryPointer"]++;
        bytes32 marketId = _selectMarket(marketSeed);
        try swapCore.advanceExpiryPointer(marketId) {} catch {}
    }

    function handler_advanceTime(uint256 secs) external {
        callCounts["advanceTime"]++;
        secs = bound(secs, 1, 2 days); // long enough that swaps past the 1-day term can expire
        vm.warp(block.timestamp + secs);
    }

    function handler_changeRate(int256 newRate) external {
        callCounts["changeRate"]++;
        // Non-negative only: a Cumulative reference oracle is monotone, and a negative implied rate
        // can make MTM/share-price views revert E512 (a remaining-tenor consumer). 0%..200% still
        // drives liquidations via upward spikes.
        newRate = bound(newRate, 0, 2e18);
        referenceRateOracle.setValue(newRate);
    }

    // ── Views ────────────────────────────────────────────────────────────────

    function activeSwapCount() external view returns (uint256) {
        return ghost_activeSwapIds.length;
    }
}
