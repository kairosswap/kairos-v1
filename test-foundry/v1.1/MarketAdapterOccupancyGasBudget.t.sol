// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "../base/OccupancyBookBase.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../mocks/v1.1/MockVaultV2.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { console } from "forge-std/console.sol";

/// @notice CI GAS GATE for the VAULT paths: KairosMarketAdapter reached through MockVaultV2's
///         allocate, deallocate (allocator) and forceDeallocate (permissionless), on the same
///         E729-ceiling books MaxOccupancyGasBudget gates the direct LP paths on. The mock accrues
///         interest where the real VaultV2 does (allocate, deposits/withdrawals, and the penalty
///         withdraw inside forceDeallocate), and an accrual reads every adapter's realAssets() —
///         the exact netted walk, ~7.2M cold at the ceiling — once per transaction.
///
///         The adapter used to stack up to eight occupied-book valuations on one withdrawal (the
///         forced-exit guards, the held-value marks, the burn itself and the NAV report), so a
///         vault exit out-of-gassed at the EIP-7825 cap long before the core withdrawal did: at 20
///         sub-buckets for forceDeallocate, and at the 63-sub-bucket ceiling even for the
///         allocator, whose deallocate is the only way to recover the position. Both now ride
///         SwapCore.withdrawCollateralWithValuation — one valuation for the price, the guards and
///         the post-withdraw value — and this suite keeps it that way:
///           - the allocator's deallocate (no accrual in the real vault either) MUST fit the cap on
///             every book this suite builds (calm, max-dispersion, single-mark, fold-attempt, and
///             mass-cap and mixed-fold at MAX_LEVERAGE, at 1x and on the 2x single-mark book), the vault's two
///             extra call frames included (each keeps 1/64 of what it forwards, EIP-150);
///           - forceDeallocate at the ceiling is measured up to its refusal, and the refusal is
///             pinned as E421: on the MAX_LEVERAGE books a buyer-side cap binds (the oldest
///             cohorts have accrued past their caps), and on the low-leverage books the clamp
///             envelope proves the accrued mark above the fair one. So the forced path costs the
///             fold alone and reverts with data a depositor can read — never an empty out-of-gas —
///             and the penalty withdraw's accrual never runs. If the guard stopped refusing, the
///             exit would complete and pay the fold plus the accrual walk, which does NOT fit the
///             cap at the ceiling; the pin makes that a red run, not a silently narrower hatch. A
///             completing forced exit is proven only at FORCED_EXIT_FIT_WINDOWS (on smaller netted fills E422 refuses at
///             a zero penalty — the netting-margin spread, 11-40 ppm of the price, times the co-LP
///             share exceeds the 1 ppm floor — and a penalty covering it lets the exit complete);
///           - the vault's deallocate costs the core withdrawal plus vault/adapter overhead, never
///             a second scan;
///           - allocate is the accrual walk + the supply's own fold; the adapter reports the
///             position off that fold rather than walking the book a third time. It does NOT fit
///             the cap at the ceiling (16.4-18.3M); it fits at 54 sub-buckets. Its ceiling
///             requirement is pinned at ALLOCATE_CEILING_BUDGET and its liveness asserted at
///             ALLOCATE_FIT_WINDOWS.
///         Every number is for ONE adapter on the vault: the accrual walk repeats per Kairos
///         adapter (see the adapter's header), so a second busy market lowers every fit point.
///         Like the parent gate, the cap-bearing numbers only mean anything under --isolate (warm
///         runs read ~25% low); CI runs this suite in the same isolated step.
contract MarketAdapterOccupancyGasBudget is OccupancyBookBase {
    uint256 internal constant VAULT_ALLOCATION = 1_000_000e6;
    /// @dev Vault + adapter overhead on top of the core withdrawal: call frames, the adapter's
    ///      decode/transfer/event, the vault's allocation bookkeeping and the token pull. A second
    ///      book scan costs millions at the ceiling, so this alarm catches one long before the cap.
    uint256 internal constant VAULT_OVERHEAD_BUDGET = 400_000;
    /// @dev vault.allocate at the 63-sub-bucket ceiling: accrual walk (cold) + supply fold.
    ///      Isolated: calm 16.88M, max-dispersion 16.49M, single-mark 17.28M, mass-cap 17.28M,
    ///      fold-attempt 16.42M, mass-cap 1x 17.92M, single-mark mass-cap 2x 18.17M, mixed fold
    ///      17.43M / 1x 18.11M / single-mark 2x 18.31M — over the cap once the vault's call frames
    ///      keep their 1/64; a regression alarm on the requirement, not a liveness proof.
    uint256 internal constant ALLOCATE_CEILING_BUDGET = 18_400_000;
    /// @dev The largest fill (windows + 1 active windows × 9 bands) at which vault.allocate fits
    ///      the cap on the calm and max-dispersion books: 5 → 54 sub-buckets; 6 (the ceiling) does
    ///      not.
    uint256 internal constant ALLOCATE_FIT_WINDOWS = 5;
    /// @dev The largest calm fill at which a forced exit can complete: 4 → 45 sub-buckets
    ///      (isolated 12.51M, fold + accrual walk). One fill larger a buyer-side cap binds, so E421
    ///      refuses before the accrual and there is no completing exit to measure.
    uint256 internal constant FORCED_EXIT_FIT_WINDOWS = 4;
    /// @dev Gas the withdrawal's own oracle refresh can spend before the fold, reserved out of the
    ///      cap because this book's oracles are non-pokeable mocks and the gate would otherwise
    ///      claim a fit it never measured. `SwapCore._withdraw` pokes a non-idle pool through
    ///      `updateMarketRateIndex`, which is the entry path's refresh (dev #1184) and always fires
    ///      at this occupancy — `lockedCollateral != 0` on any filled book.
    ///
    ///      Calibrated to real oracles, not to `OraclePokeLib.POKE_GAS_LIMIT`. Measured isolated: a
    ///      real `IndexBaseRateV1` poke costs 72.4k marginal, and at most two of a market's three
    ///      slots are pokeable in production — the base slot's ring always, the reference slot only
    ///      on a stateful cumulative adapter (Morpho blend; Compound borrow or supply, whose Comet
    ///      checkpoint measured 78.4k isolated on a Base fork, the same on mainnet; Fluid borrow,
    ///      whose Liquidity-layer checkpoint measured 49.0k isolated on a mainnet fork, beside a
    ///      68.3k capped-ring poke), the premium oracle never. 250k is ~1.65x the Compound pair
    ///      with room for a heavier ring. `FluidOraclesMainnetFork.t.sol` holds the Fluid pair to it.
    ///
    ///      NOT the forwarded worst case: an oracle that burns its whole 500k allotment costs ~500k
    ///      per slot (~1.5M for three), which no book here survives. That case needs a slot holding
    ///      a deliberately gas-griefing oracle, and all three are governance-set behind timelocks —
    ///      a governance failure, not an adversary this gate prices. Pokes are best-effort and
    ///      bounded by design; the cost of being wrong here is a refused exit that a cheap,
    ///      permissionless `updateMarketRateIndex` clears for the rest of the spacing window.
    uint256 internal constant POKE_RESERVE = 250_000;

    address internal vaultOwner = makeAddr("vaultOwner");
    address internal allocator = makeAddr("allocator");
    address internal rando = makeAddr("rando");
    MockVaultV2 internal vault;
    KairosMarketAdapter internal adapter;

    /// @dev The vault joins the pool right after seeding, so its shares sit under the whole fill and
    ///      its profit-vest window has long expired by the time the book is measured.
    function _afterSeed() internal override {
        vault = new MockVaultV2(vaultOwner, address(token));
        adapter = new KairosMarketAdapter(address(vault), address(swapCore), address(token), mkt);
        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vault.setTrackAllocations(true);
        vault.addAdapter(address(adapter));
        vm.stopPrank();
        token.mint(address(vault), VAULT_ALLOCATION);
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(mkt, uint256(0)), VAULT_ALLOCATION);
    }

    function _withdrawData() internal view returns (bytes memory) {
        return abi.encode(uint8(0), mkt, uint256(0), false);
    }

    /// @dev Half the position at the burn price: a partial exit (the only shape forceDeallocate
    ///      admits) that stays clear of every last-LP branch.
    function _halfPosition() internal view returns (uint256) {
        return Math.mulDiv(swapCore.getLpShares(mkt, address(adapter)), swapCore.getPoolBurnPrice(mkt), WAD) / 2;
    }

    struct VaultGas {
        uint256 direct; // the co-LP's own withdrawCollateral on the same book (the parent gate's number)
        uint256 deallocate;
        uint256 forceDeallocate; // consumed whether it completed or was refused
        bool forced; // forceDeallocate completed
        bytes4 refusal; // the guard code when it did not
        uint256 allocate; // a 1-unit top-up: accrual walk + supply fold (the adapter reports off that fold, no walk)
    }

    function _allocateData() internal view returns (bytes memory) {
        return abi.encode(mkt, uint256(0));
    }

    function _measureVault(uint256 windows, uint256 notional, uint64 leverage)
        internal
        returns (VaultGas memory g)
    {
        uint256 snap = _buildBook(windows, notional, leverage);
        uint256 assets = _halfPosition();
        bytes memory data = _withdrawData();

        uint256 inner = vm.snapshotState();
        token.mint(address(vault), 1e6);
        vm.prank(allocator);
        uint256 gA = gasleft();
        vault.allocate(address(adapter), _allocateData(), 1e6);
        g.allocate = gA - gasleft();
        require(vm.revertToState(inner), "revert");

        inner = vm.snapshotState();
        vm.prank(lp);
        uint256 g0 = gasleft();
        swapCore.withdrawCollateral(mkt, type(uint256).max, lp, lp, 0, 0);
        g.direct = g0 - gasleft();
        require(vm.revertToState(inner), "revert");

        inner = vm.snapshotState();
        vm.prank(allocator);
        g0 = gasleft();
        vault.deallocate(address(adapter), data, assets);
        g.deallocate = g0 - gasleft();
        require(vm.revertToState(inner), "revert");

        vm.prank(rando);
        g0 = gasleft();
        try vault.forceDeallocate(address(adapter), data, assets, rando) {
            g.forced = true;
        } catch (bytes memory reason) {
            g.refusal = bytes4(reason);
        }
        g.forceDeallocate = g0 - gasleft();
        require(vm.revertToState(snap), "revert");
    }

    /// @dev Both vault paths funded with EXACTLY `allowance`. False with EMPTY return data is the
    ///      out-of-gas failure a depositor would hit on-chain; false with data is a refusal.
    function _measureVaultCapped(uint256 windows, uint256 notional, uint64 leverage, uint256 allowance)
        internal
        returns (bool okDeallocate, uint256 deallocateRetLen, bool okForce, uint256 forceRetLen, bytes4 forceSel)
    {
        uint256 snap = _buildBook(windows, notional, leverage);
        uint256 assets = _halfPosition();
        bytes memory data = _withdrawData();
        bytes memory ret;

        uint256 inner = vm.snapshotState();
        vm.prank(allocator);
        (okDeallocate, ret) =
            address(vault).call{ gas: allowance }(abi.encodeCall(MockVaultV2.deallocate, (address(adapter), data, assets)));
        deallocateRetLen = ret.length;
        require(vm.revertToState(inner), "revert");

        vm.prank(rando);
        (okForce, ret) = address(vault).call{ gas: allowance }(
            abi.encodeCall(MockVaultV2.forceDeallocate, (address(adapter), data, assets, rando))
        );
        forceRetLen = ret.length;
        if (forceRetLen >= 4) forceSel = bytes4(ret);
        require(vm.revertToState(snap), "revert");
    }

    function _guardName(bytes4 sel) internal pure returns (string memory) {
        if (sel == Errors.E420.selector) return "E420 (vest cap binding)";
        if (sel == Errors.E421.selector) return "E421 (liquidation gap)";
        if (sel == Errors.E422.selector) return "E422 (value leak)";
        if (sel == Errors.E405.selector) return "E405 (collateral locked)";
        return "unexpected revert";
    }

    function _assertVaultRegime(string memory label, VaultGas memory g) internal {
        console.log(string.concat("== vault paths, 63 sub-buckets, ", label, " =="));
        console.log("  direct withdraw / vault.deallocate / vault.forceDeallocate gas:", g.direct, g.deallocate, g.forceDeallocate);
        if (g.forced) console.log("  forceDeallocate completed");
        else console.log(string.concat("  forceDeallocate refused: ", _guardName(g.refusal)));
        console.log("  vault.allocate gas (accrual walk + supply fold):", g.allocate);
        // Consumption, not the allowance a depositor must fund: the cap itself is gated by the
        // test_hardCapLiveness_* calls at an exact allowance.
        assertLt(g.deallocate, HARD_CAP, string.concat(label, ": allocator deallocate consumption drifted past the cap"));
        assertLt(g.forceDeallocate, HARD_CAP, string.concat(label, ": forceDeallocate consumption drifted past the cap"));
        assertEq(
            g.refusal,
            Errors.E421.selector,
            string.concat(label, ": the ceiling forced-exit number is E421's refusal cost; anything else (a completing exit pays the accrual walk too) needs re-measuring")
        );
        assertLt(
            g.deallocate,
            g.direct + VAULT_OVERHEAD_BUDGET,
            string.concat(label, ": the vault path must be the core withdrawal plus overhead, not a second scan")
        );
        assertLt(g.allocate, ALLOCATE_CEILING_BUDGET, string.concat(label, ": vault.allocate requirement drifted up"));
    }

    /// @dev vault.allocate funded with EXACTLY `allowance` on a `windows`-fill book.
    function _allocateAt(uint256 windows, uint256 notional, uint64 leverage, uint256 allowance)
        internal
        returns (bool ok, uint256 retLen)
    {
        uint256 snap = _buildBook(windows, notional, leverage);
        token.mint(address(vault), 1e6);
        vm.prank(allocator);
        (bool okA, bytes memory ret) =
            address(vault).call{ gas: allowance }(abi.encodeCall(MockVaultV2.allocate, (address(adapter), _allocateData(), 1e6)));
        ok = okA;
        retLen = ret.length;
        require(vm.revertToState(snap), "revert");
    }

    /// (a) CALM: 2x leverage, every narrow bucket nets.
    function test_gas_vaultPaths_calm() public {
        maxSpread = false;
        _assertVaultRegime("calm", _measureVault(6, CALM_NOTIONAL, 2e18));
    }

    /// (b) MAX-DISPERSION: MAX_LEVERAGE, full band-width members, every narrow bucket brackets.
    function test_gas_vaultPaths_maxDispersion() public {
        maxSpread = true;
        VaultGas memory g = _measureVault(6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE));
        maxSpread = false;
        _assertVaultRegime("max-dispersion", g);
    }

    /// (c) SINGLE-MARK: the book-wide binding worst case for the core withdrawal.
    function test_gas_vaultPaths_singleMark() public {
        maxSpread = true;
        singleMark = true;
        VaultGas memory g = _measureVault(6, WORST_NOTIONAL, 2e18);
        maxSpread = false;
        singleMark = false;
        _assertVaultRegime("single-mark", g);
    }

    /// (e) MASS-CAP: whale cohort + band-edge live extreme, the mass cap's clamped enumeration runs.
    function test_gas_vaultPaths_massCap() public {
        massCapBook = true;
        VaultGas memory g = _measureVault(6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE));
        massCapBook = false;
        _assertVaultRegime("mass-cap", g);
    }

    /// (e') MASS-CAP at low leverage: 1x on a low drift (every member short of liquidation, so the
    ///      bracket pays the full per-mark composition) and on the 2x single-mark book — the
    ///      costliest core withdrawals the base builds.
    function test_gas_vaultPaths_massCapLowLeverage() public {
        massCapBook = true;
        driftWad = SINGLEMARK_DRIFT;
        VaultGas memory g = _measureVault(6, WORST_NOTIONAL, 1e18);
        driftWad = 0;
        _assertVaultRegime("mass-cap 1x", g);
        maxSpread = true;
        singleMark = true;
        g = _measureVault(6, WORST_NOTIONAL, 2e18);
        maxSpread = false;
        singleMark = false;
        massCapBook = false;
        _assertVaultRegime("single-mark mass-cap 2x", g);
    }

    /// (f) FOLD-ATTEMPT: three equal members per bucket, so every bracketed bucket reaches the
    ///     fold's cold reads and nothing tightens — the valve must charge the attempts on the vault
    ///     path too.
    function test_gas_vaultPaths_foldAttempts() public {
        threeMemberBook = true;
        maxSpread = true;
        VaultGas memory g = _measureVault(6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE));
        maxSpread = false;
        threeMemberBook = false;
        _assertVaultRegime("fold-attempt", g);
    }

    /// (g) MIXED FOLD: the valve's worst case, 16 empty attempts ahead of 8 applied folds — at
    ///     MAX_LEVERAGE, 1x low drift and on the 2x single-mark book.
    function test_gas_vaultPaths_mixedFold() public {
        mixedFoldBook = true;
        _assertVaultRegime("mixed fold", _measureVault(6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE)));
        driftWad = SINGLEMARK_DRIFT;
        _assertVaultRegime("mixed fold 1x", _measureVault(6, WORST_NOTIONAL, 1e18));
        driftWad = 0;
        maxSpread = true;
        singleMark = true;
        _assertVaultRegime("single-mark mixed fold 2x", _measureVault(6, WORST_NOTIONAL, 2e18));
        maxSpread = false;
        singleMark = false;
        mixedFoldBook = false;
    }

    /// @notice HARD-CAP LIVENESS for the vault path at the exact EIP-7825 allowance, on every
    ///         ceiling book. The allocator's exit must complete; the permissionless one must
    ///         complete or refuse with a reason — an empty-data failure is the out-of-gas the
    ///         finding reported.
    ///
    ///         Funded at the cap MINUS the oracle-poke reserve, because this book's oracles are
    ///         non-pokeable mocks: the withdrawal's own refresh costs only a bounded probe here
    ///         and would cost real poke gas in production. See POKE_RESERVE.
    function test_hardCapLiveness_vaultPathsFitTheCap() public {
        maxSpread = true;
        _assertVaultFitsAt(
            "max-dispersion", 6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE), HARD_CAP - POKE_RESERVE
        );

        threeMemberBook = true;
        _assertVaultFitsAt(
            "fold-attempt", 6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE), HARD_CAP - POKE_RESERVE
        );
        threeMemberBook = false;

        singleMark = true;
        _assertVaultFitsAt("single-mark", 6, WORST_NOTIONAL, 2e18, HARD_CAP - POKE_RESERVE);
        singleMark = false;
        maxSpread = false;

        massCapBook = true;
        _assertVaultFitsAt("mass-cap", 6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE), HARD_CAP - POKE_RESERVE);
        driftWad = SINGLEMARK_DRIFT;
        _assertVaultFitsAt("mass-cap 1x", 6, WORST_NOTIONAL, 1e18, HARD_CAP - POKE_RESERVE);
        driftWad = 0;
        maxSpread = true;
        singleMark = true;
        _assertVaultFitsAt("single-mark mass-cap 2x", 6, WORST_NOTIONAL, 2e18, HARD_CAP - POKE_RESERVE);
        singleMark = false;
        maxSpread = false;
        massCapBook = false;

        _assertVaultFitsAt("calm", 6, CALM_NOTIONAL, 2e18, HARD_CAP - POKE_RESERVE);
    }

    /// @notice The same liveness on the mixed-fold books (split out: one test cannot build every
    ///         book inside forge's block gas limit).
    function test_hardCapLiveness_vaultPathsFitTheCap_mixedFold() public {
        mixedFoldBook = true;
        _assertVaultFitsAt("mixed fold", 6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE), HARD_CAP - POKE_RESERVE);
        driftWad = SINGLEMARK_DRIFT;
        _assertVaultFitsAt("mixed fold 1x", 6, WORST_NOTIONAL, 1e18, HARD_CAP - POKE_RESERVE);
        driftWad = 0;
        maxSpread = true;
        singleMark = true;
        _assertVaultFitsAt("single-mark mixed fold 2x", 6, WORST_NOTIONAL, 2e18, HARD_CAP - POKE_RESERVE);
        maxSpread = false;
        singleMark = false;
        mixedFoldBook = false;
    }

    /// @notice HARD-CAP LIVENESS for vault.allocate: it fits at ALLOCATE_FIT_WINDOWS on the calm,
    ///         max-dispersion and single-mark mixed-fold books (the last is the costliest allocate
    ///         at that fill, isolated ~16.0M) and is reported (out of gas) one fill larger and at
    ///         the ceiling, so the occupancy an allocator can still top up at cannot drift unnoticed.
    function test_hardCapLiveness_allocateFitsTheCapBelowTheCeiling() public {
        maxSpread = false;
        (bool ok, uint256 len) = _allocateAt(ALLOCATE_FIT_WINDOWS, CALM_NOTIONAL, 2e18, HARD_CAP);
        assertTrue(ok, "calm: vault.allocate must fit the cap at ALLOCATE_FIT_WINDOWS");
        (ok, len) = _allocateAt(ALLOCATE_FIT_WINDOWS + 1, CALM_NOTIONAL, 2e18, HARD_CAP);
        console.log("calm", ok ? "  allocate fits the cap one fill above ALLOCATE_FIT_WINDOWS" : "  allocate OVER the cap one fill above ALLOCATE_FIT_WINDOWS");
        if (!ok) assertEq(len, 0, "calm: a capped allocate fails by out-of-gas, not a revert reason");
        (ok, len) = _allocateAt(6, CALM_NOTIONAL, 2e18, HARD_CAP);
        console.log("calm", ok ? "  allocate fits the cap at the ceiling" : "  allocate OVER the cap at the ceiling");

        maxSpread = true;
        (ok, len) = _allocateAt(ALLOCATE_FIT_WINDOWS, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE), HARD_CAP);
        assertTrue(ok, "max-dispersion: vault.allocate must fit the cap at ALLOCATE_FIT_WINDOWS");
        (ok, len) = _allocateAt(6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE), HARD_CAP);
        console.log("max-dispersion", ok ? "  allocate fits the cap at the ceiling" : "  allocate OVER the cap at the ceiling");

        mixedFoldBook = true;
        singleMark = true;
        (ok, len) = _allocateAt(ALLOCATE_FIT_WINDOWS, WORST_NOTIONAL, 2e18, HARD_CAP);
        assertTrue(ok, "single-mark mixed fold: vault.allocate must fit the cap at ALLOCATE_FIT_WINDOWS");
        singleMark = false;
        mixedFoldBook = false;
        maxSpread = false;
    }

    /// @notice HARD-CAP LIVENESS for a forced exit that COMPLETES: the fold plus the accrual walk
    ///         its penalty withdraw runs. With the maximum penalty the leak guard admits the netting
    ///         margin, so on the calm book with the gap guard out of the way the exit goes through:
    ///         it must fit the cap at FORCED_EXIT_FIT_WINDOWS (the withdrawal's fold plus the
    ///         accrual walk: isolated 12.51M at 45 sub-buckets) and is reported one fill larger.
    function test_hardCapLiveness_completingForcedExitFitsTheCapBelowTheCeiling() public {
        maxSpread = false;
        (bool ok, uint256 len, bool open) = _completingForcedExitAt(FORCED_EXIT_FIT_WINDOWS, HARD_CAP);
        assertTrue(open, "calm: the completing exit needs no cap binding at FORCED_EXIT_FIT_WINDOWS");
        assertTrue(ok, "calm: a completing forceDeallocate must fit the cap at FORCED_EXIT_FIT_WINDOWS");
        (ok, len, open) = _completingForcedExitAt(FORCED_EXIT_FIT_WINDOWS + 1, HARD_CAP);
        if (!open) {
            console.log("calm   one fill above FORCED_EXIT_FIT_WINDOWS a buyer-side cap binds: E421 refuses before the accrual");
        } else {
            console.log("calm", ok ? "  completing forceDeallocate fits the cap one fill above FORCED_EXIT_FIT_WINDOWS" : "  completing forceDeallocate OVER the cap one fill above FORCED_EXIT_FIT_WINDOWS");
            if (!ok) assertEq(len, 0, "calm: a capped completing forceDeallocate fails by out-of-gas, not a revert reason");
        }
    }

    /// @dev A forced exit funded with EXACTLY `allowance` on a calm `windows`-fill book, set up to
    ///      complete: the projection at zero collapses the fair leg onto the accrued leg (no E421
    ///      gap), the forcer holds vault shares for the penalty, and the penalty is VaultV2's 2% cap.
    ///      `open` is false where a buyer-side cap binds (E421 refuses, nothing to measure); when
    ///      open, reverts with a reason are asserted away — the outcome is complete or out-of-gas.
    function _completingForcedExitAt(uint256 windows, uint256 allowance)
        internal
        returns (bool ok, uint256 retLen, bool open)
    {
        uint256 snap = _buildBook(windows, CALM_NOTIONAL, 2e18);
        fixedO.setValue(0);
        open = !swapCore.anyBucketCapBinds(mkt);
        if (!open) {
            require(vm.revertToState(snap), "revert");
            return (false, 0, false);
        }
        token.mint(rando, VAULT_ALLOCATION);
        vm.startPrank(rando);
        token.approve(address(vault), VAULT_ALLOCATION);
        vault.deposit(VAULT_ALLOCATION, rando);
        vm.stopPrank();
        vm.prank(vaultOwner);
        vault.setForceDeallocatePenalty(address(adapter), 0.02e18);

        uint256 assets = _halfPosition();
        bytes memory data = _withdrawData();
        bool cold = !vault.accruedThisTx(); // its own transaction under --isolate; warm runs share one
        uint256 walks = vault.accrualWalks();
        vm.prank(rando);
        uint256 g0 = gasleft();
        (bool okF, bytes memory ret) = address(vault).call{ gas: allowance }(
            abi.encodeCall(MockVaultV2.forceDeallocate, (address(adapter), data, assets, rando))
        );
        console.log("  completing forceDeallocate gas at sub-buckets:", g0 - gasleft(), (windows + 1) * BANDS);
        ok = okF;
        retLen = ret.length;
        if (!ok) assertEq(retLen, 0, "the forced exit must complete or run out of gas, not refuse");
        else if (cold) assertEq(vault.accrualWalks(), walks + 1, "a completing forced exit walks the adapters through its penalty withdraw");
        require(vm.revertToState(snap), "revert");
    }

    /// @notice The value the withdraw path reports is the fold's reported-mark bound, and the vault's
    ///         allocation mirrors it: at or above the exact mark realAssets() reads, strictly above
    ///         on a bracketed book. An allocate re-marks off the supply's fold on the same bound (not
    ///         the third walk that put allocate over the cap); a sweep re-syncs the mirror to the
    ///         exact mark.
    function test_allocationMirrorsTheFoldBoundUntilASweepResyncs() public {
        maxSpread = true;
        uint256 snap = _buildBook(6, WORST_NOTIONAL, uint64(Utils.MAX_LEVERAGE));
        maxSpread = false;
        bytes32 id = adapter.adapterId();
        assertEq(vault.allocation(id), adapter.lastReportedAllocation(), "vault and adapter agree after allocate");

        uint256 assets = _halfPosition(); // read before the prank: its view call would consume it
        vm.prank(allocator);
        vault.deallocate(address(adapter), _withdrawData(), assets);
        uint256 reported = adapter.lastReportedAllocation();
        uint256 exact = adapter.realAssets();
        assertEq(vault.allocation(id), reported, "vault mirrors the adapter after deallocate");
        assertGe(reported, exact, "the fold's bound never sits below the exact mark");
        assertGt(reported, exact, "bracketed book: the bound sits above the exact mark");

        token.mint(address(vault), 1e6);
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(mkt, uint256(0)), 1e6);
        uint256 afterTopUp = adapter.lastReportedAllocation();
        assertGt(afterTopUp, reported, "the top-up lifts the report");
        assertGe(afterTopUp, adapter.realAssets(), "the supply fold's bound never sits below the exact mark");
        assertEq(vault.allocation(id), afterTopUp, "vault mirrors the re-mark");

        vm.prank(allocator);
        vault.deallocate(address(adapter), abi.encode(uint8(1)), 0);
        assertEq(adapter.lastReportedAllocation(), adapter.realAssets(), "a sweep re-syncs to the exact mark");
        assertEq(vault.allocation(id), adapter.lastReportedAllocation(), "vault mirrors the re-sync");
        require(vm.revertToState(snap), "revert");
    }

    function _assertVaultFitsAt(
        string memory label,
        uint256 windows,
        uint256 notional,
        uint64 leverage,
        uint256 allowance
    ) internal {
        (bool okD, uint256 lenD, bool okF, uint256 lenF, bytes4 selF) =
            _measureVaultCapped(windows, notional, leverage, allowance);
        console.log(label, okD ? "  allocator deallocate fits the allowance" : "  allocator deallocate OVER the allowance", allowance);
        console.log(label, okF ? "  forceDeallocate completed at the allowance" : lenF != 0 ? "  forceDeallocate refused with a reason at the allowance" : "  forceDeallocate OUT OF GAS at the allowance");
        if (!okD) assertEq(lenD, 0, "capped deallocate failed with a revert reason, not out-of-gas");
        assertTrue(okD, string.concat(label, ": allocator deallocate must fit the allowance"));
        assertTrue(
            okF || selF == Errors.E421.selector,
            string.concat(label, ": forceDeallocate must complete or refuse with E421 at the allowance, never out-of-gas")
        );
    }
}
