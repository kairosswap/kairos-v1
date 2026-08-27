// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";
import "../contracts/SwapPositionWrapper.sol";

/// @title SwapPositionWrapperGas
/// @notice Gas benchmarks for custodial SwapPositionWrapper operations
contract SwapPositionWrapperGas is BaseTest {
    SwapPositionWrapper public wrapper;

    // Pre-created swaps for benchmarking
    bytes32 public swapId1;
    bytes32 public swapId2;
    uint256 public wrappedTokenId;

    function setUp() public override {
        super.setUp();

        // Deploy wrapper
        wrapper = new SwapPositionWrapper(address(swapCore));

        // Supply liquidity
        _supplyCollateral(lp1, fixedMarketId, 10_000_000e6);

        // Pre-create swaps for testing (this cost is NOT measured)
        swapId1 = _buySwap(buyer1, fixedMarketId, 100_000e6);
        swapId2 = _buySwap(buyer1, fixedMarketId, 100_000e6);

        // Pre-authorize wrapper for buyer1
        vm.prank(buyer1);
        swapCore.setAuthorization(address(wrapper), true);

        // Pre-wrap one position for transfer/unwrap/settle tests
        vm.prank(buyer1);
        wrappedTokenId = wrapper.wrap(swapId1);
    }

    /// @notice Measure gas for wrap() (custodial — includes transferSwapPosition)
    function test_gas_wrap() public {
        vm.prank(buyer1);
        uint256 gasBefore = gasleft();
        wrapper.wrap(swapId2);
        uint256 gasUsed = gasBefore - gasleft();

        emit log_named_uint("wrap() gas", gasUsed);
    }

    /// @notice Measure gas for unwrap() (returns swap to holder)
    function test_gas_unwrap() public {
        vm.prank(buyer1);
        uint256 gasBefore = gasleft();
        wrapper.unwrap(wrappedTokenId);
        uint256 gasUsed = gasBefore - gasleft();

        emit log_named_uint("unwrap() gas", gasUsed);
    }

    /// @notice Measure gas for pure ERC721 transferFrom() (no SwapCore interaction)
    function test_gas_transfer() public {
        vm.prank(buyer1);
        uint256 gasBefore = gasleft();
        wrapper.transferFrom(buyer1, buyer2, wrappedTokenId);
        uint256 gasUsed = gasBefore - gasleft();

        emit log_named_uint("transferFrom() gas", gasUsed);
    }

    /// @notice Measure gas for settle() (reads settlementPayouts from SwapCore)
    function test_gas_settle() public {
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        uint256 gasBefore = gasleft();
        wrapper.settle(wrappedTokenId);
        uint256 gasUsed = gasBefore - gasleft();

        emit log_named_uint("settle() gas", gasUsed);
    }

    /// @notice Measure gas for redeem() (transfer funds + burn)
    function test_gas_redeem() public {
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);
        wrapper.settle(wrappedTokenId);

        vm.prank(buyer1);
        uint256 gasBefore = gasleft();
        wrapper.redeem(wrappedTokenId);
        uint256 gasUsed = gasBefore - gasleft();

        emit log_named_uint("redeem() gas", gasUsed);
    }

    /// @notice Measure gas for exitEarly()
    function test_gas_exitEarly() public {
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM / 2);

        vm.prank(buyer1);
        uint256 gasBefore = gasleft();
        wrapper.exitEarly(wrappedTokenId, 0);
        uint256 gasUsed = gasBefore - gasleft();

        emit log_named_uint("exitEarly() gas", gasUsed);
    }

    /// @notice Compare: direct SwapCore transfer vs NFT transfer (pure ERC721)
    function test_gas_comparison_transfer() public {
        // Create fresh swap for direct transfer test
        bytes32 directSwapId = _buySwap(buyer1, fixedMarketId, 100_000e6);

        // Measure direct SwapCore transfer
        vm.prank(buyer1);
        uint256 gasBefore1 = gasleft();
        swapCore.transferSwapPosition(directSwapId, buyer2, buyer1);
        uint256 directGas = gasBefore1 - gasleft();

        // Measure NFT transfer (pure ERC721, no SwapCore call)
        vm.prank(buyer1);
        uint256 gasBefore2 = gasleft();
        wrapper.transferFrom(buyer1, buyer2, wrappedTokenId);
        uint256 nftGas = gasBefore2 - gasleft();

        emit log_named_uint("Direct SwapCore transfer gas", directGas);
        emit log_named_uint("NFT transfer gas (pure ERC721)", nftGas);
        if (directGas > nftGas) {
            emit log_named_uint("NFT is CHEAPER by", directGas - nftGas);
        } else {
            emit log_named_uint("NFT overhead", nftGas - directGas);
        }
    }

    /// @notice Print USD cost estimates at various gas prices
    function test_gas_usd_estimates() public {
        vm.prank(buyer1);
        uint256 gasBefore = gasleft();
        wrapper.wrap(swapId2);
        uint256 wrapGas = gasBefore - gasleft();

        uint256 ethPrice = 2500;

        emit log("=== Gas Costs at $2500 ETH ===");
        emit log_named_uint("wrap() gas units", wrapGas);

        uint256 cost10gwei = (wrapGas * 10 * ethPrice) / 1e9;
        emit log_named_uint(
            "wrap() at 10 gwei (cents)",
            (cost10gwei * 100) / 1e18 > 0 ? (cost10gwei * 100) / 1e18 : (wrapGas * 10 * ethPrice) / 1e7
        );

        uint256 cost30gwei = (wrapGas * 30 * ethPrice) / 1e7;
        emit log_named_uint("wrap() at 30 gwei (cents)", cost30gwei);

        uint256 cost100gwei = (wrapGas * 100 * ethPrice) / 1e7;
        emit log_named_uint("wrap() at 100 gwei (cents)", cost100gwei);
    }
}
