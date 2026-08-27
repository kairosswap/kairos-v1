// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "../contracts/SwapCore.sol";
import "../contracts/Admin.sol";
import "./base/CoreDeployer.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

// Mock ERC20 token for testing
contract MockERC20 is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {
        _mint(msg.sender, 1000000 * 10 ** decimals());
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract SwapCoreTest is Test, CoreDeployer {
    SwapCore public swapCore;
    Admin public admin;
    MockERC20 public collateralToken;
    MockERC20 public paymentToken;

    address public owner = address(this);
    address public user1 = address(0x1);
    address public user2 = address(0x2);

    function setUp() public {
        // Deploy Admin contract
        admin = new Admin(address(0), 0, address(0), 0);

        // Deploy SwapCore logic behind a SwapStore (production topology)
        swapCore = deployCore(address(admin));

        // Deploy mock tokens
        collateralToken = new MockERC20("Mock USDC", "mUSDC");
        paymentToken = new MockERC20("Mock DAI", "mDAI");

        // Mint tokens to test users
        collateralToken.mint(user1, 10000 * 10 ** 18);
        collateralToken.mint(user2, 10000 * 10 ** 18);
        paymentToken.mint(user1, 10000 * 10 ** 18);
        paymentToken.mint(user2, 10000 * 10 ** 18);
    }

    function test_Deployment() public view {
        // Test that contracts deployed successfully
        assertEq(address(swapCore.admin()), address(admin));
        // SwapCore is ownerless: protocol-level admin authority lives entirely in Admin.
        assertEq(admin.owner(), owner);
    }

    function test_TokenBalances() public view {
        // Test that users received tokens
        assertEq(collateralToken.balanceOf(user1), 10000 * 10 ** 18);
        assertEq(paymentToken.balanceOf(user1), 10000 * 10 ** 18);
    }

    function test_RevertWhen_UnauthorizedOwnershipTransfer() public {
        // This should revert because user1 is not the owner of Admin
        vm.prank(user1);
        vm.expectRevert();
        admin.transferOwnership(user2);
    }

    function test_Authorization() public {
        // Test authorization pattern
        vm.prank(user1);
        swapCore.setAuthorization(user2, true);

        assertTrue(swapCore.isAuthorized(user1, user2));

        vm.prank(user1);
        swapCore.setAuthorization(user2, false);

        assertFalse(swapCore.isAuthorized(user1, user2));
    }
}
