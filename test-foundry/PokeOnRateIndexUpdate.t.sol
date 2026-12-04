// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import "./base/BaseTest.sol";
import "../contracts/lib/RateIndexLib.sol";
import "../contracts/interfaces/Types.sol";
import "./mocks/MockOracle.sol";
import { ICumulativeRateOracle } from "../contracts/interfaces/External.sol";
import { IPokeable } from "../contracts/interfaces/External.sol";
import { OraclePokeLib } from "../contracts/lib/OraclePokeLib.sol";
import { UpgradableTenorRateOracle } from "../contracts/oracles/wrappers/UpgradableTenorRateOracle.sol";
import { UpgradableRateOracle } from "../contracts/oracles/wrappers/UpgradableRateOracle.sol";
import { BaseUpgradableOracleWrapper } from "../contracts/oracles/wrappers/BaseUpgradableOracleWrapper.sol";
import { IndexBaseRateV1, RawIndexBaseRateV1 } from "../contracts/oracles/BaseRateAverageIndex/IndexBaseRateV1.sol";
import { ISharedRingBaseRate } from "../contracts/interfaces/External.sol";
import { IBaseRateMinimum } from "../contracts/oracles/BaseRateAverageIndex/IBaseRateMinimum.sol";
import { MockCumulativeOnlyOracle } from "./mocks/MockCumulativeOnlyOracle.sol";

/// @notice A MockOracle that also advertises IPokeable via ERC-165 and counts pokes.
///         Can be configured to revert on poke() to exercise the best-effort path.
contract MockPokeableOracle is MockOracle, IPokeable {
    uint256 public pokeCount;
    bool public pokeReverts;
    uint256 public pokeCumulativeIndex;
    bool public advertisesPokeable = true;

    function setPokeReverts(bool v) external {
        pokeReverts = v;
    }

    /// @notice When non-zero, poke() advances the reported cumulative index to this
    ///         value — mimics a TWAR-style oracle whose poke refreshes its state.
    function setPokeCumulativeIndex(uint256 v) external {
        pokeCumulativeIndex = v;
    }

    /// @notice Toggles whether `supportsInterface(IPokeable)` returns true. Lets
    ///         tests exercise the live probe in `OraclePokeLib.poke`.
    function setAdvertisesPokeable(bool v) external {
        advertisesPokeable = v;
    }

    function poke() external {
        if (pokeReverts) revert("MockPokeableOracle: poke reverted");
        pokeCount++;
        if (pokeCumulativeIndex != 0) this.setCumulativeIndex(pokeCumulativeIndex);
    }

    function supportsInterface(bytes4 interfaceId) public view override(MockOracle) returns (bool) {
        if (interfaceId == type(IPokeable).interfaceId) return advertisesPokeable;
        return super.supportsInterface(interfaceId);
    }
}

/// @notice Pokeable oracle whose poke() deliberately drains every gas drop allotted
///         to it — used to verify OraclePokeLib's bounded-gas cap holds.
contract MockGasGriefingOracle is MockOracle, IPokeable {
    function poke() external {
        assembly { for { } gt(gas(), 5000) { } { } }
    }

    function supportsInterface(bytes4 interfaceId) public view override(MockOracle) returns (bool) {
        return interfaceId == type(IPokeable).interfaceId || super.supportsInterface(interfaceId);
    }
}

/// @notice Oracle whose `supportsInterface` deliberately drains all allotted gas —
///         used to verify OraclePokeLib's bounded-gas ERC-165 probe holds.
contract MockSupportsInterfaceGriefer is MockOracle, IPokeable {
    function poke() external {}

    function supportsInterface(bytes4) public view override(MockOracle) returns (bool) {
        assembly { for { } gt(gas(), 100) { } { } }
        return true;
    }
}

/// @notice Oracle whose `supportsInterface` returns 32 bytes of a non-canonical bool
///         (anything other than 0 or 1) — used to verify OraclePokeLib's probe doesn't
///         revert on malformed bool encoding (the old `abi.decode(ret, (bool))` path did).
contract MockNonCanonicalBoolOracle {
    function supportsInterface(bytes4) external pure returns (bool) {
        assembly {
            mstore(0x00, 0x7)
            return(0x00, 0x20)
        }
    }
}

/// @notice Pokeable oracle whose poke() reverts with a large returndata payload —
///         used to verify OraclePokeLib's bounded assembly call doesn't copy the
///         payload back into the caller's memory.
contract MockReturndataBombOracle is MockOracle, IPokeable {
    function poke() external pure {
        assembly {
            // ~256KB of "returndata". Memory expansion fits under POKE_GAS_LIMIT.
            // If the caller copies this into Solidity `bytes memory`, the caller
            // pays the same memory-expansion cost and risks OOG.
            revert(0, 0x40000)
        }
    }

    function supportsInterface(bytes4 interfaceId) public view override(MockOracle) returns (bool) {
        return interfaceId == type(IPokeable).interfaceId || super.supportsInterface(interfaceId);
    }
}

/// @notice Pokeable oracle whose poke() does a cheap empty revert. Used to verify
///         that OraclePokeLib does NOT mistake an intentional `revert(0, 0)` (low
///         gas, empty returndata) for an OOG and clear the per-block dedup.
contract MockEmptyRevertOracle is MockOracle, IPokeable {
    function poke() external pure {
        assembly { revert(0, 0) }
    }

    function supportsInterface(bytes4 interfaceId) public view override(MockOracle) returns (bool) {
        return interfaceId == type(IPokeable).interfaceId || super.supportsInterface(interfaceId);
    }
}

/// @notice Pokeable oracle that can be toggled between "OOG in poke" and "succeed".
///         Used to verify that OOG-on-poke does NOT poison the per-block dedup marker.
contract MockOOGPokeOracle is MockOracle, IPokeable {
    bool public shouldOOG = true;
    uint256 public pokeCount;

    function setShouldOOG(bool v) external { shouldOOG = v; }

    function poke() external {
        if (shouldOOG) {
            // Infinite loop in assembly so the bounded call OOGs without an
            // explicit revert; returndata stays empty, which is the signal
            // OraclePokeLib uses to decline marking the block as poked.
            assembly { for { } 1 { } { } }
        }
        pokeCount++;
    }

    function supportsInterface(bytes4 interfaceId) public view override(MockOracle) returns (bool) {
        return interfaceId == type(IPokeable).interfaceId || super.supportsInterface(interfaceId);
    }
}

/// @notice Pokeable oracle that IS its own shared base-rate ring, modelled on the deployed
///         `IndexBaseRateV1` gate: `baseRateRing()` is itself, and `poke()` advances only once
///         `minSpacingSec` has elapsed since `lastAdvanceTimestamp` (else reverts `TooEarly`).
contract MockRingPokeableOracle is MockOracle, IPokeable, ISharedRingBaseRate {
    error TooEarly();

    uint64 public lastAdvanceTimestamp;
    uint256 public minSpacingSec;
    uint256 public pokeCount;

    constructor(uint256 spacing) {
        minSpacingSec = spacing;
        lastAdvanceTimestamp = uint64(block.timestamp);
    }

    function setLastAdvanceTimestamp(uint64 v) external {
        lastAdvanceTimestamp = v;
    }

    function baseRateRing() external view returns (address) {
        return address(this);
    }

    function poke() external {
        if (block.timestamp < uint256(lastAdvanceTimestamp) + minSpacingSec) revert TooEarly();
        lastAdvanceTimestamp = uint64(block.timestamp);
        pokeCount++;
    }

    function supportsInterface(bytes4 interfaceId) public view override(MockOracle) returns (bool) {
        return interfaceId == type(IPokeable).interfaceId || interfaceId == type(ISharedRingBaseRate).interfaceId
            || super.supportsInterface(interfaceId);
    }
}

/// @notice Wrapper-shaped forwarder over a `MockRingPokeableOracle`: resolves `baseRateRing()`
///         to the ring and forwards `poke()` to it — the shape of the deployed
///         `UpgradableTenorRateOracle` (fixed side) and `RawIndexBaseRateV1` (floating side).
contract MockRingForwarder is MockOracle, IPokeable, ISharedRingBaseRate {
    MockRingPokeableOracle public ring;

    constructor(MockRingPokeableOracle _ring) {
        ring = _ring;
    }

    function baseRateRing() external view returns (address) {
        return address(ring);
    }

    function poke() external {
        ring.poke();
    }

    function supportsInterface(bytes4 interfaceId) public view override(MockOracle) returns (bool) {
        return interfaceId == type(IPokeable).interfaceId || interfaceId == type(ISharedRingBaseRate).interfaceId
            || super.supportsInterface(interfaceId);
    }
}

