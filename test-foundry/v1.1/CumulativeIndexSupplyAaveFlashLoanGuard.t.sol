// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {CumulativeIndexSupplyAave} from "../../contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexSupplyAave.sol";

contract MockAavePoolWithPremium {
    uint128 public premiumToProtocol;
    bool public premiumGetterReverts;

    constructor(uint128 _premiumToProtocol) {
        premiumToProtocol = _premiumToProtocol;
    }

    function setPremiumToProtocol(uint128 _premiumToProtocol) external {
        premiumToProtocol = _premiumToProtocol;
    }

    function setPremiumGetterReverts(bool _reverts) external {
        premiumGetterReverts = _reverts;
    }

    function getReserveNormalizedIncome(address) external pure returns (uint256) {
        return 1e27;
    }

    function FLASHLOAN_PREMIUM_TO_PROTOCOL() external view returns (uint128) {
        require(!premiumGetterReverts, "getter removed");
        return premiumToProtocol;
    }
}

/// @notice On Aave V3, the LP share of the flash loan premium is cumulated directly into the
///         liquidity index in the flash loan tx, so any pool with FLASHLOAN_PREMIUM_TO_PROTOCOL
///         below 100% lets a flash loan instantaneously move getReserveNormalizedIncome. The
///         supply adapter's constructor must refuse such pools, and — because the pool proxy is
///         governance-upgradeable — getCumulativeIndex must recheck the premium routing on every
///         read and fail closed (0, false) if it drifts from the owner-set expectation.
contract CumulativeIndexSupplyAaveFlashLoanGuardTest is Test {
    uint128 internal constant FULL_PREMIUM = 100_00;

    address internal asset = makeAddr("asset");
    MockAavePoolWithPremium internal pool;
    CumulativeIndexSupplyAave internal adapter;

    event ExpectedFlashloanPremiumToProtocolSet(uint128 previousValue, uint128 newValue);

    function setUp() public {
        pool = new MockAavePoolWithPremium(FULL_PREMIUM);
        adapter = new CumulativeIndexSupplyAave(address(pool), asset, "aave-s");
    }

    // ============ Constructor guard ============

    function test_constructorAcceptsFullPremiumToProtocol() public view {
        (uint256 index, bool isValid) = adapter.getCumulativeIndex();
        assertEq(index, 1e27, "index passthrough");
        assertTrue(isValid, "healthy read");
        assertEq(adapter.expectedFlashloanPremiumToProtocol(), FULL_PREMIUM, "expected premium initialized");
        assertEq(adapter.owner(), address(this), "deployer owns the adapter");
    }

    function test_constructorRevertsWhenPremiumSharedWithLps(uint128 premium) public {
        premium = uint128(bound(premium, 0, FULL_PREMIUM - 1));
        address badPool = address(new MockAavePoolWithPremium(premium));
        vm.expectRevert(bytes("Flash premium not 100% treasury"));
        new CumulativeIndexSupplyAave(badPool, asset, "aave-s");
    }

    function test_constructorRevertsWhenGetterMissing() public {
        // A pool without the getter (e.g. a non-Aave address) must fail closed.
        address badPool = address(new MockPoolWithoutPremiumGetter());
        vm.expectRevert();
        new CumulativeIndexSupplyAave(badPool, asset, "aave-s");
    }

    // ============ Per-read guard (upgradeable pool proxy) ============

    function test_getCumulativeIndexFailsClosedWhenPremiumDriftsAfterDeploy(uint128 premium) public {
        premium = uint128(bound(premium, 0, FULL_PREMIUM - 1));
        pool.setPremiumToProtocol(premium);
        (uint256 index, bool isValid) = adapter.getCumulativeIndex();
        assertEq(index, 0, "no index on premium drift");
        assertFalse(isValid, "invalid on premium drift");
    }

    function test_getCumulativeIndexFailsClosedWhenGetterRevertsAfterDeploy() public {
        // An upgraded implementation that drops the getter must fail closed, not revert.
        pool.setPremiumGetterReverts(true);
        (uint256 index, bool isValid) = adapter.getCumulativeIndex();
        assertEq(index, 0, "no index without premium getter");
        assertFalse(isValid, "invalid without premium getter");
    }

    function test_getCumulativeIndexRecoversWhenPremiumRestored() public {
        pool.setPremiumToProtocol(FULL_PREMIUM - 1);
        (, bool isValid) = adapter.getCumulativeIndex();
        assertFalse(isValid, "invalid while drifted");

        pool.setPremiumToProtocol(FULL_PREMIUM);
        uint256 index;
        (index, isValid) = adapter.getCumulativeIndex();
        assertEq(index, 1e27, "index passthrough after recovery");
        assertTrue(isValid, "valid once premium routing is restored");
    }

    // ============ Owner-set expectation ============

    function test_ownerCanSetExpectedPremiumToMatchUpgradedPool(uint128 premium) public {
        premium = uint128(bound(premium, 0, FULL_PREMIUM - 1));
        pool.setPremiumToProtocol(premium);
        (, bool isValid) = adapter.getCumulativeIndex();
        assertFalse(isValid, "fails closed before owner review");

        vm.expectEmit(true, true, true, true, address(adapter));
        emit ExpectedFlashloanPremiumToProtocolSet(FULL_PREMIUM, premium);
        adapter.setExpectedFlashloanPremiumToProtocol(premium);
        assertEq(adapter.expectedFlashloanPremiumToProtocol(), premium, "expectation updated");

        uint256 index;
        (index, isValid) = adapter.getCumulativeIndex();
        assertEq(index, 1e27, "index passthrough after owner review");
        assertTrue(isValid, "valid once expectation matches pool");
    }

    function test_getCumulativeIndexFailsClosedWhenPoolDriftsFromUpdatedExpectation() public {
        pool.setPremiumToProtocol(90_00);
        adapter.setExpectedFlashloanPremiumToProtocol(90_00);
        (, bool isValid) = adapter.getCumulativeIndex();
        assertTrue(isValid, "valid at reviewed expectation");

        pool.setPremiumToProtocol(80_00);
        (uint256 index, bool validAfterDrift) = adapter.getCumulativeIndex();
        assertEq(index, 0, "no index on renewed drift");
        assertFalse(validAfterDrift, "invalid on renewed drift");
    }

    function test_setExpectedPremiumRevertsForNonOwner() public {
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        adapter.setExpectedFlashloanPremiumToProtocol(90_00);
    }

    function test_setExpectedPremiumRevertsAboveFullBasis(uint128 premium) public {
        premium = uint128(bound(premium, FULL_PREMIUM + 1, type(uint128).max));
        vm.expectRevert(bytes("Premium exceeds 100% basis"));
        adapter.setExpectedFlashloanPremiumToProtocol(premium);
    }
}

contract MockPoolWithoutPremiumGetter {
    function getReserveNormalizedIncome(address) external pure returns (uint256) {
        return 1e27;
    }
}
