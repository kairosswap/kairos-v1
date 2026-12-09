// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.34;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "../../../contracts/v1.1/interfaces/morpho/IAdapter.sol";
import "../../../contracts/v1.1/interfaces/morpho/IVaultV2.sol";

/**
 * @title MockVaultV2
 * @notice Simplified mock of Morpho Vault V2 for local testing
 * @dev Implements enough functionality to test the vault creation flow
 *      Includes ERC4626-compatible deposit/withdraw functions
 */
contract MockVaultV2 {
    using SafeERC20 for IERC20;

    address public owner;
    address public curator;
    address public asset;
    address public adapterRegistry;
    address public liquidityAdapter;

    mapping(address => bool) public isAllocator;
    mapping(address => bool) public isSentinel;
    mapping(address => bool) public isAdapter;

    // Cap storage (simplified)
    mapping(bytes32 => uint256) public absoluteCaps;
    mapping(bytes32 => uint256) public relativeCaps;

    // ---- Allocation accounting (opt-in; models real Morpho VaultV2) ----
    /// @notice When true, allocate/deallocate apply the adapter's signed `change` to allocation[id]
    ///         and deallocate reverts ZeroAllocation if an id's allocation is already zero — matching
    ///         real Morpho VaultV2.deallocateInternal(). Off by default so existing tests that ignore
    ///         cap accounting are unaffected.
    bool public trackAllocations;

    /// @notice Per-id allocation, kept in sync with each adapter's reported allocation via `change`.
    mapping(bytes32 => uint256) public allocation;

    /// @notice When true (and trackAllocations is on), allocate reverts unless every returned id has
    ///         a nonzero absolute cap at or above its new allocation — real VaultV2.allocateInternal's
    ///         ZeroAbsoluteCap / AbsoluteCapExceeded checks. Off by default.
    bool public enforceAbsoluteCaps;

    // ---- NAV-inclusive share pricing (opt-in; models real Morpho VaultV2 deposit/redeem) ----
    /// @notice When true, totalAssets() = idle vault cash + Σ adapter.realAssets(), so deposits and
    ///         redemptions price against the adapters' mark-to-market NAV — the mechanism the real
    ///         Morpho Vault V2 uses (realAssets()-based accounting). This model recognizes adapter
    ///         value uplift INSTANTLY (no maxRate lag), i.e. it is the MOST favorable case for a
    ///         deposit-side attacker: if extraction fails here it fails a fortiori under maxRate,
    ///         which only delays recognition. Off by default so existing tests are unaffected.
    bool public navInclusive;

    /// @notice Adapters added via addAdapter, enumerated for the NAV-inclusive totalAssets() sum.
    address[] public adaptersList;

    // ---- Interest accrual (always on; models real VaultV2.accrueInterest) ----
    /// @notice The real vault accrues before every allocate, deposit, mint, withdraw and redeem, and
    ///         the accrual reads EVERY adapter's realAssets() — once per transaction (its transient
    ///         `firstTotalAssets` short-circuits later accruals). deallocate does not accrue;
    ///         forceDeallocate does, through its penalty withdraw. The mock keeps no _totalAssets
    ///         (see navInclusive) but runs the same loop, so every vault entry carries the adapters'
    ///         valuation gas and revert surface that production does.
    bool public transient accruedThisTx;
    /// @notice Fidelity counters: accrueInterest() entries, and the adapter loops actually run (one
    ///         per transaction — a non-isolated test is ONE transaction, so it walks once per test).
    uint256 public accrualCalls;
    uint256 public accrualWalks;

    /// @notice Per-adapter forceDeallocate penalty (WAD), taken as a withdraw on `onBehalf`. Zero by
    ///         default; the penalty withdraw still runs, and accrues, as in the real vault.
    mapping(address => uint256) public forceDeallocatePenalty;

    error ZeroAllocation();
    error ZeroAbsoluteCap();
    error AbsoluteCapExceeded();

    // ERC4626 share tracking
    mapping(address => uint256) private _balances;
    uint256 private _totalSupply;

    modifier onlyOwner() {
        require(msg.sender == owner, "Only owner");
        _;
    }

    modifier onlyCurator() {
        require(msg.sender == curator || msg.sender == owner, "Only curator/owner");
        _;
    }

    constructor(address _owner, address _asset) {
        owner = _owner;
        asset = _asset;
    }

    // ============ Owner Functions ============

    function setOwner(address newOwner) external onlyOwner {
        owner = newOwner;
    }

    function setCurator(address newCurator) external onlyOwner {
        curator = newCurator;
    }

    function setIsSentinel(address account, bool _isSentinel) external onlyOwner {
        isSentinel[account] = _isSentinel;
    }

    // ============ Curator Functions ============

    function setIsAllocator(address account, bool _isAllocator) external onlyCurator {
        isAllocator[account] = _isAllocator;
    }

    /// @notice Opt into real-VaultV2-style allocation accounting (off by default).
    function setTrackAllocations(bool enabled) external onlyCurator {
        trackAllocations = enabled;
    }

    /// @notice Opt into real-VaultV2-style absolute-cap checks on allocate (off by default).
    function setEnforceAbsoluteCaps(bool enabled) external onlyCurator {
        enforceAbsoluteCaps = enabled;
    }

    function setAdapterRegistry(address registry) external onlyCurator {
        adapterRegistry = registry;
    }

    function addAdapter(address adapter) external onlyCurator {
        if (!isAdapter[adapter]) adaptersList.push(adapter);
        isAdapter[adapter] = true;
    }

    /// @notice Opt into NAV-inclusive share pricing (off by default). See `navInclusive`.
    function setNavInclusive(bool enabled) external onlyCurator {
        navInclusive = enabled;
    }

    function setForceDeallocatePenalty(address adapter, uint256 penalty) external onlyCurator {
        forceDeallocatePenalty[adapter] = penalty;
    }

    function removeAdapter(address adapter) external onlyCurator {
        if (!isAdapter[adapter]) return;
        isAdapter[adapter] = false;
        // Also drop it from the enumerated list (swap-and-pop) so a later re-add cannot push a
        // duplicate and double-count its realAssets() in the NAV-inclusive totalAssets() sum. Mirrors
        // the real Morpho Vault V2, which removes the adapter from its set.
        uint256 len = adaptersList.length;
        for (uint256 i; i < len; i++) {
            if (adaptersList[i] == adapter) {
                adaptersList[i] = adaptersList[len - 1];
                adaptersList.pop();
                break;
            }
        }
    }

    function setLiquidityAdapterAndData(address adapter, bytes calldata) external onlyCurator {
        liquidityAdapter = adapter;
    }

    function increaseAbsoluteCap(bytes calldata idData, uint256 newAbsoluteCap) external onlyCurator {
        bytes32 id = keccak256(idData);
        absoluteCaps[id] = newAbsoluteCap;
    }

    function decreaseAbsoluteCap(bytes calldata idData, uint256 newAbsoluteCap) external onlyCurator {
        bytes32 id = keccak256(idData);
        absoluteCaps[id] = newAbsoluteCap;
    }

    function increaseRelativeCap(bytes calldata idData, uint256 newRelativeCap) external onlyCurator {
        bytes32 id = keccak256(idData);
        relativeCaps[id] = newRelativeCap;
    }

    function decreaseRelativeCap(bytes calldata idData, uint256 newRelativeCap) external onlyCurator {
        bytes32 id = keccak256(idData);
        relativeCaps[id] = newRelativeCap;
    }

    // ============ Allocator Functions ============

    /// @dev Mirrors real VaultV2.allocateInternal's per-id allocation update, verified verbatim against
    ///      morpho-org/vault-v2 (main branch) src/VaultV2.sol:
    ///          _caps.allocation = (int256(_caps.allocation) + change).toUint256();
    ///      The real fn also checks the absolute/relative caps; the absolute-cap checks are modelled
    ///      behind enforceAbsoluteCaps, the relative caps are omitted (the accrual it runs first is
    ///      modelled in allocate). No-op unless trackAllocations is enabled.
    function _applyAllocateChange(bytes32[] memory ids, int256 change) internal {
        if (!trackAllocations) return;
        for (uint256 i; i < ids.length; i++) {
            int256 next = int256(allocation[ids[i]]) + change;
            require(next >= 0, "allocation underflow"); // models .toUint256() reverting on negative
            allocation[ids[i]] = uint256(next);
            if (enforceAbsoluteCaps) {
                if (absoluteCaps[ids[i]] == 0) revert ZeroAbsoluteCap();
                if (uint256(next) > absoluteCaps[ids[i]]) revert AbsoluteCapExceeded();
            }
        }
    }

    /// @dev Mirrors real VaultV2.deallocateInternal, verified verbatim against
    ///      morpho-org/vault-v2 (main branch) src/VaultV2.sol:
    ///          require(_caps.allocation > 0, ErrorsLib.ZeroAllocation());
    ///          _caps.allocation = (int256(_caps.allocation) + change).toUint256();
    ///      i.e. the zero-allocation guard is checked BEFORE the additive (+change) update. Both
    ///      vault.deallocate and vault.forceDeallocate route through deallocateInternal, so this guard
    ///      governs every deallocate path. The adapter's deallocate() runs first (mutating its own
    ///      tracking), so a ZeroAllocation revert here rolls back that mutation — exactly the production
    ///      failure mode the batch-remove path is designed to avoid. No-op unless trackAllocations is enabled.
    function _applyDeallocateChange(bytes32[] memory ids, int256 change) internal {
        if (!trackAllocations) return;
        for (uint256 i; i < ids.length; i++) {
            if (allocation[ids[i]] == 0) revert ZeroAllocation();
            int256 next = int256(allocation[ids[i]]) + change;
            require(next >= 0, "allocation underflow"); // models .toUint256() reverting on negative
            allocation[ids[i]] = uint256(next);
        }
    }

    /// @notice Mirrors real VaultV2.accrueInterest's adapter loop: one realAssets() read per adapter,
    ///         once per transaction. See `accruedThisTx`.
    function accrueInterest() public {
        accrualCalls++;
        if (accruedThisTx) return;
        accruedThisTx = true;
        accrualWalks++;
        for (uint256 i; i < adaptersList.length; i++) {
            IAdapter(adaptersList[i]).realAssets();
        }
    }

    function allocate(address adapter, bytes calldata data, uint256 assets) external {
        require(isAllocator[msg.sender], "Only allocator");
        require(isAdapter[adapter], "Adapter not added");
        accrueInterest();

        // Push tokens to adapter before calling allocate (matches real VaultV2 behavior)
        IERC20(asset).safeTransfer(adapter, assets);

        // Call adapter's allocate function — tokens are already at the adapter
        // Pass msg.sig so adapters see allocate() selector (matches real VaultV2)
        (bytes32[] memory ids, int256 change) = IAdapter(adapter).allocate(data, assets, msg.sig, msg.sender);
        _applyAllocateChange(ids, change);
    }

    function deallocate(address adapter, bytes calldata data, uint256 assets) external {
        require(isAllocator[msg.sender], "Only allocator");
        require(isAdapter[adapter], "Adapter not added");

        // Call adapter's deallocate function first
        // Pass msg.sig so adapters see deallocate() selector (matches real VaultV2)
        (bytes32[] memory ids, int256 change) = IAdapter(adapter).deallocate(data, assets, msg.sig, msg.sender);
        _applyDeallocateChange(ids, change);

        // Pull tokens from adapter after deallocate (matches real VaultV2 behavior)
        // VaultV2 unconditionally calls safeTransferFrom — for assets=0 this is a no-op
        IERC20(asset).safeTransferFrom(adapter, address(this), assets);
    }

    /**
     * @notice Buy a swap via KairosBuyerAdapter
     * @dev Routes to adapter.allocate() with actionType 1 (ACTION_BUY_SWAP).
     *      Caller provides assetsToSend (collateral + fee + buffer); adapter returns excess.
     * @param adapter The KairosBuyerAdapter address
     * @param marketId The Kairos market ID
     * @param notionalAmount The notional amount for the swap
     * @param assetsToSend Tokens to push to adapter (collateral + fee + buffer)
     */
    function buySwap(address adapter, bytes32 marketId, uint256 notionalAmount, uint256 assetsToSend) external {
        require(isAllocator[msg.sender], "Only allocator");
        require(isAdapter[adapter], "Adapter not added");

        // Encode notional in data (adapter decodes it to call swapCore.buySwap)
        // rateBound=type(int256).max and maxMarkup=0 mean no rate/markup slippage checks.
        // maxTotalIn = type(uint256).max disables the total-in cap.
        bytes memory data = abi.encode(
            uint8(1),
            marketId,
            notionalAmount,
            type(int256).max,
            uint256(0),
            type(uint256).max
        );

        // Push caller-specified amount (adapter returns any excess)
        IERC20(asset).safeTransfer(adapter, assetsToSend);

        // Call adapter's allocate function — adapter returns unused buffer
        // Pass allocate.selector to match real VaultV2 behavior (allocator calls vault.allocate)
        (bytes32[] memory ids, int256 change) = IAdapter(adapter).allocate(data, assetsToSend, IVaultV2.allocate.selector, msg.sender);
        _applyAllocateChange(ids, change);
    }

    /**
     * @notice Settle a swap via KairosBuyerAdapter
     * @dev Routes to adapter.deallocate() with actionType 0 (ACTION_MAKE_PAYMENT)
     * @param adapter The KairosBuyerAdapter address
     * @param swapId The swap ID to settle
     */
    function makePayment(address adapter, bytes32 swapId) external {
        require(isAllocator[msg.sender], "Only allocator");
        require(isAdapter[adapter], "Adapter not added");

        // Encode data with actionType 0 (makePayment) and swapId
        bytes memory data = abi.encode(uint8(0), swapId);

        // Call adapter's deallocate function — adapter pushes settlement proceeds to vault.
        // Pass deallocate.selector to match real VaultV2 behavior (allocator calls vault.deallocate)
        (bytes32[] memory ids, int256 change) = IAdapter(adapter).deallocate(data, 0, IVaultV2.deallocate.selector, msg.sender);
        _applyDeallocateChange(ids, change);

        // VaultV2 unconditionally calls safeTransferFrom — pull of 0 is a no-op
        IERC20(asset).safeTransferFrom(adapter, address(this), 0);
    }

    /**
     * @notice Exit a swap early via KairosBuyerAdapter
     * @dev Routes to adapter.deallocate() with actionType 2 (ACTION_EARLY_EXIT)
     * @param adapter The KairosBuyerAdapter address
     * @param swapId The swap ID to exit
     * @param minExitAmount Minimum buyer payout enforced by SwapCore (0 to skip)
     */
    function exitSwapEarly(address adapter, bytes32 swapId, uint256 minExitAmount) external {
        require(isAllocator[msg.sender], "Only allocator");
        require(isAdapter[adapter], "Adapter not added");

        // Encode data with actionType 2 (earlyExit), swapId, and slippage bound
        bytes memory data = abi.encode(uint8(2), swapId, minExitAmount);

        // Call adapter's deallocate function — adapter pushes settlement proceeds to vault.
        // Pass deallocate.selector to match real VaultV2 behavior (allocator calls vault.deallocate)
        (bytes32[] memory ids, int256 change) = IAdapter(adapter).deallocate(data, 0, IVaultV2.deallocate.selector, msg.sender);
        _applyDeallocateChange(ids, change);

        // VaultV2 unconditionally calls safeTransferFrom — pull of 0 is a no-op
        IERC20(asset).safeTransferFrom(adapter, address(this), 0);
    }

    /// @notice Permissionless force-deallocation: the deallocate, then the penalty taken as a
    ///         withdraw on `onBehalf` (real VaultV2 order). The withdraw runs even at a zero
    ///         penalty, so the forced path always carries one interest accrual after the exit.
    function forceDeallocate(address adapter, bytes calldata data, uint256 assets, address onBehalf) external {
        require(isAdapter[adapter], "Adapter not added");

        // Key difference from deallocate: passes msg.sig (forceDeallocate selector) so adapters
        // can detect and block restricted actions.
        (bytes32[] memory ids, int256 change) = IAdapter(adapter).deallocate(data, assets, msg.sig, msg.sender);
        _applyDeallocateChange(ids, change);

        IERC20(asset).safeTransferFrom(adapter, address(this), assets);

        uint256 penaltyAssets = (assets * forceDeallocatePenalty[adapter] + 1e18 - 1) / 1e18;
        _exit(penaltyAssets, address(this), onBehalf);
    }

    // ============ Liquidity Adapter Simulation ============

    /// @notice Simulates VaultV2's auto-allocate during deposit (enter flow)
    /// @dev In real VaultV2, deposit() → _deposit() → enter() → allocateInternal()
    ///      passes msg.sig = deposit.selector (0x6e553f65) to the adapter.
    ///      We pass this.deposit.selector to reproduce the exact selector the adapter
    ///      would see in production, verifying the NotManualAllocation guard works
    ///      against the real VaultV2 deposit flow.
    function depositWithAutoAllocate(
        address adapter,
        bytes calldata data,
        uint256 assets
    ) external {
        require(isAdapter[adapter], "Adapter not added");
        IERC20(asset).safeTransfer(adapter, assets);
        // Pass deposit.selector — the selector VaultV2 propagates through the liquidity adapter path
        IAdapter(adapter).allocate(data, assets, this.deposit.selector, msg.sender);
    }

    /// @notice Simulates VaultV2's auto-deallocate during withdraw (exit flow)
    /// @dev In real VaultV2, withdraw() → _withdraw() → exit() → deallocateInternal()
    ///      passes msg.sig = withdraw.selector (0xb460af94) to the adapter.
    ///      We pass this.withdraw.selector to reproduce the exact selector the adapter
    ///      would see in production, verifying the NotManualAllocation guard works
    ///      against the real VaultV2 withdraw flow.
    function withdrawWithAutoDeallocate(
        address adapter,
        bytes calldata data,
        uint256 assets
    ) external {
        require(isAdapter[adapter], "Adapter not added");
        // Pass withdraw.selector — the selector VaultV2 propagates through the liquidity adapter path
        IAdapter(adapter).deallocate(data, assets, this.withdraw.selector, msg.sender);
        IERC20(asset).safeTransferFrom(adapter, address(this), assets);
    }

    // ============ View Functions ============

    function totalAssets() public view returns (uint256) {
        uint256 idle = IERC20(asset).balanceOf(address(this));
        if (!navInclusive) return idle;
        // Idle cash + each adapter's mark-to-market position value (realAssets). Mirrors real
        // Morpho VaultV2, where share price is driven by realAssets()-based accounting.
        uint256 nav = idle;
        for (uint256 i; i < adaptersList.length; i++) {
            nav += IAdapter(adaptersList[i]).realAssets();
        }
        return nav;
    }

    // ============ ERC4626 Functions ============

    /**
     * @notice Returns the total supply of shares
     */
    function totalSupply() public view returns (uint256) {
        return _totalSupply;
    }

    /**
     * @notice Returns the share balance of an account
     * @param account The account to query
     */
    function balanceOf(address account) public view returns (uint256) {
        return _balances[account];
    }

    /**
     * @notice Converts shares to assets
     * @param shares The amount of shares to convert
     * @return The equivalent amount of assets
     */
    function convertToAssets(uint256 shares) public view returns (uint256) {
        uint256 supply = _totalSupply;
        if (supply == 0) {
            return shares; // 1:1 ratio when no shares exist
        }
        return (shares * this.totalAssets()) / supply;
    }

    /**
     * @notice Converts assets to shares
     * @param assets The amount of assets to convert
     * @return The equivalent amount of shares
     */
    function convertToShares(uint256 assets) public view returns (uint256) {
        uint256 supply = _totalSupply;
        uint256 totalAss = this.totalAssets();
        if (supply == 0 || totalAss == 0) {
            return assets; // 1:1 ratio when no shares exist
        }
        return (assets * supply) / totalAss;
    }

    /**
     * @notice Returns the maximum amount of assets that can be withdrawn by an owner
     * @param ownerAddr The owner address
     * @return The maximum withdrawable assets
     */
    function maxWithdraw(address ownerAddr) public view returns (uint256) {
        return convertToAssets(_balances[ownerAddr]);
    }

    /**
     * @notice Deposit assets and receive shares
     * @param assets The amount of assets to deposit
     * @param receiver The address to receive the shares
     * @return shares The amount of shares minted
     */
    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        require(assets > 0, "Cannot deposit 0");
        require(receiver != address(0), "Invalid receiver");
        accrueInterest();

        // Calculate shares to mint
        shares = convertToShares(assets);
        require(shares > 0, "Zero shares");

        // Transfer assets from sender to vault
        IERC20(asset).safeTransferFrom(msg.sender, address(this), assets);

        // Mint shares to receiver
        _balances[receiver] += shares;
        _totalSupply += shares;

        return shares;
    }

    /**
     * @notice Withdraw assets by burning shares
     * @param assets The amount of assets to withdraw
     * @param receiver The address to receive the assets
     * @param ownerAddr The address whose shares will be burned
     * @return shares The amount of shares burned
     */
    function withdraw(uint256 assets, address receiver, address ownerAddr) external returns (uint256 shares) {
        require(assets > 0, "Cannot withdraw 0");
        require(receiver != address(0), "Invalid receiver");
        return _exit(assets, receiver, ownerAddr);
    }

    /// @dev The withdraw body, shared with forceDeallocate's penalty: accrues, burns the rounded-up
    ///      share count from `ownerAddr` and pays `receiver`. A zero-asset exit burns and pays nothing
    ///      but still accrues, as the real vault's `withdraw(0, ...)` does.
    function _exit(uint256 assets, address receiver, address ownerAddr) internal returns (uint256 shares) {
        accrueInterest();

        // Calculate shares to burn, rounded up (protect vault from rounding exploits)
        shares = convertToShares(assets);
        uint256 supply = _totalSupply;
        uint256 totalAss = this.totalAssets();
        if (supply > 0 && totalAss > 0) {
            shares = (assets * supply + totalAss - 1) / totalAss;
        }

        require(_balances[ownerAddr] >= shares, "Insufficient shares");

        // Only the owner can burn its shares (simplified: no allowances in the mock)
        require(msg.sender == ownerAddr || shares == 0, "Not authorized");

        _balances[ownerAddr] -= shares;
        _totalSupply -= shares;
        if (assets > 0) IERC20(asset).safeTransfer(receiver, assets);
    }

    /**
     * @notice Redeem shares for assets
     * @param shares The amount of shares to redeem
     * @param receiver The address to receive the assets
     * @param ownerAddr The address whose shares will be burned
     * @return assets The amount of assets received
     */
    function redeem(uint256 shares, address receiver, address ownerAddr) external returns (uint256 assets) {
        require(shares > 0, "Cannot redeem 0");
        require(receiver != address(0), "Invalid receiver");
        require(_balances[ownerAddr] >= shares, "Insufficient shares");

        // Only owner or approved can redeem (simplified: only owner for mock)
        require(msg.sender == ownerAddr, "Not authorized");

        // Calculate assets to receive
        assets = convertToAssets(shares);

        // Burn shares from owner
        _balances[ownerAddr] -= shares;
        _totalSupply -= shares;

        // Transfer assets to receiver
        IERC20(asset).safeTransfer(receiver, assets);

        return assets;
    }
}