/// @notice Pokeable oracle whose `baseRateRing()` answers with 16 bytes instead of a 32-byte
///         word — OraclePokeLib must read that as "unknown" and still attempt the poke.
contract MockMalformedRingOracle is MockOracle, IPokeable {
    uint256 public pokeCount;

    function poke() external {
        pokeCount++;
    }

    function baseRateRing() external pure returns (address) {
        assembly {
            mstore(0x00, not(0))
            return(0x00, 0x10)
        }
    }

    function supportsInterface(bytes4 interfaceId) public view override(MockOracle) returns (bool) {
        return interfaceId == type(IPokeable).interfaceId || super.supportsInterface(interfaceId);
    }
}

/// @notice Pokeable oracle whose `baseRateRing()` is `address(0)` — "no ring", so the poke is
///         attempted exactly as for a legacy pokeable.
contract MockZeroRingOracle is MockOracle, IPokeable, ISharedRingBaseRate {
    uint256 public pokeCount;

    function poke() external {
        pokeCount++;
    }

    function baseRateRing() external pure returns (address) {
        return address(0);
    }

    function supportsInterface(bytes4 interfaceId) public view override(MockOracle) returns (bool) {
        return interfaceId == type(IPokeable).interfaceId || super.supportsInterface(interfaceId);
    }
}

/// @notice Pokeable oracle whose `baseRateRing()` burns every drop of gas it is given — verifies
///         the ring probe is gas-bounded and that a griefing probe degrades to "unknown" (poke
///         still attempted) rather than stalling or starving the caller.
contract MockRingGrieferOracle is MockOracle, IPokeable {
    uint256 public pokeCount;

    function poke() external {
        pokeCount++;
    }

    function baseRateRing() external pure returns (address) {
        assembly { for { } 1 { } { } }
    }

    function supportsInterface(bytes4 interfaceId) public view override(MockOracle) returns (bool) {
        return interfaceId == type(IPokeable).interfaceId || super.supportsInterface(interfaceId);
    }
}

/// @notice Pokeable oracle whose poke() reverts with a chosen payload: the wrapper's exact
///         `DownstreamNotPokeable()` selector, that selector with a trailing word, or an
///         unrelated 4-byte custom error — pins that only the exact wrapper no-op keeps the
///         cooldown and everything else still rolls it back.
contract MockSelectorRevertOracle is MockOracle, IPokeable {
    error Other();

    enum Mode { NotPokeable, NotPokeableWithPayload, Other }

    Mode public mode;

    function setMode(Mode m) external {
        mode = m;
    }

    function poke() external view {
        if (mode == Mode.NotPokeable) revert BaseUpgradableOracleWrapper.DownstreamNotPokeable();
        if (mode == Mode.NotPokeableWithPayload) {
            bytes memory data =
                abi.encodeWithSelector(BaseUpgradableOracleWrapper.DownstreamNotPokeable.selector, uint256(1));
            assembly { revert(add(data, 0x20), mload(data)) }
        }
        revert Other();
    }

    function supportsInterface(bytes4 interfaceId) public view override(MockOracle) returns (bool) {
        return interfaceId == type(IPokeable).interfaceId || super.supportsInterface(interfaceId);
    }
}

/// @notice Thin harness exposing OraclePokeLib's poke bookkeeping for unit testing.
contract RateIndexPokeHarness {
    using OraclePokeLib for RateIndexLib.RateIndex;

    RateIndexLib.RateIndex internal rateIndex;
    uint32 public minSpacingSec = 3600; // matches SwapCore default

    function setMinSpacingSec(uint32 v) external {
        minSpacingSec = v;
    }

    function poke(address oracle) external {
        rateIndex.poke(oracle, minSpacingSec);
    }

    function supportsPoke(address oracle) external view returns (bool) {
        return OraclePokeLib.supportsPoke(oracle);
    }

    function lastPoke(address oracle) external view returns (uint256) {
        return rateIndex.lastPokes[oracle];
    }

    function ringDue(address oracle) external view returns (bool) {
        return OraclePokeLib.ringDue(oracle);
    }
}

