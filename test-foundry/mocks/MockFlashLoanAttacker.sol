// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface ISwapCore {
    function supplyCollateral(bytes32 marketId, uint256 amount, address onBehalfOf, uint256 minSharesOut) external;
    function withdrawCollateral(bytes32 marketId, uint256 amount, address onBehalfOf, address receiver, uint256 minCollateralOut, uint256 maxSharesToRedeem) external returns (uint256);
}

/// @notice Test helper that simulates a flash loan attack by depositing and withdrawing in one tx
contract MockFlashLoanAttacker {
    ISwapCore public immutable swapCore;

    constructor(address _swapCore) {
        swapCore = ISwapCore(_swapCore);
    }

    /// @notice Deposit and immediately withdraw in the same transaction
    function depositAndWithdraw(
        bytes32 marketId,
        address token,
        uint256 depositAmount,
        uint256 withdrawAmount
    ) external {
        IERC20(token).transferFrom(msg.sender, address(this), depositAmount);
        IERC20(token).approve(address(swapCore), depositAmount);
        swapCore.supplyCollateral(marketId, depositAmount, address(this), 0);
        swapCore.withdrawCollateral(marketId, withdrawAmount, address(this), address(this), 0, 0);
    }
}
