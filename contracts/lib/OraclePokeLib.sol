// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { RateIndexLib } from "./RateIndexLib.sol";

/**
 * @title OraclePokeLib
 * @notice Owns the entire "poke" feature: detection (a live ERC-165 IPokeable probe, once
 *         per spacing window), the best-effort per-block-deduplicated poke, the shared-ring
 *         due check that keeps it from attempting pokes the ring would reject, and the
 *         per-market orchestration.
 *
 *         The only per-oracle storage this library touches is `RateIndex.lastPokes[]`: the
 *         last timestamp an oracle was considered (probed, and poked if it advertised
 *         `IPokeable`). Nothing about an oracle's capabilities is cached — the probe is
 *         answered live by the oracle, so an upgradable wrapper is a pure passthrough and a
 *         downstream swap in either direction is honoured within one window. (`RateIndex.pokeable`
 *         is a retired cache kept for storage layout; never read or written.) The `IPokeable`
 *         interface itself lives in `interfaces/External.sol` with the other oracle ABIs.
 *
 * @dev Externally linked library. The per-market orchestrator is `public`, so
 *      `Utils` (which SwapCore already DELEGATECALLs) DELEGATECALLs into this library's
 *      deployed code instead of inlining it — the ring-schedule probes (`ringDue`) pushed
 *      the inlined copy past `Utils`'s EIP-170 headroom (24,602 / 24,576 bytes; linked,
 *      `Utils` measures 24,525). The per-oracle primitives stay `internal` and inline
 *      into the orchestrators, so the poke path is one extra DELEGATECALL, nothing else.
 *      Deployed by `deploy/swapcore/02d_deploy_oracle_poke_lib.ts` and linked in
 *      `03_deploy_utils.ts`; Foundry links it automatically.
 */
