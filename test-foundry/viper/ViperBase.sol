// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.34;

import { BaseTest } from "../base/BaseTest.sol";
import { console2 } from "forge-std/console2.sol";

/**
 * Sandbox-owned measurement base for Viper PoCs (§P1.1 — the trust boundary).
 *
 * The economic outcome of an exploit is measured by THIS contract from real token
 * balances — not printed by the (model-authored) PoC. A hallucinated PoC can print
 * a fabricated `VIPER_TOKEN_DELTA`, but it cannot fabricate `VIPERBASE_TOKEN_DELTA`:
 * that number is computed here from `token.balanceOf(...)` before/after, so it
 * reflects real chain state. The runner trusts VIPERBASE_* over the self-reported
 * VIPER_* markers.
 *
 * Value-conservation: a genuine extraction drains the protocol, so we also measure
 * SwapCore's balance change. The runner treats "attacker gained but protocol did
 * not lose" as unproven (value came from a cheat like vm.deal, not an exploit).
 *
 * Usage in a PoC:
 *   contract MyPoC is ViperBase {
 *     function test_exploit() public {
 *       _viperStart(attacker);
 *       // ... perform the attack against swapCore ...
 *       _viperEnd();                 // emits the sandbox-measured outcome
 *       assertTrue(true);
 *     }
 *   }
 */
abstract contract ViperBase is BaseTest {
    address private _viperAttacker;
    int256 private _attackerBefore;
    int256 private _protocolBefore;
    bool private _viperArmed;

    /// Snapshot balances before the attack. `attacker` is the address whose net
    /// gain (in the market's collateral `token`) is the exploit's payoff.
    function _viperStart(address attacker) internal {
        _viperAttacker = attacker;
        _attackerBefore = int256(token.balanceOf(attacker));
        _protocolBefore = int256(token.balanceOf(address(swapCore)));
        _viperArmed = true;
    }

    /// Measure and emit the ECONOMIC outcome from sandbox-controlled code. ViperBase
    /// vouches only for value it can measure (attacker gain + protocol drain); it
    /// deliberately does NOT emit an invariant-broken flag, because that would be an
    /// author-supplied boolean, not a measurement — invariant claims must go through
    /// the sandbox's check_invariant path (predicate evaluated by the sandbox).
    function _viperEnd() internal {
        require(_viperArmed, "ViperBase: _viperStart not called");
        int256 gain = int256(token.balanceOf(_viperAttacker)) - _attackerBefore;
        int256 protocolDelta = int256(token.balanceOf(address(swapCore))) - _protocolBefore;
        console2.log("VIPERBASE_TOKEN_DELTA", gain);
        console2.log("VIPERBASE_PROTOCOL_DELTA", protocolDelta);
        console2.log("VIPERBASE_MEASURED", true);
    }
}
