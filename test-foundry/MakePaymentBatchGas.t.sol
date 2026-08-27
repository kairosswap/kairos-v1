// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./base/BaseTest.sol";

/// @title MakePaymentBatchGas
/// @notice Measures gas for makePayment(bytes32[]) at various batch sizes to
///         establish a safe per-tx ceiling for the SupplyLiquidityWidget
///         auto-settle pre-step. All swaps in a batch are opened at the same
///         timestamp (worst realistic case: same bucket → max overlap on the
///         bucket-remove writes). Buyer/notional are identical so the only
///         variable across runs is N.
contract MakePaymentBatchGas is BaseTest {
    function setUp() public override {
        super.setUp();
        // Plenty of LP so larger batches don't run out of pool collateral.
        _supplyCollateral(lp1, fixedMarketId, 100_000_000e6);
    }

    /// @notice Open `n` swaps, expire them, and settle all in one makePayment
    /// call. Returns the gas consumed by makePayment alone (setup excluded).
    function _measureSettleBatch(uint256 n) internal returns (uint256) {
        bytes32[] memory ids = new bytes32[](n);
        for (uint256 i = 0; i < n; i++) {
            ids[i] = _buySwap(buyer1, fixedMarketId, 100_000e6);
        }
        _advanceTimeAndIndex(DEFAULT_SWAP_TERM + 1);

        uint256 g0 = gasleft();
        swapCore.makePayment(ids);
        return g0 - gasleft();
    }

    function test_gas_makePayment_1() public {
        uint256 g = _measureSettleBatch(1);
        emit log_named_uint("makePayment gas (n=1)", g);
        emit log_named_uint("makePayment gas/swap (n=1)", g);
    }

    function test_gas_makePayment_10() public {
        uint256 g = _measureSettleBatch(10);
        emit log_named_uint("makePayment gas (n=10)", g);
        emit log_named_uint("makePayment gas/swap (n=10)", g / 10);
    }

    function test_gas_makePayment_25() public {
        uint256 g = _measureSettleBatch(25);
        emit log_named_uint("makePayment gas (n=25)", g);
        emit log_named_uint("makePayment gas/swap (n=25)", g / 25);
    }

    function test_gas_makePayment_50() public {
        uint256 g = _measureSettleBatch(50);
        emit log_named_uint("makePayment gas (n=50)", g);
        emit log_named_uint("makePayment gas/swap (n=50)", g / 50);
    }

    function test_gas_makePayment_100() public {
        uint256 g = _measureSettleBatch(100);
        emit log_named_uint("makePayment gas (n=100)", g);
        emit log_named_uint("makePayment gas/swap (n=100)", g / 100);
    }
}
