// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapterFactory.sol";
import "../../contracts/v1.1/adapters/KairosBuyerAdapterFactory.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import "../mocks/v1.1/MockVaultV2Factory.sol";

/**
 * @title AdapterFactoryPaginationTest
 * @notice I-25: the `adapters` array is unbounded and permissionlessly growable
 *         (permissionless createMarket + attacker-controlled IVaultV2 vaults), so
 *         discovery must not depend on the unbounded getAllAdapters(). These tests
 *         pin down the paginated getter semantics on BOTH factories:
 *         full page, partial last page, offset beyond end, zero limit, and
 *         overflow-safe clamping for huge limits.
 */
contract AdapterFactoryPaginationTest is BaseTest {
    MockVaultV2Factory public vaultFactory;
    KairosMarketAdapterFactory public lpFactory;
    KairosBuyerAdapterFactory public buyerFactory;

    address public vaultOwner;

    // 5 adapters per factory, in creation order
    address[] internal lpAdapters;
    address[] internal buyerAdapters;

    uint256 internal constant N = 5;

    function setUp() public override {
        super.setUp();

        vaultOwner = makeAddr("vaultOwner");
        vaultFactory = new MockVaultV2Factory();
        lpFactory = new KairosMarketAdapterFactory(address(swapCore));
        buyerFactory = new KairosBuyerAdapterFactory(address(swapCore));

        // 3 vaults x 2 markets gives 6 unique (vault, marketId) slots; use 5.
        MockVaultV2[3] memory vaults;
        for (uint256 i = 0; i < 3; i++) {
            address vaultAddr = vaultFactory.createVaultV2(
                vaultOwner,
                address(token),
                keccak256(abi.encode("pagination-vault", i))
            );
            vaults[i] = MockVaultV2(vaultAddr);
            vm.prank(vaultOwner);
            vaults[i].setCurator(vaultOwner);
        }

        bytes32[2] memory marketIds = [fixedMarketId, floatingMarketId];
        for (uint256 i = 0; i < N; i++) {
            MockVaultV2 vault = vaults[i / 2];
            bytes32 marketId = marketIds[i % 2];

            vm.prank(vaultOwner);
            lpAdapters.push(lpFactory.createAdapter(address(vault), address(token), marketId));

            vm.prank(vaultOwner);
            buyerFactory.createAdapter(address(vault), address(token), 50, marketId);
            buyerAdapters.push(buyerFactory.getAdapter(address(vault), marketId));
        }
    }

    // ============ Generic assertions run against both factories ============

    /// @dev Calls getAdapters(offset, limit) on either factory via low-level call so a
    ///      single helper covers both contracts.
    function _getAdapters(
        address factory,
        uint256 offset,
        uint256 limit
    ) internal view returns (address[] memory page, uint256 total) {
        (bool ok, bytes memory ret) = factory.staticcall(
            abi.encodeWithSignature("getAdapters(uint256,uint256)", offset, limit)
        );
        require(ok, "getAdapters staticcall failed");
        (page, total) = abi.decode(ret, (address[], uint256));
    }

    function _checkPagination(address factory, address[] storage expected) internal view {
        // Full page: everything in creation order, total reported
        (address[] memory page, uint256 total) = _getAdapters(factory, 0, N);
        assertEq(total, N, "total");
        assertEq(page.length, N, "full page length");
        for (uint256 i = 0; i < N; i++) {
            assertEq(page[i], expected[i], "full page order");
        }

        // Middle page
        (page, total) = _getAdapters(factory, 1, 2);
        assertEq(total, N);
        assertEq(page.length, 2, "middle page length");
        assertEq(page[0], expected[1]);
        assertEq(page[1], expected[2]);

        // Partial last page: limit overruns the end and is clamped
        (page, total) = _getAdapters(factory, 3, 10);
        assertEq(total, N);
        assertEq(page.length, 2, "partial last page length");
        assertEq(page[0], expected[3]);
        assertEq(page[1], expected[4]);

        // Offset exactly at end: empty page, no revert
        (page, total) = _getAdapters(factory, N, 1);
        assertEq(total, N);
        assertEq(page.length, 0, "offset at end");

        // Offset far beyond end: empty page, no revert
        (page, total) = _getAdapters(factory, 1_000_000, 10);
        assertEq(total, N);
        assertEq(page.length, 0, "offset beyond end");

        // Zero limit: empty page (limit is a literal maximum, as in Views.viewAllMarkets)
        (page, total) = _getAdapters(factory, 0, 0);
        assertEq(total, N);
        assertEq(page.length, 0, "zero limit");

        // Huge limit with nonzero offset must clamp, not overflow-revert
        (page, total) = _getAdapters(factory, 2, type(uint256).max);
        assertEq(total, N);
        assertEq(page.length, N - 2, "huge limit clamped");
        assertEq(page[0], expected[2]);
        assertEq(page[N - 3], expected[N - 1]);
    }

    // ============ KairosMarketAdapterFactory ============

    function test_lpFactory_pagination() public view {
        _checkPagination(address(lpFactory), lpAdapters);
    }

    function test_lpFactory_paginationMatchesGetAllAdapters() public view {
        address[] memory all = lpFactory.getAllAdapters();
        assertEq(all.length, lpFactory.adapterCount());
        (address[] memory page, uint256 total) = _getAdapters(address(lpFactory), 0, all.length);
        assertEq(total, all.length);
        for (uint256 i = 0; i < all.length; i++) {
            assertEq(page[i], all[i], "page mirrors getAllAdapters");
        }
    }

    // ============ KairosBuyerAdapterFactory ============

    function test_buyerFactory_pagination() public view {
        _checkPagination(address(buyerFactory), buyerAdapters);
    }

    function test_buyerFactory_paginationMatchesGetAllAdapters() public view {
        address[] memory all = buyerFactory.getAllAdapters();
        assertEq(all.length, buyerFactory.adapterCount());
        (address[] memory page, uint256 total) = _getAdapters(address(buyerFactory), 0, all.length);
        assertEq(total, all.length);
        for (uint256 i = 0; i < all.length; i++) {
            assertEq(page[i], all[i], "page mirrors getAllAdapters");
        }
    }

    // ============ Empty factory ============

    function test_pagination_emptyFactory() public {
        KairosMarketAdapterFactory freshLp = new KairosMarketAdapterFactory(address(swapCore));
        (address[] memory page, uint256 total) = _getAdapters(address(freshLp), 0, 10);
        assertEq(total, 0);
        assertEq(page.length, 0);

        KairosBuyerAdapterFactory freshBuyer = new KairosBuyerAdapterFactory(address(swapCore));
        (page, total) = _getAdapters(address(freshBuyer), 0, 10);
        assertEq(total, 0);
        assertEq(page.length, 0);
    }
}