/// @title RateIndexLibPokeTest
/// @notice Unit tests for OraclePokeLib.supportsPoke / poke at the library level.
contract RateIndexLibPokeTest is Test {
    /// @dev setUp warps here. Ring tests compute every later warp from this LITERAL, never
    ///      from `block.timestamp`: the via_ir optimizer treats TIMESTAMP as invariant and
    ///      may rematerialize `block.timestamp + N` (even through a local) after a `vm.warp`,
    ///      so relative warps can land on the wrong time.
    uint256 internal constant T0 = 1000;

    RateIndexPokeHarness internal harness;
    MockPokeableOracle internal pokeable;
    MockOracle internal plain;

    function setUp() public {
        vm.warp(T0);
        harness = new RateIndexPokeHarness();
        pokeable = new MockPokeableOracle();
        plain = new MockOracle();
    }

    // ── detection (live ERC-165 probe) ───────────────────────────────

    function test_supportsPoke_detectsPokeableOracle() public view {
        assertTrue(harness.supportsPoke(address(pokeable)), "IPokeable oracle is pokeable");
    }

    function test_supportsPoke_nonPokeableOracle_false() public view {
        assertFalse(harness.supportsPoke(address(plain)), "plain oracle is not pokeable");
    }

    function test_supportsPoke_nonERC165Contract_false() public {
        // A contract that does not implement supportsInterface — the probe must
        // catch the revert and treat it as not pokeable.
        TestERC20 notAnOracle = new TestERC20("x", "x", 18);
        assertFalse(harness.supportsPoke(address(notAnOracle)), "non-ERC165 contract is not pokeable");
    }

    function test_supportsPoke_zeroAddress_false() public view {
        assertFalse(harness.supportsPoke(address(0)), "address(0) is never pokeable");
    }

    function test_supportsPoke_nonCanonicalBool_treatedAsFalse() public {
        // Oracle returns 0x7 (a non-canonical bool encoding). Two properties:
        //   1. The probe must NOT revert (the original `abi.decode(ret, (bool))`
        //      path would have reverted, propagating the failure to the caller).
        //   2. ERC-165 specifies only `0` or `1`; non-canonical encodings read
        //      as `false` (strict, conservative) — only canonical `1` is treated
        //      as pokeable.
        MockNonCanonicalBoolOracle oracle = new MockNonCanonicalBoolOracle();
        assertFalse(harness.supportsPoke(address(oracle)), "non-canonical bool is treated as not pokeable");
    }

    /// @dev Nothing is cached: an oracle whose advertisement changes is seen as-is the next
    ///      time its window reopens, in either direction.
    function test_poke_advertisementChange_seenNextWindow() public {
        MockPokeableOracle oracle = new MockPokeableOracle();
        harness.poke(address(oracle));
        assertEq(oracle.pokeCount(), 1, "advertised: poked");

        oracle.setAdvertisesPokeable(false);
        vm.warp(T0 + 3600);
        harness.poke(address(oracle));
        assertEq(oracle.pokeCount(), 1, "no longer advertised: skipped");
        assertEq(harness.lastPoke(address(oracle)), T0 + 3600, "skip still consumes the window");

        oracle.setAdvertisesPokeable(true);
        vm.warp(T0 + 7200);
        harness.poke(address(oracle));
        assertEq(oracle.pokeCount(), 2, "advertised again: poked next window");
    }

    /// @dev A non-pokeable oracle costs one ERC-165 probe per spacing window — never one per
    ///      call — because the skip stamps `lastPokes` like an attempt would.
    function test_poke_nonPokeableOracle_probedOncePerWindow() public {
        bytes memory probe = abi.encodeCall(IERC165.supportsInterface, (type(IPokeable).interfaceId));
        vm.expectCall(address(plain), probe, 2);
        vm.expectCall(address(plain), abi.encodeCall(IPokeable.poke, ()), 0);

        harness.poke(address(plain));
        assertEq(harness.lastPoke(address(plain)), T0, "probe consumes the window");
        vm.warp(T0 + 1);
        harness.poke(address(plain));
        vm.warp(T0 + 3599);
        harness.poke(address(plain));
        assertEq(harness.lastPoke(address(plain)), T0, "inside the window: not re-probed");
        vm.warp(T0 + 3600);
        harness.poke(address(plain));
        assertEq(harness.lastPoke(address(plain)), T0 + 3600, "next window: probed once more");
    }

    /// @dev A passthrough wrapper over a non-pokeable downstream answers the probe with no,
    ///      so it is never poked; once its downstream is upgraded to a pokeable oracle the
    ///      hot path picks it up within one window, with no cache to refresh.
    function test_poke_wrapperNonPokeableDownstream_skippedUntilUpgraded() public {
        MockOracle plainBase = new MockOracle();
        plainBase.setValue(0.05e18);
        UpgradableTenorRateOracle wrapper =
            new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(plainBase), address(this));

        assertFalse(harness.supportsPoke(address(wrapper)), "passthrough: non-pokeable downstream, not advertised");

        // Exactly one poke reaches the wrapper over the whole test: the real one at the end.
        vm.expectCall(address(wrapper), abi.encodeCall(IPokeable.poke, ()), 1);

        harness.poke(address(wrapper));
        assertEq(harness.lastPoke(address(wrapper)), T0, "probe consumes the window");
        vm.warp(T0 + 1);
        harness.poke(address(wrapper));
        vm.warp(T0 + 3599);
        harness.poke(address(wrapper));
        assertEq(harness.lastPoke(address(wrapper)), T0, "inside the window: not re-probed");
        vm.warp(T0 + 3600);
        harness.poke(address(wrapper));
        assertEq(harness.lastPoke(address(wrapper)), T0 + 3600, "next window: probed once more");

        // Queue a pokeable downstream; the probe just before activation still says no.
        MockPokeableOracle pokeBase = new MockPokeableOracle();
        pokeBase.setValue(0.05e18);
        wrapper.queueDownstream(address(pokeBase));
        uint256 activation = T0 + 3600 + 3 days + 1;
        vm.warp(activation - 10);
        harness.poke(address(wrapper));
        assertEq(harness.lastPoke(address(wrapper)), activation - 10, "probed just before activation");

        // Activated inside that window: the hot path lags by at most the rest of the window.
        vm.warp(activation);
        wrapper.activateDownstream();
        assertTrue(harness.supportsPoke(address(wrapper)), "passthrough: now advertised");
        harness.poke(address(wrapper));
        assertEq(pokeBase.pokeCount(), 0, "inside the window: new downstream not yet poked");

        // The window elapses and the upgraded downstream is poked, not starved.
        vm.warp(activation - 10 + 3600);
        harness.poke(address(wrapper));
        assertEq(pokeBase.pokeCount(), 1, "next window: upgraded pokeable downstream is poked");
        assertEq(harness.lastPoke(address(wrapper)), activation - 10 + 3600, "real poke records the cooldown");
    }

    function test_poke_failureRollsBackDedup() public {
        // OraclePokeLib.poke advances `lastPokes` BEFORE the bounded call but
        // rolls it back if the call fails. Under-funded or transiently failing
        // pokes get clean retry semantics — next caller in the spacing window
        // can re-attempt.
        MockEmptyRevertOracle base = new MockEmptyRevertOracle();
        uint256 lastBefore = harness.lastPoke(address(base));
        harness.poke(address(base));
        assertEq(
            harness.lastPoke(address(base)),
            lastBefore,
            "failed poke rolls dedup marker back to previous value"
        );
    }

    // ── poke ─────────────────────────────────────────────────────────

    function test_poke_incrementsPokeCount() public {
        harness.poke(address(pokeable));
        assertEq(pokeable.pokeCount(), 1, "poke should reach the oracle");
    }

    function test_poke_dedupsWithinSameBlock() public {
        harness.poke(address(pokeable));
        harness.poke(address(pokeable));
        harness.poke(address(pokeable));
        assertEq(pokeable.pokeCount(), 1, "repeated pokes in one window collapse to one");

        // Advance past the (default 3600s) min-spacing window. vm.roll alone
        // is no longer enough — dedup is time-based.
        vm.warp(block.timestamp + harness.minSpacingSec() + 1);
        harness.poke(address(pokeable));
        assertEq(pokeable.pokeCount(), 2, "a new spacing window allows another poke");
    }

    function test_poke_nonPokeableOracle_noOp() public {
        // Not pokeable — poke must be a silent no-op, not a revert. address(0) is skipped
        // before any probe or stamp.
        harness.poke(address(plain));
        harness.poke(address(0));
        assertEq(harness.lastPoke(address(0)), 0, "address(0) is never stamped");
    }

    function test_poke_revertingOracle_isSwallowed() public {
        pokeable.setPokeReverts(true);
        uint256 lastBefore = harness.lastPoke(address(pokeable));

        // A reverting poke must not bubble up...
        harness.poke(address(pokeable));
        assertEq(pokeable.pokeCount(), 0, "reverting poke records no progress");

        // ...and the dedup anchor is rolled back so the next caller can retry.
        assertEq(harness.lastPoke(address(pokeable)), lastBefore, "lastPoke rolled back on revert");
    }

    // ── the one revert that keeps the window: exactly `DownstreamNotPokeable()` ──
    // (the shape of every already-deployed wrapper, which advertises IPokeable unconditionally)

    function test_poke_downstreamNotPokeableRevert_keepsWindow() public {
        MockSelectorRevertOracle oracle = new MockSelectorRevertOracle();

        // Two attempts over the test: one per window, none in between.
        vm.expectCall(address(oracle), abi.encodeCall(IPokeable.poke, ()), 2);
        harness.poke(address(oracle));
        assertEq(harness.lastPoke(address(oracle)), T0, "no-op revert keeps the cooldown");
        vm.warp(T0 + 1);
        harness.poke(address(oracle));
        vm.warp(T0 + 3599);
        harness.poke(address(oracle));
        assertEq(harness.lastPoke(address(oracle)), T0, "inside the window: not re-attempted");
        vm.warp(T0 + 3600);
        harness.poke(address(oracle));
        assertEq(harness.lastPoke(address(oracle)), T0 + 3600, "next window: re-attempted once");
    }

    function test_poke_otherCustomErrorRevert_stillRollsBack() public {
        MockSelectorRevertOracle oracle = new MockSelectorRevertOracle();
        oracle.setMode(MockSelectorRevertOracle.Mode.Other);

        // Any other 4-byte error is a failure: rolled back and retried on the very next call.
        vm.expectCall(address(oracle), abi.encodeCall(IPokeable.poke, ()), 2);
        harness.poke(address(oracle));
        assertEq(harness.lastPoke(address(oracle)), 0, "other custom error rolls the cooldown back");
        vm.warp(T0 + 1);
        harness.poke(address(oracle));
        assertEq(harness.lastPoke(address(oracle)), 0, "retried next call, rolled back again");
    }

    function test_poke_notPokeableSelectorWithPayload_stillRollsBack() public {
        MockSelectorRevertOracle oracle = new MockSelectorRevertOracle();
        oracle.setMode(MockSelectorRevertOracle.Mode.NotPokeableWithPayload);

        // The match is strict on length: the selector with anything after it is not the no-op.
        harness.poke(address(oracle));
        assertEq(harness.lastPoke(address(oracle)), 0, "selector plus payload is not the no-op");
    }

    // ── shared-ring due check (OraclePokeLib.ringDue) ────────────────

    function test_ringProbeSelectors_matchTheDeployedRingAbi() public pure {
        assertEq(
            OraclePokeLib.SEL_SUPPORTS_INTERFACE,
            uint256(uint32(IERC165.supportsInterface.selector)),
            "supportsInterface(bytes4) selector"
        );
        assertEq(OraclePokeLib.SEL_POKE, uint256(uint32(IPokeable.poke.selector)), "poke() selector");
        assertEq(
            OraclePokeLib.SEL_POKE,
            uint256(uint32(type(IPokeable).interfaceId)),
            "IPokeable interface id == poke() selector"
        );
        assertEq(
            OraclePokeLib.SEL_BASE_RATE_RING,
            uint256(uint32(ISharedRingBaseRate.baseRateRing.selector)),
            "baseRateRing() selector"
        );
        assertEq(
            OraclePokeLib.SEL_LAST_ADVANCE_TIMESTAMP,
            uint256(uint32(bytes4(keccak256("lastAdvanceTimestamp()")))),
            "lastAdvanceTimestamp() selector"
        );
        assertEq(
            OraclePokeLib.SEL_MIN_SPACING_SEC,
            uint256(uint32(bytes4(keccak256("minSpacingSec()")))),
            "minSpacingSec() selector"
        );
        assertEq(
            OraclePokeLib.SEL_DOWNSTREAM_NOT_POKEABLE,
            uint256(uint32(BaseUpgradableOracleWrapper.DownstreamNotPokeable.selector)),
            "DownstreamNotPokeable() selector"
        );
    }

    function test_poke_ringNotDue_neverCallsPoke() public {
        MockRingPokeableOracle ring = new MockRingPokeableOracle(12 hours); // advanced "now"
        assertFalse(harness.ringDue(address(ring)), "ring advanced this block: not due");

        // Inside the ring's spacing the poke would only revert TooEarly: it is never sent,
        // the capability probe is never asked (the ring gate runs first), and no cooldown is
        // consumed (a failed attempt would have been rolled back anyway, but now nothing is
        // paid for).
        vm.expectCall(address(ring), abi.encodeCall(IPokeable.poke, ()), 0);
        vm.expectCall(address(ring), abi.encodeCall(IERC165.supportsInterface, (type(IPokeable).interfaceId)), 0);
        harness.poke(address(ring));
        vm.warp(T0 + 6 hours);
        harness.poke(address(ring));
        assertEq(ring.pokeCount(), 0, "not due: poke() never called");
        assertEq(harness.lastPoke(address(ring)), 0, "not due: no cooldown consumed");
    }

    function test_poke_ringDue_pokesAndAdvances() public {
        MockRingPokeableOracle ring = new MockRingPokeableOracle(12 hours);

        uint256 due = T0 + 12 hours;

        // One second early: still not due (strict ring gate, mirrored exactly).
        vm.warp(due - 1);
        assertFalse(harness.ringDue(address(ring)), "one second early: not due");
        harness.poke(address(ring));
        assertEq(ring.pokeCount(), 0, "one second early: no poke");

        // Exactly at lastAdvance + minSpacingSec: due, poked, ring advances.
        vm.warp(due);
        assertTrue(harness.ringDue(address(ring)), "at the boundary: due");
        harness.poke(address(ring));
        assertEq(ring.pokeCount(), 1, "due: poked");
        assertEq(ring.lastAdvanceTimestamp(), due, "ring advanced");
        assertEq(harness.lastPoke(address(ring)), due, "cooldown recorded");
        assertFalse(harness.ringDue(address(ring)), "re-armed one spacing out");
    }

    function test_poke_sharedRing_keepsBothForwardersAligned() public {
        // The deployed topology: two pokeable oracle addresses (fixed wrapper, raw twin) over
        // ONE ring. Before the ring check each kept its own protocol-side timer, so a poke
        // through one left the other retrying TooEarly on every call until the ring was
        // next due. Now both consult the ring's clock.
        harness.setMinSpacingSec(60);
        MockRingPokeableOracle ring = new MockRingPokeableOracle(12 hours);
        MockRingForwarder fixedSide = new MockRingForwarder(ring);
        MockRingForwarder floatingSide = new MockRingForwarder(ring);

        uint256 due = T0 + 12 hours;
        vm.warp(due);
        harness.poke(address(fixedSide));
        assertEq(ring.pokeCount(), 1, "fixed side pokes the ring once due");

        // Floating side, past its own (never-consumed) protocol gate: the ring is not due,
        // so it neither calls nor consumes anything.
        vm.warp(due + 60);
        vm.expectCall(address(ring), abi.encodeCall(IPokeable.poke, ()), 0); // counts from here on
        harness.poke(address(floatingSide));
        assertEq(ring.pokeCount(), 1, "floating side: ring not due, no poke");
        assertEq(harness.lastPoke(address(floatingSide)), 0, "floating side: no cooldown consumed");
    }

    function test_poke_protocolSpacingStillGatesRingOracle() public {
        // A ring that is due is still rate-limited by the protocol spacing per oracle address.
        MockRingPokeableOracle ring = new MockRingPokeableOracle(60);

        vm.warp(T0 + 60);
        harness.poke(address(ring));
        assertEq(ring.pokeCount(), 1, "first poke once the ring is due");

        vm.warp(T0 + 120); // ring due again, protocol window (1h) still closed
        assertTrue(harness.ringDue(address(ring)), "ring is due");
        harness.poke(address(ring));
        assertEq(ring.pokeCount(), 1, "protocol spacing floor still applies");

        vm.warp(T0 + 60 + harness.minSpacingSec());
        harness.poke(address(ring));
        assertEq(ring.pokeCount(), 2, "poked once the protocol spacing elapses");
    }

    function test_poke_ringAdvanceInFuture_treatedAsUnknown() public {
        // Implausible ring data (an advance in the future) is "unknown": the poke is
        // attempted (proving the fall-through), the ring rejects it, and the cooldown is
        // rolled back exactly as before the check existed.
        MockRingPokeableOracle ring = new MockRingPokeableOracle(12 hours);
        ring.setLastAdvanceTimestamp(uint64(T0 + 1000));
        assertTrue(harness.ringDue(address(ring)), "implausible ring data reads as unknown = due");

        vm.expectCall(address(ring), abi.encodeCall(IPokeable.poke, ()), 1);
        harness.poke(address(ring));
        assertEq(ring.pokeCount(), 0, "ring rejected the attempt");
        assertEq(harness.lastPoke(address(ring)), 0, "failed attempt rolled back");
    }

    function test_poke_ringProbeMalformedOrZero_treatedAsUnknown() public {
        MockMalformedRingOracle malformed = new MockMalformedRingOracle();
        harness.poke(address(malformed));
        assertEq(malformed.pokeCount(), 1, "malformed baseRateRing answer -> unknown -> poked");

        MockZeroRingOracle zero = new MockZeroRingOracle();
        harness.poke(address(zero));
        assertEq(zero.pokeCount(), 1, "zero ring -> unknown -> poked");
    }

    function test_poke_ringProbeGriefingIsBounded() public {
        MockRingGrieferOracle oracle = new MockRingGrieferOracle();

        uint256 gasBefore = gasleft();
        harness.poke(address(oracle));
        uint256 gasUsed = gasBefore - gasleft();

        assertEq(oracle.pokeCount(), 1, "griefing ring probe -> unknown -> poke still attempted");
        assertLt(gasUsed, 3 * OraclePokeLib.RING_PROBE_GAS_LIMIT + 200_000, "ring probe gas is capped");
    }

    function test_poke_legacyPokeable_noRing_unchanged() public {
        // MockPokeableOracle advertises no ring: probe reverts → unknown → poked as before.
        assertTrue(harness.ringDue(address(pokeable)), "no ring -> unknown -> due");
        harness.poke(address(pokeable));
        assertEq(pokeable.pokeCount(), 1, "legacy pokeable is poked as before");
    }
}

