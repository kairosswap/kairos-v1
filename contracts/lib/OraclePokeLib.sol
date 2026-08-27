// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import { IPokeable } from "../interfaces/External.sol";
import { RateIndexLib } from "./RateIndexLib.sol";

/**
 * @title OraclePokeLib
 * @notice Owns the entire "poke" feature: detection (ERC-165 IPokeable probe), the
 *         best-effort per-block-deduplicated poke, and the per-market orchestration.
 *
 *         The per-oracle storage (`pokeable[]`, `lastPokes[]`) lives in the
 *         `RateIndexLib.RateIndex` struct; this library only writes to those two
 *         mappings via the storage pointer it is given. The `IPokeable` interface
 *         itself lives in `interfaces/External.sol` with the other oracle ABIs.
 *
 * @dev Internal-only library — inlines into whoever uses it. SwapCore reaches it via
 *      two thin public shims on the existing `Utils` library so SwapCore still
 *      DELEGATECALLs into deployed code (no new linked library, no deploy change).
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

    // ============ Per-oracle primitives ============

    /// @notice Caches whether an oracle supports the permissionless `poke()` keeper hook.
    /// @dev Monotonic-true: once cached as pokeable, stays pokeable. The mapping is
    ///      GLOBAL per oracle address (shared across markets), so a transient ERC-165
    ///      hiccup during a later market creation must not downgrade the cache and
    ///      disable pokes for existing markets sharing the oracle.
    ///      Bounded-gas (`ERC165_GAS_LIMIT`) assembly staticcall that copies at most
    ///      32 bytes of returndata (no quadratic memory expansion) and accepts only
    ///      a canonical `1`. Anything else — `0`, `0x07`, short or empty response,
    ///      OOG within the cap, revert, EOA — is treated as not pokeable. Never reverts.
    function registerPokeable(RateIndexLib.RateIndex storage index, address oracle) internal {
        if (oracle == address(0)) return;
        if (index.pokeable[oracle]) return;
        bytes memory data = abi.encodeCall(IERC165.supportsInterface, (type(IPokeable).interfaceId));
        bool isPokeable;
        assembly ("memory-safe") {
            let ok := staticcall(ERC165_GAS_LIMIT, oracle, add(data, 0x20), mload(data), 0x00, 0x20)
            if and(ok, eq(returndatasize(), 0x20)) {
                isPokeable := eq(mload(0x00), 1)
            }
        }
        if (isPokeable) index.pokeable[oracle] = true;
    }

    /// @notice Best-effort poke of an oracle that advertised `IPokeable` at registration.
    /// @dev Rate-limited by `minSpacingSec` (live from `Admin`, default 3600s, ≥60s floor).
    ///      Forwarded gas is capped at `POKE_GAS_LIMIT` via a low-level assembly call
    ///      that does NOT copy returndata — keeps the caller insulated from the
    ///      callee's gas/memory behavior. `lastPokes[oracle]` is advanced before the
    ///      call and rolled back on failure so a transient OOG / `TooEarly` doesn't
    ///      poison the window for the next caller. The `last == block.timestamp`
    ///      short-circuit is the in-flight reentrancy guard (covers `minSpacingSec
    ///      == 0` even though the Admin floor currently makes that unreachable).
    function poke(RateIndexLib.RateIndex storage index, address oracle, uint32 minSpacingSec) internal {
        if (!index.pokeable[oracle]) return;
        uint256 last = index.lastPokes[oracle];
        if (last == block.timestamp) return; // reentrancy guard + per-timestamp dedup
        if (last != 0 && block.timestamp - last < uint256(minSpacingSec)) return;
        index.lastPokes[oracle] = block.timestamp;
        bytes memory data = abi.encodeCall(IPokeable.poke, ());
        bool ok;
        assembly ("memory-safe") {
            ok := call(POKE_GAS_LIMIT, oracle, 0, add(data, 0x20), mload(data), 0, 0)
        }
        if (!ok) index.lastPokes[oracle] = last; // roll back on failure → next caller can retry
    }

    // ============ Per-market orchestration ============

    /// @notice Caches pokeability for all three of a market's oracle slots.
    /// @dev `risk` may be `address(0)` — `registerPokeable` no-ops on it.
    ///      Duplicate slots are naturally deduped by `registerPokeable`'s
    ///      monotonic-true short-circuit (no need for explicit slot dedup here).
    function registerMarketPokeable(
        RateIndexLib.RateIndex storage index,
        address ref,
        address base,
        address risk
    ) internal {
        registerPokeable(index, ref);
        registerPokeable(index, base);
        registerPokeable(index, risk);
    }

    /// @notice Best-effort poke of all three of a market's oracle slots.
    /// @dev Pokeable slots are refreshed (subject to the time-based `minSpacingSec`
    ///      rate limit); non-pokeable slots and `address(0)` are skipped. Reverting
    ///      pokes are swallowed and never break the caller.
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
    ) internal {
        poke(index, ref, minSpacingSec);
        if (base != ref) poke(index, base, minSpacingSec);
        if (risk != ref && risk != base) poke(index, risk, minSpacingSec);
    }
}