library OraclePokeLib {
    /// @notice Hard gas cap forwarded to `oracle.poke()`. Ensures the surrounding
    ///         call (`rateIndex.update` in `updateMarketRateIndex`) has gas to
    ///         complete even if a poke runs long — `try/catch` alone is not enough
    ///         because EIP-150 leaves only 1/64 of gasleft to the caller after a
    ///         forwarded call. Comfortably exceeds the cost of legitimate pokes
    ///         (~50–200k for `IndexBaseRateV1`).
    uint256 internal constant POKE_GAS_LIMIT = 500_000;

    /// @notice Gas cap for the ERC-165 `supportsInterface` probe — matches the
    ///         ERC-165 spec recommendation. Bounds the probe so a misbehaving or
    ///         non-compliant oracle cannot exhaust the caller's gas in
    ///         `createMarket` / `updateMarketRateIndex`.
    uint256 internal constant ERC165_GAS_LIMIT = 30_000;

    /// @notice Gas cap for each of the three ring-schedule probes (`baseRateRing`,
    ///         `lastAdvanceTimestamp`, `minSpacingSec`) — one immutable or storage read
    ///         each, at most one wrapper hop. Bounds a misbehaving oracle the same way
    ///         `ERC165_GAS_LIMIT` does.
    uint256 internal constant RING_PROBE_GAS_LIMIT = 30_000;

    /// @dev Selectors / interface id for every external probe this library makes. Kept as
    ///      4-byte values and written right-aligned (`mstore(0x00, sel)`, calldata at
    ///      0x1c..0x20) so each use is a PUSH4, not the PUSH32 the optimizer folds a
    ///      left-aligned word into. `IERC165.supportsInterface(bytes4)`, `IPokeable.poke()` (whose selector is
    ///      also the single-function `IPokeable` interface id), and the three views every
    ///      deployed base-rate ring stack already exposes (`ISharedRingBaseRate.baseRateRing()`
    ///      on the wrapper / raw twin / ring; `lastAdvanceTimestamp()` and `minSpacingSec()`
    ///      on `IndexBaseRateV1` and `MorphoBaseRateV1`), plus the one revert `poke` inspects:
    ///      `BaseUpgradableOracleWrapper.DownstreamNotPokeable()`, the wrapper's explicit
    ///      "nothing to poke". Raw words so every call runs from
    ///      scratch space without an `abi.encodeCall` allocation — `Utils`, which inlines
    ///      this library, sits at the EIP-170 limit. Pinned to the ABI by
    ///      `PokeOnRateIndexUpdate.t.sol`.
    uint256 internal constant SEL_SUPPORTS_INTERFACE = 0x01ffc9a7;
    uint256 internal constant SEL_POKE = 0x18178358;
    uint256 internal constant SEL_BASE_RATE_RING = 0xc080b390;
    uint256 internal constant SEL_LAST_ADVANCE_TIMESTAMP = 0xc3b32cf5;
    uint256 internal constant SEL_MIN_SPACING_SEC = 0x14dbdbda;
    uint256 internal constant SEL_DOWNSTREAM_NOT_POKEABLE = 0x5d557bbc;

    // ============ Per-oracle primitives ============

    /// @notice Whether an oracle currently advertises the permissionless `poke()` keeper hook.
    /// @dev Bounded-gas (`ERC165_GAS_LIMIT`) assembly staticcall of
    ///      `supportsInterface(type(IPokeable).interfaceId)` that copies at most 32 bytes of
    ///      returndata (no quadratic memory expansion) and accepts only a canonical `1`.
    ///      Anything else — `0`, `0x07`, short or empty response, OOG within the cap, revert,
    ///      EOA — reads as not pokeable. Never reverts. Answered live: `poke` asks at most
    ///      once per spacing window (and only once the oracle's ring, if any, is due), so a
    ///      non-pokeable oracle costs one probe per `minSpacingSec`.
    function supportsPoke(address oracle) internal view returns (bool isPokeable) {
        assembly ("memory-safe") {
            // The bytes4 argument left-aligned at 0x20..0x40 (zero the word, then drop the
            // 4-byte id in at 0x20 via a store at 0x04 — a PUSH4, not a PUSH32), then the
            // selector right-aligned at 0x1c..0x20. Calldata is 0x1c..0x40.
            mstore(0x20, 0)
            mstore(0x04, SEL_POKE)
            mstore(0x00, SEL_SUPPORTS_INTERFACE)
            pop(staticcall(ERC165_GAS_LIMIT, oracle, 0x1c, 0x24, 0x00, 0x20))
            isPokeable := and(eq(returndatasize(), 0x20), eq(mload(0x00), 1))
        }
    }

    /// @notice Best-effort poke of an oracle — only attempted when the oracle currently
    ///         advertises `IPokeable` AND its ring is due.
    /// @dev Three gates, cheapest first:
    ///        1. Protocol rate limit: `minSpacingSec` (live from `Admin`, default 3600s,
    ///           ≥60s floor) since THIS oracle address was last considered. One SLOAD; every
    ///           in-window call stops here.
    ///        2. Ring schedule (`ringDue`): the oracle's shared base-rate ring, resolved via
    ///           `baseRateRing()` (frozen on the wrappers, `parent` on a raw twin, self on
    ///           the ring), is only poked once `lastAdvanceTimestamp + minSpacingSec` has
    ///           passed — the exact condition under which its `poke()` advances instead of
    ///           reverting `TooEarly`. Both wrappers of a pair resolve to ONE ring, so the
    ///           fixed and floating sides stay aligned on the ring's own clock instead of
    ///           two drifting protocol-side timers. An oracle without a ring (mocks, legacy
    ///           and non-ring families) is "unknown" and is attempted. A ring that is not
    ///           yet due is NOT stamped, so it is re-checked next call and poked as soon as
    ///           it is due. Deliberately uncached: `RateIndex` sits mid-layout in SwapCore
    ///           storage, so no field may be added to it on an implementation upgrade.
    ///        3. Capability (`supportsPoke`): a live ERC-165 probe, asked only once the ring
    ///           is due so a not-yet-due ring never pays for it. An oracle that answers no is
    ///           stamped and skipped, so it is asked again only when the window reopens —
    ///           there is no cache to go stale, and a wrapper whose downstream changes is
    ///           seen as-is within one window. Unlike a failed poke, a "no" is never rolled
    ///           back: the probe is a 30k-capped staticcall that the surrounding frame (stamp
    ///           SSTORE + `rateIndex.update`) always out-costs, so it cannot be starved
    ///           without the whole call reverting.
    ///      Forwarded gas is capped at `POKE_GAS_LIMIT` via a low-level assembly call
    ///      that copies at most the 4-byte revert selector back — keeps the caller
    ///      insulated from the callee's gas/memory behavior. `lastPokes[oracle]` is
    ///      advanced before the call and rolled back on failure so a transient OOG /
    ///      `TooEarly` doesn't poison the window for the next caller. The one revert
    ///      that keeps the window is the wrapper's exact `DownstreamNotPokeable()`: a
    ///      legacy wrapper that advertises `IPokeable` unconditionally over a non-pokeable
    ///      downstream has nothing to poke, and rolling back would repeat the same failing
    ///      round trip on every call. Treated as a completed no-op it is re-attempted once
    ///      per `minSpacingSec`. The `last == block.timestamp` short-circuit is the
    ///      in-flight reentrancy guard (covers `minSpacingSec == 0` even though the Admin
    ///      floor currently makes that unreachable).
    function poke(RateIndexLib.RateIndex storage index, address oracle, uint32 minSpacingSec) internal {
        if (oracle == address(0)) return; // empty premium slot
        uint256 last = index.lastPokes[oracle];
        if (last == block.timestamp) return; // reentrancy guard + per-timestamp dedup
        if (last != 0 && block.timestamp - last < uint256(minSpacingSec)) return;
        if (!ringDue(oracle)) return; // the ring would only revert TooEarly — don't pay for it
        if (!supportsPoke(oracle)) {
            index.lastPokes[oracle] = block.timestamp; // not pokeable: ask again next window
            return;
        }
        index.lastPokes[oracle] = block.timestamp;
        bool keep;
        assembly ("memory-safe") {
            mstore(0x00, SEL_POKE)
            keep := call(POKE_GAS_LIMIT, oracle, 0, 0x1c, 0x04, 0, 0)
            // Exactly `DownstreamNotPokeable()` (4 bytes, nothing else) is a completed no-op.
            if iszero(keep) {
                if eq(returndatasize(), 0x04) {
                    returndatacopy(0x00, 0, 0x04)
                    keep := eq(shr(224, mload(0x00)), SEL_DOWNSTREAM_NOT_POKEABLE)
                }
            }
        }
        if (!keep) index.lastPokes[oracle] = last; // roll back on failure → next caller can retry
    }

    /// @notice Whether `oracle`'s shared base-rate ring would accept an advancing poke now.
    /// @dev Resolves `baseRateRing()` on the oracle, then reads the ring's
    ///      `lastAdvanceTimestamp()` and `minSpacingSec()` — three bounded-gas staticcalls
    ///      over scratch space, each accepting only a single 32-byte word (see
    ///      `supportsPoke` for why: bounded gas, no returndata copy beyond 32 bytes,
    ///      never reverts). Any probe that reverts, runs out of its gas cap, or answers
    ///      with the wrong length makes the schedule "unknown", and unknown returns TRUE:
    ///      the poke is attempted and, if it fails, rolled back exactly as before this
    ///      check existed. Implausible answers degrade the same way without extra checks:
    ///      a zero or garbage ring word is an address whose probes fail (the EVM keeps the
    ///      low 160 bits), and an advance in the future underflows `now - last` to a value
    ///      no spacing exceeds, so both read as due. The check therefore only ever removes
    ///      pokes that would have reverted; it can never starve an oracle the old logic
    ///      would have poked.
    function ringDue(address oracle) internal view returns (bool due) {
        assembly ("memory-safe") {
            due := 1 // unknown → attempt, as before
            // Each probe: selector right-aligned in scratch, call with calldata 0x1c..0x20,
            // answer at 0x00..0x20. The call and the `returndatasize()` check are separate
            // statements on purpose: Yul evaluates call arguments right to left, so the size
            // check inside the call expression would run BEFORE the call. A reverted probe
            // that happens to carry 32 bytes reads like an answer — harmless, since any
            // value an oracle can inject that way it can equally return.
            mstore(0x00, SEL_BASE_RATE_RING)
            pop(staticcall(RING_PROBE_GAS_LIMIT, oracle, 0x1c, 0x04, 0x00, 0x20))
            if eq(returndatasize(), 0x20) {
                let ring := mload(0x00)
                mstore(0x00, SEL_LAST_ADVANCE_TIMESTAMP)
                pop(staticcall(RING_PROBE_GAS_LIMIT, ring, 0x1c, 0x04, 0x00, 0x20))
                if eq(returndatasize(), 0x20) {
                    let last := mload(0x00)
                    mstore(0x00, SEL_MIN_SPACING_SEC)
                    pop(staticcall(RING_PROBE_GAS_LIMIT, ring, 0x1c, 0x04, 0x00, 0x20))
                    if eq(returndatasize(), 0x20) { due := iszero(lt(sub(timestamp(), last), mload(0x00))) }
                }
            }
        }
    }

    // ============ Per-market orchestration ============

    /// @notice Best-effort poke of all three of a market's oracle slots.
    /// @dev Pokeable slots are refreshed (subject to the time-based `minSpacingSec`
    ///      rate limit and the shared ring's own schedule, see `ringDue`); non-pokeable
    ///      slots are probed once per window and skipped, `address(0)` is skipped outright.
    ///      Reverting pokes are swallowed and never break the caller.
    ///
    ///      Slot-level dedup collapses duplicates: if the same oracle address
    ///      appears in multiple slots, only the first call hits `poke`. Without
    ///      this, the `poke`-level rate limit would still serialize the duplicates
    ///      via `lastPokes`, but we'd waste an extra SLOAD per duplicate slot.
    function pokeMarketOracles(
        RateIndexLib.RateIndex storage index,
        address ref,
        address base,
        address risk,
        uint32 minSpacingSec
    ) public {
        poke(index, ref, minSpacingSec);
        if (base != ref) poke(index, base, minSpacingSec);
        if (risk != ref && risk != base) poke(index, risk, minSpacingSec);
    }
}