/// @title UpdateMarketRateIndexPokeTest
/// @notice Integration tests: SwapCore.updateMarketRateIndex pokes pokeable oracles.
/// @notice Shared fixture: creates a market pair around an arbitrary (possibly
///         pokeable / ring-based) fixed base oracle, satisfying the creation
///         gates (E613/E614/E615).
abstract contract PokeMarketFixture is BaseTest {
    uint256 internal constant IDX_SETUP_TIME = 1_700_000_000;
    uint256 internal constant TWAR_WINDOW = 12 hours;

    /// @dev The fixed base's shared-ring identity, or address(0) when it advertises none.
    function _baseRing(address base) internal view returns (address) {
        try ISharedRingBaseRate(base).baseRateRing() returns (address r) {
            return r;
        } catch {
            return address(0);
        }
    }

    function _createMarket(
        address ref,
        address base,
        address risk,
        Types.RateConvention convention
    ) internal returns (bytes32 fId, bytes32 flId) {
        // Quote-semantics gate: the fixed slot must attest a compounded-equivalent quote
        // (E613). Best-effort so non-Mock bases (wrapper, IndexBaseRateV1) — which already
        // attest — pass through untouched.
        (bool ok, ) = base.call(abi.encodeWithSignature("setCompoundedQuote(bool)", true));
        ok;
        // The floating slot takes a plain un-attested twin (E614). Poke behavior under test is asserted
        // on `base`, which now backs only the fixed market. If `base` is ring-based (an IndexBaseRateV1
        // family oracle, wrapped or not), the shared-ring gate (E615) requires the floating slot to
        // derive from the SAME ring, so pair it with a RawIndexBaseRateV1 view of that ring; otherwise
        // a plain mock twin is fine.
        address floatingBaseAddr;
        address ring = _baseRing(base);
        if (ring != address(0)) {
            floatingBaseAddr = address(new RawIndexBaseRateV1(IndexBaseRateV1(ring)));
        } else {
            MockOracle floatingBase = new MockOracle();
            floatingBase.setValue(DEFAULT_BASE_RATE);
            floatingBaseAddr = address(floatingBase);
        }
        return swapCore.createMarket(
            ref,
            base, // fixedBaseSwapRateOracle
            floatingBaseAddr, // floatingBaseSwapRateOracle
            address(token),
            DEFAULT_LIQ_THRESHOLD,
            DEFAULT_SWAP_TERM,
            DEFAULT_UTIL_SLOPE,
            DEFAULT_KINK_UTIL,
            DEFAULT_MAX_KINK_FEE,
            true,
            DEFAULT_EARLY_EXIT_FEE,
            DEFAULT_LIQ_INCENTIVE,
            DEFAULT_NUM_BUCKETS,
            DEFAULT_BUCKET_INTERVAL,
            risk,
            risk,
            false,
            1,
            convention,
            0, // buyRateLimitWad
            false, // capEarlyExitGain
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }
}

contract UpdateMarketRateIndexPokeTest is PokeMarketFixture {
    function test_updateMarketRateIndex_pokesPokeableBaseOracle() public {
        MockPokeableOracle base = new MockPokeableOracle();
        base.setValue(DEFAULT_BASE_RATE);
        (bytes32 fId,) = _createMarket(
            address(referenceRateOracle), address(base), address(riskPremiumOracle), Types.RateConvention.Cumulative
        );

        // createMarket pokes pokeable oracles up front so rateIndex.initialize reads
        // their post-poke state. Verify updateMarketRateIndex independently pokes
        // again in a fresh block (same-block calls would be deduped).
        assertEq(base.pokeCount(), 1, "createMarket pokes the pokeable base oracle");
        // Advance past the min-spacing window so the next poke isn't deduped.
        vm.warp(block.timestamp + admin.pokeMinSpacingSec() + 1);
        swapCore.updateMarketRateIndex(fId);
        assertEq(base.pokeCount(), 2, "updateMarketRateIndex pokes the base oracle in a new window");
    }

    function test_updateMarketRateIndex_pokesAllThreeOracleSlots() public {
        MockPokeableOracle ref = new MockPokeableOracle();
        MockPokeableOracle base = new MockPokeableOracle();
        MockPokeableOracle risk = new MockPokeableOracle();
        ref.setValue(DEFAULT_REF_RATE);
        base.setValue(DEFAULT_BASE_RATE);
        risk.setValue(DEFAULT_RISK_PREMIUM);

        (bytes32 fId,) = _createMarket(address(ref), address(base), address(risk), Types.RateConvention.Cumulative);

        // Each oracle is poked once at createMarket; advance the block so the
        // updateMarketRateIndex poke isn't deduped, then assert each slot is hit again.
        uint256 refBefore = ref.pokeCount();
        uint256 baseBefore = base.pokeCount();
        uint256 riskBefore = risk.pokeCount();
        // Advance past the min-spacing window so the updateMarketRateIndex poke isn't deduped.
        vm.warp(block.timestamp + admin.pokeMinSpacingSec() + 1);
        swapCore.updateMarketRateIndex(fId);
        assertEq(ref.pokeCount() - refBefore, 1, "reference rate oracle poked by update");
        assertEq(base.pokeCount() - baseBefore, 1, "base swap rate oracle poked by update");
        assertEq(risk.pokeCount() - riskBefore, 1, "risk premium oracle poked by update");
    }

    function test_createMarket_pokesReferenceOracleBeforeInitialSnapshot() public {
        // A pokeable reference oracle whose poke() advances its reported cumulative index.
        // Market creation must poke it *before* rateIndex.initialize takes the initial
        // snapshot, otherwise the snapshot would be from the stale pre-poke index.
        MockPokeableOracle ref = new MockPokeableOracle();
        ref.setValue(DEFAULT_REF_RATE);
        uint256 pokedIndex = 3e27;
        ref.setPokeCumulativeIndex(pokedIndex);

        MockPokeableOracle base = new MockPokeableOracle();
        base.setValue(DEFAULT_BASE_RATE);
        (bytes32 fId,) = _createMarket(
            address(ref), address(base), address(riskPremiumOracle), Types.RateConvention.Cumulative
        );
        fId; // unused

        (uint256 currentIndex,,,) = swapCore.getOracleIndexData(address(ref));
        assertEq(currentIndex, pokedIndex, "initial rate index must reflect post-poke ref oracle value");
        assertEq(ref.pokeCount(), 1, "reference oracle should be poked exactly once during creation");
    }

    function test_updateMarketRateIndex_pokesReferenceOracleBeforeIndexUpdate() public {
        // A pokeable reference oracle whose poke() advances its cumulative index.
        // updateMarketRateIndex must poke it *before* rateIndex.update reads it,
        // so the snapshot captures the post-poke value, not the stale one.
        MockPokeableOracle ref = new MockPokeableOracle();
        ref.setValue(DEFAULT_REF_RATE);
        uint256 pokedIndex = 2e27;
        ref.setPokeCumulativeIndex(pokedIndex);

        MockPokeableOracle base = new MockPokeableOracle();
        base.setValue(DEFAULT_BASE_RATE);
        (bytes32 fId,) = _createMarket(address(ref), address(base), address(riskPremiumOracle), Types.RateConvention.Cumulative);

        swapCore.updateMarketRateIndex(fId);

        (uint256 currentIndex,,,) = swapCore.getOracleIndexData(address(ref));
        assertEq(currentIndex, pokedIndex, "rate index must capture the post-poke reference oracle value");
    }

    function test_updateMarketRateIndex_dedupsPokePerBlock() public {
        MockPokeableOracle base = new MockPokeableOracle();
        base.setValue(DEFAULT_BASE_RATE);
        (bytes32 fId, bytes32 flId) = _createMarket(
            address(referenceRateOracle), address(base), address(riskPremiumOracle), Types.RateConvention.Cumulative
        );

        // Two calls on the fixed market plus one on the floating market (whose base
        // oracle is now a distinct twin) in the same block — `base` poked exactly once.
        swapCore.updateMarketRateIndex(fId);
        swapCore.updateMarketRateIndex(fId);
        swapCore.updateMarketRateIndex(flId);
        assertEq(base.pokeCount(), 1, "shared oracle poked once per spacing window");

        // Advance past the min-spacing window so the next poke fires.
        vm.warp(block.timestamp + admin.pokeMinSpacingSec() + 1);
        swapCore.updateMarketRateIndex(fId);
        assertEq(base.pokeCount(), 2, "next spacing window allows another poke");
    }

    function test_pokeMinSpacingSec_defaultIsOneHour() public view {
        assertEq(admin.pokeMinSpacingSec(), 3600, "default min-spacing is 1 hour");
    }

    function test_setPokeMinSpacingSec_onlyOwner() public {
        // BaseTest deploys SwapCore with the test contract (`address(this)`) as
        // owner, so a different EOA must be unauthorized.
        address notOwner = address(0xBEEF);
        vm.prank(notOwner);
        vm.expectRevert();
        admin.setPokeMinSpacingSec(7200);

        // Owner call succeeds.
        admin.setPokeMinSpacingSec(7200);
        assertEq(admin.pokeMinSpacingSec(), 7200, "value updated by owner");
    }

    function test_setPokeMinSpacingSec_changesRateLimit() public {
        // Tighten the spacing to 60 seconds and verify the per-block dedup
        // window collapses accordingly.
        admin.setPokeMinSpacingSec(60);

        MockPokeableOracle base = new MockPokeableOracle();
        base.setValue(DEFAULT_BASE_RATE);
        (bytes32 fId,) = _createMarket(
            address(referenceRateOracle), address(base), address(riskPremiumOracle), Types.RateConvention.Cumulative
        );
        assertEq(base.pokeCount(), 1, "createMarket pokes once");

        // 30 seconds: still inside the 60s window → deduped.
        vm.warp(block.timestamp + 30);
        swapCore.updateMarketRateIndex(fId);
        assertEq(base.pokeCount(), 1, "same window: deduped");

        // 31 more seconds (61s total): window expired → poke runs.
        vm.warp(block.timestamp + 31);
        swapCore.updateMarketRateIndex(fId);
        assertEq(base.pokeCount(), 2, "after window: poke runs");
    }

    function test_setPokeMinSpacingSec_belowMinReverts() public {
        // The floor on `pokeMinSpacingSec` (60s on Admin) prevents the rate
        // limit being inadvertently disabled. Any value below the floor reverts.
        vm.expectRevert(bytes("Below min spacing"));
        admin.setPokeMinSpacingSec(0);

        vm.expectRevert(bytes("Below min spacing"));
        admin.setPokeMinSpacingSec(59);

        // 60s (the floor) is accepted.
        admin.setPokeMinSpacingSec(60);
        assertEq(admin.pokeMinSpacingSec(), 60, "floor accepted");
    }

    function test_setPokeMinSpacingSec_minSpacing_pokesAtFloor() public {
        // At the 60s floor, pokes are allowed every 60s.
        admin.setPokeMinSpacingSec(60);

        MockPokeableOracle base = new MockPokeableOracle();
        base.setValue(DEFAULT_BASE_RATE);
        (bytes32 fId,) = _createMarket(
            address(referenceRateOracle), address(base), address(riskPremiumOracle), Types.RateConvention.Cumulative
        );
        uint256 baseCountAfterCreate = base.pokeCount();
        assertGt(baseCountAfterCreate, 0, "createMarket pokes at least once");

        // Same timestamp → deduped (in-flight reentrancy guard).
        swapCore.updateMarketRateIndex(fId);
        assertEq(base.pokeCount(), baseCountAfterCreate, "same timestamp: deduped");

        // 59s later → still within window, deduped.
        vm.warp(block.timestamp + 59);
        swapCore.updateMarketRateIndex(fId);
        assertEq(base.pokeCount(), baseCountAfterCreate, "59s < 60s: deduped");

        // Exactly 60s after the last successful poke → allowed.
        vm.warp(block.timestamp + 1);
        swapCore.updateMarketRateIndex(fId);
        assertEq(base.pokeCount(), baseCountAfterCreate + 1, "60s boundary: pokes");
    }

    function test_setPokeMinSpacingSec_boundaryAllowsExactSpacing() public {
        // A poke at exactly `minSpacingSec` seconds after the previous one must
        // be ALLOWED, not blocked. "At least N seconds between pokes" is satisfied
        // at the boundary.
        admin.setPokeMinSpacingSec(60);

        MockPokeableOracle base = new MockPokeableOracle();
        base.setValue(DEFAULT_BASE_RATE);
        (bytes32 fId,) = _createMarket(
            address(referenceRateOracle), address(base), address(riskPremiumOracle), Types.RateConvention.Cumulative
        );
        assertEq(base.pokeCount(), 1, "createMarket pokes once");

        // Exactly at the boundary: should poke.
        vm.warp(block.timestamp + 60);
        swapCore.updateMarketRateIndex(fId);
        assertEq(base.pokeCount(), 2, "elapsed == minSpacingSec is allowed (>=, not >)");
    }

    function test_updateMarketRateIndex_nonPokeableOracle_noRevert() public {
        // BaseTest's default market uses plain MockOracles for every slot.
        swapCore.updateMarketRateIndex(fixedMarketId);
        swapCore.updateMarketRateIndex(floatingMarketId);
    }

    function test_updateMarketRateIndex_revertingPoke_doesNotRevert() public {
        MockPokeableOracle base = new MockPokeableOracle();
        base.setValue(DEFAULT_BASE_RATE);
        base.setPokeReverts(true);
        (bytes32 fId,) = _createMarket(
            address(referenceRateOracle), address(base), address(riskPremiumOracle), Types.RateConvention.Cumulative
        );

        // A poke that reverts must never break the rate-index update.
        swapCore.updateMarketRateIndex(fId);
        assertEq(base.pokeCount(), 0, "reverting poke makes no progress, but call succeeds");
    }

    function test_updateMarketRateIndex_zeroRiskPremiumOracle_noRevert() public {
        MockPokeableOracle base = new MockPokeableOracle();
        base.setValue(DEFAULT_BASE_RATE);
        (bytes32 fId,) = _createMarket(
            address(referenceRateOracle), address(base), address(0), Types.RateConvention.Cumulative
        );

        swapCore.updateMarketRateIndex(fId);
        assertEq(base.pokeCount(), 1, "base poked; absent risk premium oracle is skipped");
    }

    function test_updateMarketRateIndex_pokesThroughWrapper() public {
        MockPokeableOracle downstream = new MockPokeableOracle();
        downstream.setValue(DEFAULT_BASE_RATE);
        // Attest before construction: the wrapper freezes the downstream's compounded-quote
        // flag for life, and the fixed slot requires it true (E613).
        downstream.setCompoundedQuote(true);
        UpgradableTenorRateOracle wrapper =
            new UpgradableTenorRateOracle(DEFAULT_SWAP_TERM, Types.RateConvention.Cumulative, address(downstream), address(this));

        assertTrue(wrapper.supportsInterface(type(IPokeable).interfaceId), "wrapper advertises IPokeable");

        (bytes32 fId,) = _createMarket(
            address(referenceRateOracle), address(wrapper), address(riskPremiumOracle), Types.RateConvention.Cumulative
        );

        // createMarket already pokes through the wrapper; advance past the
        // min-spacing window so updateMarketRateIndex's poke is the one that
        // actually fires here.
        uint256 downstreamBefore = downstream.pokeCount();
        vm.warp(block.timestamp + admin.pokeMinSpacingSec() + 1);
        swapCore.updateMarketRateIndex(fId);
        assertEq(
            downstream.pokeCount() - downstreamBefore,
            1,
            "updateMarketRateIndex forwards a poke through the wrapper to the downstream"
        );
    }

    function test_supportsPoke_supportsInterfaceGasGriefingIsBounded() public {
        // Oracle whose supportsInterface burns all available gas. createMarket
        // (which pokes -> live ERC-165 probe) must complete in bounded gas
        // regardless.
        MockSupportsInterfaceGriefer base = new MockSupportsInterfaceGriefer();
        base.setValue(DEFAULT_BASE_RATE);

        uint256 gasBefore = gasleft();
        (bytes32 fId,) = _createMarket(
            address(referenceRateOracle), address(base), address(riskPremiumOracle), Types.RateConvention.Cumulative
        );
        fId; // unused
        uint256 gasUsed = gasBefore - gasleft();

        // Without the ERC-165 staticcall gas cap, the griefing oracle would
        // burn the full gasleft (tens of millions in the test EVM). The cap
        // bounds the probe at ~ERC165_GAS_LIMIT.
        assertLt(gasUsed, 2_500_000, "ERC-165 probe gas usage bounded despite griefing oracle");
    }

    function test_updateMarketRateIndex_oogPokeAllowsRetry() public {
        // OraclePokeLib.poke rolls back `lastPokes` on failure, so an OOG or
        // transient failure does NOT poison the spacing window for honest
        // oracles — a same-window caller can retry and succeed.
        MockOOGPokeOracle base = new MockOOGPokeOracle();
        base.setValue(DEFAULT_BASE_RATE);

        (bytes32 fId,) = _createMarket(
            address(referenceRateOracle), address(base), address(riskPremiumOracle), Types.RateConvention.Cumulative
        );
        assertEq(base.pokeCount(), 0, "OOG poke makes no progress");

        // Same timestamp (well within the default 1h spacing window): retry
        // with the OOG behavior turned off must succeed because the failed
        // poke rolled back its dedup write.
        base.setShouldOOG(false);
        swapCore.updateMarketRateIndex(fId);
        assertEq(base.pokeCount(), 1, "honest retry within spacing window succeeds after failed poke");
    }

    function test_updateMarketRateIndex_returndataBombIsBounded() public {
        // Pokeable oracle whose poke() reverts with a huge returndata payload.
        // The bounded-assembly call in OraclePokeLib does NOT copy returndata,
        // so the caller's memory is unaffected regardless of payload size.
        MockReturndataBombOracle base = new MockReturndataBombOracle();
        base.setValue(DEFAULT_BASE_RATE);
        (bytes32 fId,) = _createMarket(
            address(referenceRateOracle), address(base), address(riskPremiumOracle), Types.RateConvention.Cumulative
        );

        uint256 gasBefore = gasleft();
        swapCore.updateMarketRateIndex(fId);
        uint256 gasUsed = gasBefore - gasleft();

        assertLt(gasUsed, 1_500_000, "returndata bomb must not force caller into expansive memory copy");
    }

    function test_updateMarketRateIndex_duplicateOracleSlotsPokeOnce() public {
        // Same OOGing oracle wired into ref + base + risk slots. Without slot-level
        // dedup in `pokeMarketOracles`, OraclePokeLib.poke's "clear-on-OOG" path
        // would let the same oracle be poked three times in a single call, burning
        // up to `3 * POKE_GAS_LIMIT` instead of the advertised single budget.
        MockOOGPokeOracle base = new MockOOGPokeOracle();
        base.setValue(DEFAULT_BASE_RATE);

        (bytes32 fId,) = _createMarket(
            address(base), address(base), address(base), Types.RateConvention.Cumulative
        );

        uint256 gasBefore = gasleft();
        swapCore.updateMarketRateIndex(fId);
        uint256 gasUsed = gasBefore - gasleft();

        // With slot dedup: ~1 * POKE_GAS_LIMIT + update overhead = well under 1M.
        // Without slot dedup: ~3 * POKE_GAS_LIMIT = ~1.5M (would fail).
        assertLt(gasUsed, 1_000_000, "duplicate oracle slots must collapse to one poke");
    }

    function test_updateMarketRateIndex_pokeGasGriefingIsBounded() public {
        MockGasGriefingOracle base = new MockGasGriefingOracle();
        base.setValue(DEFAULT_BASE_RATE);
        (bytes32 fId,) = _createMarket(
            address(referenceRateOracle), address(base), address(riskPremiumOracle), Types.RateConvention.Cumulative
        );

        uint256 gasBefore = gasleft();
        swapCore.updateMarketRateIndex(fId);
        uint256 gasUsed = gasBefore - gasleft();

        // Without OraclePokeLib's POKE_GAS_LIMIT cap the griefing poke would
        // consume nearly all available gas (tens of millions in the test EVM).
        // The cap holds the per-call ceiling at ~POKE_GAS_LIMIT (500k) plus
        // SwapCore/Utils overhead.
        assertLt(gasUsed, 1_000_000, "bounded-gas poke cap should hold despite griefing poke");
    }

    function test_wrapper_poke_revertsForNonPokeableDownstream() public {
        // Plain MockOracle implements ITenorRateOracle but NOT IPokeable.
        MockOracle plainBase = new MockOracle();
        plainBase.setValue(DEFAULT_BASE_RATE);
        plainBase.setCompoundedQuote(true); // frozen by the wrapper; fixed slot requires it (E613)
        UpgradableTenorRateOracle wrapper =
            new UpgradableTenorRateOracle(DEFAULT_SWAP_TERM, Types.RateConvention.Cumulative, address(plainBase), address(this));

        // Passthrough: the wrapper advertises IPokeable only when its downstream does.
        assertFalse(wrapper.supportsInterface(type(IPokeable).interfaceId), "wrapper does not advertise IPokeable");

        // A direct poke() still REVERTS rather than reaching an unrelated selector on the
        // downstream (L-18 guard, kept as the last line of defence).
        vm.expectRevert(BaseUpgradableOracleWrapper.DownstreamNotPokeable.selector);
        wrapper.poke();

        // End-to-end: market creation + updateMarketRateIndex never poke the wrapper at all —
        // the live probe says no and the slot is skipped.
        vm.expectCall(address(wrapper), abi.encodeCall(IPokeable.poke, ()), 0);
        (bytes32 fId,) = _createMarket(
            address(referenceRateOracle), address(wrapper), address(riskPremiumOracle), Types.RateConvention.Cumulative
        );
        vm.warp(block.timestamp + admin.pokeMinSpacingSec() + 1);
        swapCore.updateMarketRateIndex(fId);
    }

    function test_wrapper_downstreamUpgrade_pokesNewDownstreamWithoutRefresh() public {
        // Wrapper deployed with a non-pokeable downstream — wired into a market.
        MockOracle plainBase = new MockOracle();
        plainBase.setValue(DEFAULT_BASE_RATE);
        plainBase.setCompoundedQuote(true); // frozen by the wrapper; fixed slot requires it (E613)
        UpgradableTenorRateOracle wrapper =
            new UpgradableTenorRateOracle(DEFAULT_SWAP_TERM, Types.RateConvention.Cumulative, address(plainBase), address(this));

        (bytes32 fId,) = _createMarket(
            address(referenceRateOracle), address(wrapper), address(riskPremiumOracle), Types.RateConvention.Cumulative
        );

        // Queue + activate a pokeable downstream via the wrapper's timelocked path.
        MockPokeableOracle pokeBase = new MockPokeableOracle();
        pokeBase.setValue(DEFAULT_BASE_RATE);
        pokeBase.setCompoundedQuote(true); // check (C): quote type must match the frozen flag
        wrapper.queueDownstream(address(pokeBase));
        vm.warp(block.timestamp + 3 days + 1);
        wrapper.activateDownstream();

        // updateMarketRateIndex must now poke the upgraded downstream WITHOUT any
        // explicit refresh — nothing is cached; the probe is live and the passthrough
        // wrapper now answers yes.
        vm.roll(block.number + 1);
        swapCore.updateMarketRateIndex(fId);
        assertEq(pokeBase.pokeCount(), 1, "upgraded downstream poked without manual cache refresh");
    }

    /// @dev The premium slot going forward: a passthrough wrapper over a posted, non-pokeable
    ///      premium oracle. It answers the probe with no, so the pair pays one probe per
    ///      spacing window and never a poke.
    function test_updateMarketRateIndex_premiumWrapperNotPokeable_probedOncePerWindow() public {
        MockOracle premiumDs = new MockOracle();
        premiumDs.setValue(DEFAULT_RISK_PREMIUM);
        UpgradableRateOracle prem = new UpgradableRateOracle(false, address(premiumDs), address(this));
        MockOracle base = new MockOracle();
        base.setValue(DEFAULT_BASE_RATE);
        assertFalse(prem.supportsInterface(type(IPokeable).interfaceId), "passthrough premium wrapper");

        // Exactly two probes reach the wrapper (one at creation, one when the window reopens)
        // and no poke ever does. Warps are computed from the literal anchor (see `T0`).
        vm.warp(IDX_SETUP_TIME);
        vm.expectCall(address(prem), abi.encodeCall(IERC165.supportsInterface, (type(IPokeable).interfaceId)), 2);
        vm.expectCall(address(prem), abi.encodeCall(IPokeable.poke, ()), 0);
        (bytes32 fId, bytes32 flId) =
            _createMarket(address(referenceRateOracle), address(base), address(prem), Types.RateConvention.Cumulative);

        vm.warp(IDX_SETUP_TIME + 1);
        swapCore.updateMarketRateIndex(fId);
        swapCore.updateMarketRateIndex(flId);
        vm.warp(IDX_SETUP_TIME + 3599);
        swapCore.updateMarketRateIndex(fId);
        swapCore.updateMarketRateIndex(flId);

        vm.warp(IDX_SETUP_TIME + 3600); // default pokeMinSpacingSec
        swapCore.updateMarketRateIndex(flId); // reopened window: one attempt, shared by the pair
        swapCore.updateMarketRateIndex(fId);
    }

    /// @dev The 32 already-deployed premium wrappers advertise IPokeable unconditionally and
    ///      revert `DownstreamNotPokeable` over their posted premium oracles. That no-op revert
    ///      must cost the pair one attempt per spacing window, not one per index update.
    function test_updateMarketRateIndex_legacyPremiumWrapperNotPokeable_attemptedOncePerWindow() public {
        MockSelectorRevertOracle prem = new MockSelectorRevertOracle(); // Mode.NotPokeable by default
        prem.setValue(DEFAULT_RISK_PREMIUM);
        MockOracle base = new MockOracle();
        base.setValue(DEFAULT_BASE_RATE);

        // Exactly two attempts reach the wrapper: one at creation, one when the window reopens.
        vm.warp(IDX_SETUP_TIME);
        vm.expectCall(address(prem), abi.encodeCall(IPokeable.poke, ()), 2);
        (bytes32 fId, bytes32 flId) =
            _createMarket(address(referenceRateOracle), address(base), address(prem), Types.RateConvention.Cumulative);

        vm.warp(IDX_SETUP_TIME + 1);
        swapCore.updateMarketRateIndex(fId);
        swapCore.updateMarketRateIndex(flId);
        vm.warp(IDX_SETUP_TIME + 3599);
        swapCore.updateMarketRateIndex(fId);
        swapCore.updateMarketRateIndex(flId);

        vm.warp(IDX_SETUP_TIME + 3600); // default pokeMinSpacingSec
        swapCore.updateMarketRateIndex(flId); // reopened window: one attempt, shared by the pair
        swapCore.updateMarketRateIndex(fId);
    }

    function test_updateMarketRateIndex_swallowsIndexBaseRateV1TooEarly() public {
        vm.warp(IDX_SETUP_TIME);

        // Use the 60s spacing floor so this test exercises the INDEXBASERATEV1
        // `TooEarly` revert path (its own 12h min-spacing) rather than
        // OraclePokeLib's protocol-level spacing returning early.
        admin.setPokeMinSpacingSec(60);

        MockCumulativeOnlyOracle src = new MockCumulativeOnlyOracle();
        src.setProjectionRate(0);
        src.setCumulativeIndex(1e27);
        IndexBaseRateV1 idx = new IndexBaseRateV1(
            ICumulativeRateOracle(address(src)),
            IBaseRateMinimum(address(0)),
            TWAR_WINDOW,
            TWAR_WINDOW,
            uint64(IDX_SETUP_TIME - TWAR_WINDOW),
            uint192(1e27),
            "IdxBase"
        );
        assertTrue(idx.supportsInterface(type(IPokeable).interfaceId), "IndexBaseRateV1 advertises IPokeable");

        UpgradableTenorRateOracle wrapper =
            new UpgradableTenorRateOracle(DEFAULT_SWAP_TERM, Types.RateConvention.Cumulative, address(idx), address(this));
        MockOracle ref = new MockOracle();
        (bytes32 fId,) =
            _createMarket(address(ref), address(wrapper), address(riskPremiumOracle), Types.RateConvention.Cumulative);

        // First update: poke succeeds.
        swapCore.updateMarketRateIndex(fId);

        // 60s later (past the protocol 60s spacing floor but still inside
        // IndexBaseRateV1's own 12h minSpacing) — its poke() reverts `TooEarly`.
        // updateMarketRateIndex must swallow the revert (via OraclePokeLib's
        // bounded low-level call) and still succeed.
        vm.warp(block.timestamp + 60);
        swapCore.updateMarketRateIndex(fId);
    }

    // ── shared-ring due check against the real ring / wrapper / raw twin ──

    /// @dev Deploys a 12h-spacing IndexBaseRateV1 ring (seeded so its last advance is the
    ///      construction time) behind an UpgradableTenorRateOracle, the deployed fixed-side
    ///      shape. Callers `vm.warp(IDX_SETUP_TIME)` first.
    function _deployRingBehindWrapper() internal returns (IndexBaseRateV1 idx, UpgradableTenorRateOracle wrapper) {
        MockCumulativeOnlyOracle src = new MockCumulativeOnlyOracle();
        src.setProjectionRate(0);
        src.setCumulativeIndex(1e27);
        idx = new IndexBaseRateV1(
            ICumulativeRateOracle(address(src)),
            IBaseRateMinimum(address(0)),
            TWAR_WINDOW,
            TWAR_WINDOW,
            uint64(IDX_SETUP_TIME - TWAR_WINDOW),
            uint192(1e27),
            "IdxBase"
        );
        wrapper = new UpgradableTenorRateOracle(
            DEFAULT_SWAP_TERM, Types.RateConvention.Cumulative, address(idx), address(this)
        );
    }

    function test_updateMarketRateIndex_ringNotDue_neverAttemptsPoke() public {
        vm.warp(IDX_SETUP_TIME);
        // 60s protocol floor so only the ring's own 12h schedule can hold pokes back.
        admin.setPokeMinSpacingSec(60);
        (IndexBaseRateV1 idx, UpgradableTenorRateOracle wrapper) = _deployRingBehindWrapper();
        MockOracle ref = new MockOracle();

        // The ring advanced at construction, so every poke inside its 12h spacing — market
        // creation included — would only earn a `TooEarly` revert. None may reach the ring
        // (through the fixed wrapper) or its raw twin (the floating slot).
        vm.expectCall(address(idx), abi.encodeCall(IPokeable.poke, ()), 0);
        (bytes32 fId, bytes32 flId) =
            _createMarket(address(ref), address(wrapper), address(riskPremiumOracle), Types.RateConvention.Cumulative);
        for (uint256 i = 1; i <= 11; i++) {
            vm.warp(IDX_SETUP_TIME + i * 1 hours);
            swapCore.updateMarketRateIndex(fId);
            swapCore.updateMarketRateIndex(flId);
        }
        assertEq(idx.lastAdvanceTimestamp(), IDX_SETUP_TIME, "ring untouched inside its spacing");
    }

    function test_updateMarketRateIndex_ringDue_pokesOnceAndKeepsPairAligned() public {
        vm.warp(IDX_SETUP_TIME);
        admin.setPokeMinSpacingSec(60);
        (IndexBaseRateV1 idx, UpgradableTenorRateOracle wrapper) = _deployRingBehindWrapper();
        MockOracle ref = new MockOracle();
        (bytes32 fId, bytes32 flId) =
            _createMarket(address(ref), address(wrapper), address(riskPremiumOracle), Types.RateConvention.Cumulative);

        // Over the whole test the ring is poked exactly twice: once by the fixed side when
        // first due, once by the floating side when next due. The floating side's update in
        // between — past its protocol gate, inside the ring's spacing — sends nothing.
        vm.expectCall(address(idx), abi.encodeCall(IPokeable.poke, ()), 2);

        uint256 firstAdvance = IDX_SETUP_TIME + TWAR_WINDOW; // seeded advance + minSpacingSec
        vm.warp(firstAdvance);
        swapCore.updateMarketRateIndex(fId);
        assertEq(idx.lastAdvanceTimestamp(), firstAdvance, "fixed side advanced the ring once due");

        vm.warp(firstAdvance + 60);
        swapCore.updateMarketRateIndex(flId);
        assertEq(idx.lastAdvanceTimestamp(), firstAdvance, "floating side: ring not due, no attempt");

        uint256 secondAdvance = firstAdvance + TWAR_WINDOW;
        vm.warp(secondAdvance);
        swapCore.updateMarketRateIndex(flId);
        assertEq(idx.lastAdvanceTimestamp(), secondAdvance, "floating side advanced the ring when next due");
    }
}

/// @title EntryPointPokeTest
/// @notice The entry paths (buySwap, supplyCollateral, withdrawCollateral,
///         withdrawCollateralWithValuation, early exit) call the bare
///         `rateIndex.update`, which never pokes — so each must
///         poke explicitly via `_pokeMarketOracles`. Without that, organic activity
///         refreshes the reference index while starving pokeable base oracles
///         (TWAR rings) of observations, and base-rate freshness silently becomes
///         keeper-dependent.
contract EntryPointPokeTest is PokeMarketFixture {
    MockPokeableOracle internal base;
    bytes32 internal fId;

    function setUp() public override {
        super.setUp();
        base = new MockPokeableOracle();
        base.setValue(DEFAULT_BASE_RATE);
        (fId,) = _createMarket(
            address(referenceRateOracle), address(base), address(riskPremiumOracle), Types.RateConvention.Cumulative
        );
    }

    /// @dev Advance past the poke min-spacing window so the next poke isn't deduped.
    ///      Also advances the block number: withdrawCollateral's 1-block
    ///      deposit↔withdraw lock (E413) compares block numbers, which vm.warp
    ///      alone doesn't move.
    function _openPokeWindow() internal {
        vm.warp(block.timestamp + admin.pokeMinSpacingSec() + 1);
        vm.roll(block.number + 1);
    }

    function test_supplyCollateral_pokesBaseOracle() public {
        _openPokeWindow();
        uint256 pokesBefore = base.pokeCount();
        _supplyCollateral(lp1, fId, 100_000e6);
        assertEq(base.pokeCount() - pokesBefore, 1, "supplyCollateral pokes the base oracle");
    }

    function test_buySwap_pokesBaseOracle() public {
        _supplyCollateral(lp1, fId, 100_000e6);
        _openPokeWindow();
        uint256 pokesBefore = base.pokeCount();
        _buySwap(buyer1, fId, 10_000e6);
        assertEq(base.pokeCount() - pokesBefore, 1, "buySwap pokes the base oracle");
    }

    function test_buySwap_pokeRespectsMinSpacing() public {
        _supplyCollateral(lp1, fId, 100_000e6);
        _openPokeWindow();
        _buySwap(buyer1, fId, 10_000e6);
        uint256 pokesBefore = base.pokeCount();
        _buySwap(buyer2, fId, 10_000e6);
        assertEq(base.pokeCount(), pokesBefore, "a second buy inside the spacing window must not poke");
    }

    function test_withdrawCollateral_activePool_pokesBaseOracle() public {
        _supplyCollateral(lp1, fId, 100_000e6);
        _buySwap(buyer1, fId, 10_000e6); // locks pool collateral -> withdrawal prices via oracle
        _openPokeWindow();
        uint256 pokesBefore = base.pokeCount();
        vm.prank(lp1);
        swapCore.withdrawCollateral(fId, 1_000e6, lp1, lp1, 0, 0);
        assertEq(base.pokeCount() - pokesBefore, 1, "non-idle withdrawCollateral pokes the base oracle");
    }

    function test_withdrawCollateral_idlePool_staysOracleFree() public {
        _supplyCollateral(lp1, fId, 100_000e6);
        _openPokeWindow();
        uint256 pokesBefore = base.pokeCount();
        vm.prank(lp1);
        swapCore.withdrawCollateral(fId, 1_000e6, lp1, lp1, 0, 0);
        assertEq(base.pokeCount(), pokesBefore, "idle-pool withdrawal must stay oracle-free (no poke)");
    }

    /// @dev The vault adapter's entry to the same burn. Both stubs share `SwapCore._withdraw`, so
    ///      they inherit one refresh — but it sits in the CALLER because `VirtualShareLib.withdraw`
    ///      cannot reach `updateMarketRateIndex`, and that obligation is documented rather than
    ///      enforced. Pin it on this entry too, so a future caller cannot drop it silently.
    function test_withdrawCollateralWithValuation_activePool_pokesBaseOracle() public {
        _supplyCollateral(lp1, fId, 100_000e6);
        _buySwap(buyer1, fId, 10_000e6); // locks pool collateral -> withdrawal prices via oracle
        _openPokeWindow();
        uint256 pokesBefore = base.pokeCount();
        vm.prank(lp1);
        swapCore.withdrawCollateralWithValuation(fId, 1_000e6, 0, 0, false, 0);
        assertEq(
            base.pokeCount() - pokesBefore, 1, "non-idle withdrawCollateralWithValuation pokes the base oracle"
        );
    }

    function test_withdrawCollateralWithValuation_idlePool_staysOracleFree() public {
        _supplyCollateral(lp1, fId, 100_000e6);
        _openPokeWindow();
        uint256 pokesBefore = base.pokeCount();
        vm.prank(lp1);
        swapCore.withdrawCollateralWithValuation(fId, 1_000e6, 0, 0, false, 0);
        assertEq(base.pokeCount(), pokesBefore, "idle-pool valued withdrawal must stay oracle-free (no poke)");
    }

    function test_exitSwapEarly_pokesBaseOracle() public {
        _supplyCollateral(lp1, fId, 100_000e6);
        bytes32 swapId = _buySwap(buyer1, fId, 10_000e6);
        _openPokeWindow(); // also moves past entryTimestamp (E506)
        uint256 pokesBefore = base.pokeCount();
        Types.ExitRequest[] memory reqs = new Types.ExitRequest[](1);
        reqs[0] = Types.ExitRequest({ swapId: swapId, minExitAmount: 0 });
        vm.prank(buyer1);
        swapCore.exitSwapEarly(reqs, buyer1);
        assertEq(base.pokeCount() - pokesBefore, 1, "early exit pokes the base oracle");
    }

    function test_getFreshSwapNetAmount_pokesBaseOracle() public {
        _supplyCollateral(lp1, fId, 100_000e6);
        bytes32 swapId = _buySwap(buyer1, fId, 10_000e6);
        _openPokeWindow();
        uint256 pokesBefore = base.pokeCount();
        swapCore.getFreshSwapNetAmount(swapId);
        assertEq(base.pokeCount() - pokesBefore, 1, "getFreshSwapNetAmount pokes the base oracle");
    }
}
