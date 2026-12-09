// SPDX-License-Identifier: LicenseRef-Proprietary
pragma solidity 0.8.34;

import "../base/BaseTest.sol";
import "../handlers/AdapterAllocationHandler.sol";
import "../../contracts/v1.1/adapters/KairosMarketAdapter.sol";
import "../mocks/v1.1/MockVaultV2.sol";

/// @title MarketAdapterAllocationMirrorInvariant
/// @notice The safety property behind `KairosMarketAdapter._reportAllocation`'s dust anchor, pinned
///         as an invariant rather than argued. VaultV2.deallocateInternal refuses every deallocate
///         while `caps[id].allocation == 0`, so an adapter whose mirror reaches zero with LP shares
///         still held can neither burn them nor sweep tokens off itself — and a curator who has
///         wound the absolute cap to zero cannot lift the mirror with a fresh allocate either. The
///         anchor exists to make that state unreachable.
///
///         Unreachability currently rests on a structural argument: LP shares have exactly two write
///         sites (SwapCore.supplyCollateral's mint, gated on `_isSenderAuthorized(onBehalfOf)`, and
///         VirtualShareLib.withdraw's burn), the adapter authorizes no operator, so no one can mint
///         shares into it and every share-count change the adapter can experience passes through
///         allocate or deallocate — both of which report. That argument is invisible to the compiler
///         and to MarketAdapterDustZeroMirror, which pins the anchor's behaviour on two scripted
///         paths but would not notice a NEW path that moved shares without reporting. This suite
///         would: it asserts the resulting biconditional after every step of a random sequence over
///         all of them.
///
///         Both halves of `_reportAllocation` are covered, but they need different kinds of
///         assertion. The dust anchor is a safety property and falls out of the state invariants.
///         The zero-mirror no-op is a LIVENESS one — its failure mode is a deallocate the vault
///         refuses, which leaves no state behind for a state invariant to catch — so it is pinned
///         instead by `invariant_theSweepChannelNeverCloses`, on the handler's record of whether any
///         legal sweep was turned away.
///
///         The pool is staged below par before the fuzzer starts, because that is the regime where a
///         held position can revalue to zero at all (a one-share residual is worth zero units only
///         for a share price in (0.5, 1)). Two deterministic tests guard the campaign against going
///         quietly vacuous: `test_theHandlerReachesTheAnchoredState` pins that the anchored state is
///         reachable through these actions at all, and `test_everyHandlerActionExecutes` that each
///         action still reaches the protocol rather than reverting into the handler's catch.
contract MarketAdapterAllocationMirrorInvariant is BaseTest {
    MockVaultV2 internal vault;
    KairosMarketAdapter internal adapter;
    AdapterAllocationHandler internal handler;

    address internal vaultOwner = makeAddr("mirrorInvariantVaultOwner");
    address internal allocator = makeAddr("mirrorInvariantAllocator");
    address internal forcer = makeAddr("mirrorInvariantForcer");

    uint256 internal constant ALLOC = 1_000e6;
    uint256 internal constant VAULT_FUNDING = 50_000_000e6;
    // Locks ~10% of a 5M pool at 5%/1d/0.95x; the buyer wins the full backing, leaving the pool
    // below par — see MarketAdapterDustZeroMirror, which stages the same loss.
    uint256 internal constant NOTIONAL = 3_500_000_000e6;

    function setUp() public override {
        super.setUp();
        _supplyCollateral(lp1, fixedMarketId, 5_000_000e6);

        vault = new MockVaultV2(vaultOwner, address(token));
        adapter = new KairosMarketAdapter(address(vault), address(swapCore), address(token), fixedMarketId);
        vm.startPrank(vaultOwner);
        vault.setCurator(vaultOwner);
        vault.setIsAllocator(allocator, true);
        vault.setTrackAllocations(true); // models caps[id].allocation and the ZeroAllocation guard
        vault.addAdapter(address(adapter));
        vm.stopPrank();

        token.mint(address(vault), VAULT_FUNDING);
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(fixedMarketId, uint256(0)), ALLOC);

        _driveThePoolBelowPar();

        handler = new AdapterAllocationHandler(swapCore, vault, adapter, token, fixedMarketId, allocator, forcer);

        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = AdapterAllocationHandler.handler_allocate.selector;
        selectors[1] = AdapterAllocationHandler.handler_deallocatePartial.selector;
        selectors[2] = AdapterAllocationHandler.handler_deallocateToDust.selector;
        selectors[3] = AdapterAllocationHandler.handler_deallocateFull.selector;
        selectors[4] = AdapterAllocationHandler.handler_forcePartial.selector;
        selectors[5] = AdapterAllocationHandler.handler_sweep.selector;
        selectors[6] = AdapterAllocationHandler.handler_donate.selector;
        selectors[7] = AdapterAllocationHandler.handler_advance.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
        targetContract(address(handler));
    }

    // ── Invariants ────────────────────────────────────────────────────

    /// The adapter's own record and the vault's mirror are one number reported through one channel.
    /// If they can drift, every other statement about the mirror is about the wrong variable — and
    /// the zero-mirror no-op, which reports NOTHING and leaves the vault's copy untouched, is
    /// exactly the kind of change that could silently break the tie.
    function invariant_mirrorTracksTheAdapter() external view {
        assertEq(
            vault.allocation(adapter.adapterId()),
            adapter.lastReportedAllocation(),
            "INVARIANT VIOLATED: vault mirror and adapter record disagree"
        );
    }

    /// The property the dust anchor buys, in both directions.
    ///
    /// Forward (shares held ⇒ mirror nonzero) is the liveness half: while the adapter holds any LP
    /// exposure the reporting channel must stay open, or the position is stranded behind
    /// ZeroAllocation. This is what the anchor enforces, by reporting 1 base unit rather than 0
    /// whenever a held position revalues to zero.
    ///
    /// Reverse (mirror zero ⇒ nothing held) is what makes the zero-mirror no-op safe: it suppresses
    /// the report entirely at a zero mirror, which is only sound when there is genuinely no exposure
    /// left to keep in sync. If a path ever reached a zero mirror while holding shares, the no-op
    /// would start silently desyncing the mirror instead of covering a dead position.
    function invariant_zeroMirrorIffNoSharesHeld() external view {
        bool holdsShares = swapCore.getLpShares(fixedMarketId, address(adapter)) > 0;
        bool zeroMirror = adapter.lastReportedAllocation() == 0;
        assertEq(
            zeroMirror,
            !holdsShares,
            holdsShares
                ? "INVARIANT VIOLATED: mirror at zero while LP shares are held (deallocate is bricked)"
                : "INVARIANT VIOLATED: mirror nonzero with no LP shares held (stale allocation)"
        );
    }

    /// The no-op half of the fix, as the liveness property it actually is. The two invariants above
    /// are safety properties — they constrain the state the mirror is left in, and a deallocate the
    /// vault REFUSES leaves no state at all, so neither would notice the recovery channel slamming
    /// shut. This does: an allocator sweep is legal from every state reachable here (anchored mirror
    /// while a position is held, empty-ids report when nothing is), so any revert is the
    /// ZeroAllocation brick that the zero-mirror no-op exists to keep open.
    function invariant_theSweepChannelNeverCloses() external view {
        assertEq(
            handler.ghost_sweepReverts(),
            0,
            "INVARIANT VIOLATED: an allocator sweep was refused; the recovery channel closed"
        );
    }

    // ── Deterministic controls ────────────────────────────────────────
    //
    // Non-vacuity is pinned here rather than in an `afterInvariant` hook, which looks like the
    // natural home for it but is the wrong one: that hook runs once per RUN, and the runs Foundry
    // replays from its persisted-failure cache (and generates while shrinking) are minimal ones —
    // often a single call. A coverage assertion there fires on every one of them, masking the real
    // violation behind a spurious "vacuous run" and interfering with shrinking. The same hazard
    // applies to per-action coverage even on healthy runs: any one action is absent from a given
    // sequence with probability (7/8)^depth, which over 256 runs is a coin-flip-frequency flake.
    // Deterministic tests have neither problem.

    /// The invariants above are only worth their runtime if the handler can actually drive the
    /// adapter into the state the anchor exists for. Walk allocate/largest-partial pairs until a
    /// completed action leaves shares that value to zero units, and assert the mirror is anchored at
    /// 1 there rather than at the 0 that would brick it. Whether any single fuzz run reaches this
    /// depends on the residual's rounding, so the guarantee is pinned here rather than asserted per
    /// run in `afterInvariant`.
    function test_theHandlerReachesTheAnchoredState() public {
        for (uint256 i = 0; i < 24 && handler.ghost_anchoredObservations() == 0; i++) {
            handler.handler_advance(1);
            handler.handler_allocate(1e6 + i * 7919);
            handler.handler_advance(1);
            handler.handler_deallocateToDust();
        }

        assertGt(handler.ghost_anchoredObservations(), 0, "the handler never reached a zero-valued residual");
        assertGt(swapCore.getLpShares(fixedMarketId, address(adapter)), 0, "positive control: shares still held");
        assertEq(adapter.realAssets(), 0, "positive control: the residual values to zero units");
        assertEq(adapter.lastReportedAllocation(), 1, "anchored at one base unit, not bricked at zero");
        assertEq(vault.allocation(adapter.adapterId()), 1, "the vault mirror is anchored in lockstep");
    }

    /// Every handler action must actually reach the protocol. If one starts reverting for a reason
    /// the handler swallows — a changed encoding, a new guard, a renamed entry point — the fuzz
    /// campaign above keeps passing while silently covering less, which is the characteristic way an
    /// invariant suite rots. Drive each action once, in an order where all of them are legal, and
    /// require the success counter to move.
    function test_everyHandlerActionExecutes() public {
        handler.handler_advance(1);
        handler.handler_allocate(50_000e6);
        assertEq(handler.callCounts("allocate"), 1, "allocate never executed");

        handler.handler_advance(1);
        handler.handler_deallocatePartial(1_000e6);
        assertEq(handler.callCounts("deallocatePartial"), 1, "partial deallocate never executed");

        handler.handler_advance(1);
        handler.handler_forcePartial(1_000e6);
        assertEq(handler.callCounts("forcePartial"), 1, "forced partial never executed");

        handler.handler_donate(500e6);
        handler.handler_sweep();
        assertEq(handler.callCounts("sweep"), 1, "sweep never executed");
        assertEq(handler.ghost_sweepReverts(), 0, "the sweep channel was refused");

        handler.handler_advance(1);
        handler.handler_deallocateToDust();
        assertEq(handler.callCounts("deallocateToDust"), 1, "largest-partial deallocate never executed");

        handler.handler_advance(1);
        handler.handler_deallocateFull();
        assertEq(handler.callCounts("deallocateFull"), 1, "full deallocate never executed");
        assertEq(swapCore.getLpShares(fixedMarketId, address(adapter)), 0, "the position is closed out");
        assertEq(adapter.lastReportedAllocation(), 0, "and the mirror released with the last share");
    }

    // ── Staging ───────────────────────────────────────────────────────

    /// @dev A single large swap the buyer wins outright, settled, leaving the pool below par with no
    ///      open swaps — so the fuzzer's time advances cannot trip the expired-unsettled LP freeze
    ///      (E415) and the share price stays put across the run.
    function _driveThePoolBelowPar() internal {
        bytes32 swapId = _buySwap(buyer1, fixedMarketId, NOTIONAL);
        referenceRateOracle.setValue(DEFAULT_REF_RATE * 30);
        _advanceTime(DEFAULT_SWAP_TERM + 1);
        swapCore.updateMarketRateIndex(fixedMarketId);
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = swapId;
        swapCore.makePayment(ids);
        vm.roll(vm.getBlockNumber() + 1);

        uint256 price = swapCore.getPoolBurnPrice(fixedMarketId);
        assertLt(price, 1e18, "staging: pool must be below par");
        assertGt(price, 0.5e18, "staging: a one-share residual values to zero only above half par");
    }
}
