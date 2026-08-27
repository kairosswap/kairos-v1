// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../../contracts/SwapCore.sol";
import "../mocks/MockOracle.sol";
import "../base/BaseTest.sol";

/// @title SwapHandler
/// @notice Stateful handler for invariant testing of the Kairos protocol.
///         Each public handler_ function is called randomly by the Foundry invariant fuzzer.
contract SwapHandler is Test {
    // ── References ────────────────────────────────────────────────────
    SwapCore public swapCore;
    TestERC20 public token;
    MockOracle public referenceRateOracle;

    bytes32 public fixedMarketId;
    bytes32 public floatingMarketId;

    address[] public lps;
    address[] public buyers;

    // ── Ghost Variables ───────────────────────────────────────────────
    uint256 public ghost_totalLpDeposited;
    uint256 public ghost_totalLpWithdrawn;
    uint256 public ghost_totalSettlements;
    uint256 public ghost_totalLiquidations;

    bytes32[] public ghost_activeSwapIds;
    bytes32[] public ghost_allSwapIds;
    mapping(bytes32 => bool) public ghost_swapSettled;
    mapping(bytes32 => bytes32) public ghost_swapMarketId;

    // Call tracking for coverage verification
    mapping(string => uint256) public callCounts;

    // ── Constructor ───────────────────────────────────────────────────
    constructor(
        SwapCore _swapCore,
        TestERC20 _token,
        MockOracle _referenceRateOracle,
        bytes32 _fixedMarketId,
        bytes32 _floatingMarketId,
        address[] memory _lps,
        address[] memory _buyers
    ) {
        swapCore = _swapCore;
        token = _token;
        referenceRateOracle = _referenceRateOracle;
        fixedMarketId = _fixedMarketId;
        floatingMarketId = _floatingMarketId;
        lps = _lps;
        buyers = _buyers;
    }

    // ── Internal Helpers ──────────────────────────────────────────────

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
        (, address userAddress, , , , , , , , , , , ,) = swapCore.swapPositions(swapId);
        return userAddress;
    }

    // ── Handler Functions ─────────────────────────────────────────────

    function handler_supplyCollateral(uint256 actorSeed, uint256 amount, uint256 marketSeed) external {
        callCounts["supplyCollateral"]++;

        address lp = lps[bound(actorSeed, 0, lps.length - 1)];
        bytes32 marketId = _selectMarket(marketSeed);
        amount = bound(amount, 1e6, 1_000_000e6);

        _mintAndApprove(lp, amount);

        vm.prank(lp);
        try swapCore.supplyCollateral(marketId, amount, lp, 0) {
            ghost_totalLpDeposited += amount;
        } catch {}
    }

    function handler_withdrawCollateral(uint256 actorSeed, uint256 marketSeed) external {
        callCounts["withdrawCollateral"]++;

        address lp = lps[bound(actorSeed, 0, lps.length - 1)];
        bytes32 marketId = _selectMarket(marketSeed);

        vm.prank(lp);
        try swapCore.withdrawCollateral(marketId, type(uint256).max, lp, lp, 0, 0) returns (uint256 withdrawn) {
            ghost_totalLpWithdrawn += withdrawn;
        } catch {}
    }

    function handler_buySwap(uint256 actorSeed, uint256 notional, uint256 marketSeed) external {
        callCounts["buySwap"]++;

        address buyer = buyers[bound(actorSeed, 0, buyers.length - 1)];
        bytes32 marketId = _selectMarket(marketSeed);
        notional = bound(notional, 100e6, 100_000e6);

        // Mint generous amount to cover collateral + protocol fee
        _mintAndApprove(buyer, notional);

        vm.prank(buyer);
        try swapCore.buySwap(marketId, notional, buyer, type(int256).max, 0, type(uint256).max) returns (bytes32 swapId) {
            ghost_activeSwapIds.push(swapId);
            ghost_allSwapIds.push(swapId);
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
            ghost_swapSettled[swapId] = true;
            ghost_totalSettlements++;
            _removeActiveSwap(idx);
        } catch {}
    }

    function handler_exitSwapEarly(uint256 swapSeed) external {
        callCounts["exitSwapEarly"]++;
        if (ghost_activeSwapIds.length == 0) return;

        uint256 idx = bound(swapSeed, 0, ghost_activeSwapIds.length - 1);
        bytes32 swapId = ghost_activeSwapIds[idx];
        bytes32 marketId = ghost_swapMarketId[swapId];
        address owner = _getSwapOwner(swapId);

        Types.ExitRequest[] memory requests = new Types.ExitRequest[](1);
        requests[0] = Types.ExitRequest(swapId, 0);

        vm.prank(owner);
        try swapCore.exitSwapEarly(requests, owner) {
            ghost_swapSettled[swapId] = true;
            ghost_totalSettlements++;
            _removeActiveSwap(idx);
        } catch {}
    }

    function handler_liquidateSwap(uint256 swapSeed) external {
        callCounts["liquidateSwap"]++;
        if (ghost_activeSwapIds.length == 0) return;

        uint256 idx = bound(swapSeed, 0, ghost_activeSwapIds.length - 1);
        bytes32 swapId = ghost_activeSwapIds[idx];
        bytes32 marketId = ghost_swapMarketId[swapId];

        try swapCore.liquidateSwap(swapId) {
            ghost_swapSettled[swapId] = true;
            ghost_totalLiquidations++;
            _removeActiveSwap(idx);
        } catch {}
    }

    function handler_advanceTime(uint256 secs) external {
        callCounts["advanceTime"]++;
        secs = bound(secs, 1, 43200); // Up to 12 hours
        vm.warp(block.timestamp + secs);
        // MockOracle auto-projects cumulative index — no explicit update needed
    }

    function handler_changeRate(int256 newRate) external {
        callCounts["changeRate"]++;
        newRate = bound(newRate, -0.5e18, 2e18);
        referenceRateOracle.setValue(newRate);
    }

    // ── View Helpers for Invariant Assertions ─────────────────────────

    function getActiveSwapCount() external view returns (uint256) {
        return ghost_activeSwapIds.length;
    }

    function getAllSwapCount() external view returns (uint256) {
        return ghost_allSwapIds.length;
    }

    function getActiveSwapId(uint256 index) external view returns (bytes32) {
        return ghost_activeSwapIds[index];
    }

    function getAllSwapId(uint256 index) external view returns (bytes32) {
        return ghost_allSwapIds[index];
    }
}
