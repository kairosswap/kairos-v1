// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface ISwapCoreLP {
    function supplyCollateral(bytes32 marketId, uint256 amount, address onBehalfOf, uint256 minSharesOut) external;
    function setAuthorization(address authorized, bool status) external;
}

/// @notice Minimal mock contract-LP used to verify that withdrawCollateral routes proceeds
///         to a contract-type onBehalfOf (not msg.sender, and no receive callback required).
contract MockLPContract {
    ISwapCoreLP public immutable swapCore;

    constructor(address _swapCore) {
        swapCore = ISwapCoreLP(_swapCore);
    }

    function approveToken(address token, uint256 amount) external {
        IERC20(token).approve(address(swapCore), amount);
    }

    function supplyCollateral(bytes32 marketId, uint256 amount) external {
        swapCore.supplyCollateral(marketId, amount, address(this), 0);
    }

    function authorize(address operator) external {
        swapCore.setAuthorization(operator, true);
    }
}
