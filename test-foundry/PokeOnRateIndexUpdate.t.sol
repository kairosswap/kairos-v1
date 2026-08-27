// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "./base/BaseTest.sol";
import "../contracts/lib/RateIndexLib.sol";
import "../contracts/interfaces/Types.sol";
import "./mocks/MockOracle.sol";
import { ICumulativeRateOracle } from "../contracts/interfaces/External.sol";
import { IPokeable } from "../contracts/interfaces/External.sol";
import { OraclePokeLib } from "../contracts/lib/OraclePokeLib.sol";
import { UpgradableTenorRateOracle } from "../contracts/oracles/wrappers/UpgradableTenorRateOracle.sol";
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
    ///         tests exercise the monotonic-cache property of `registerPokeable`.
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

/// @notice Thin harness exposing OraclePokeLib's poke bookkeeping for unit testing.
contract RateIndexPokeHarness {
    using OraclePokeLib for RateIndexLib.RateIndex;

    RateIndexLib.RateIndex internal rateIndex;
    uint32 public minSpacingSec = 3600; // matches SwapCore default

    function setMinSpacingSec(uint32 v) external {
        minSpacingSec = v;
    }

    function registerPokeable(address oracle) external {
        rateIndex.registerPokeable(oracle);
    }

    function poke(address oracle) external {
        rateIndex.poke(oracle, minSpacingSec);
    }

    function isPokeable(address oracle) external view returns (bool) {
        return rateIndex.pokeable[oracle];
    }

    function lastPoke(address oracle) external view returns (uint256) {
        return rateIndex.lastPokes[oracle];
    }
}

/// @title RateIndexLibPokeTest
/// @notice Unit tests for RateIndexLib.registerPokeable / poke at the library level.
contract RateIndexLibPokeTest is Test {
    RateIndexPokeHarness internal harness;
    MockPokeableOracle internal pokeable;
    MockOracle internal plain;

    function setUp() public {
        vm.warp(1000);
        harness = new RateIndexPokeHarness();
        pokeable = new MockPokeableOracle();
        plain = new MockOracle();
    }

    // ── registration / detection ─────────────────────────────────────

    function test_registerPokeable_detectsPokeableOracle() public {
        harness.registerPokeable(address(pokeable));
        assertTrue(harness.isPokeable(address(pokeable)), "IPokeable oracle should register as pokeable");
    }

    function test_registerPokeable_nonPokeableOracle_false() public {
        harness.registerPokeable(address(plain));
        assertFalse(harness.isPokeable(address(plain)), "plain oracle is not pokeable");
    }

    function test_registerPokeable_nonERC165Contract_false() public {
        // A contract that does not implement supportsInterface — the probe must
        // catch the revert and treat it as not pokeable.
        TestERC20 notAnOracle = new TestERC20("x", "x", 18);
        harness.registerPokeable(address(notAnOracle));
        assertFalse(harness.isPokeable(address(notAnOracle)), "non-ERC165 contract is not pokeable");
    }

    function test_registerPokeable_zeroAddress_noOp() public {
        harness.registerPokeable(address(0));
        assertFalse(harness.isPokeable(address(0)), "address(0) is never pokeable");
    }

    /// @dev L-18: a wrapper whose downstream is not pokeable must not consume the poke
    ///      cooldown. wrapper.poke() reverts on the no-op, OraclePokeLib's low-level call
    ///      sees the failure and rolls back lastPokes, so the window stays open instead of
    ///      being closed for minSpacing against a real poke.
    function test_poke_wrapperNonPokeableDownstream_doesNotConsumeCooldown() public {
        MockOracle plainBase = new MockOracle();
        plainBase.setValue(0.05e18);
        UpgradableTenorRateOracle wrapper =
            new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(plainBase), address(this));

        harness.registerPokeable(address(wrapper));
        assertTrue(harness.isPokeable(address(wrapper)), "wrapper advertises IPokeable");

        // Each no-op poke (downstream not pokeable) must leave the cooldown untouched. Without
        // the fix the first no-op records lastPokes and the next poke is rate-limited.
        harness.poke(address(wrapper));
        assertEq(harness.lastPoke(address(wrapper)), 0, "first no-op poke must not consume the cooldown");
        vm.warp(block.timestamp + 1);
        harness.poke(address(wrapper));
        assertEq(harness.lastPoke(address(wrapper)), 0, "repeated no-op pokes still never consume the cooldown");

        // Upgrade to a pokeable downstream; the next poke forwards immediately and records it.
        MockPokeableOracle pokeBase = new MockPokeableOracle();
        pokeBase.setValue(0.05e18);
        wrapper.queueDownstream(address(pokeBase));
        vm.warp(block.timestamp + 3 days + 1);
        wrapper.activateDownstream();

        harness.poke(address(wrapper));
        assertEq(pokeBase.pokeCount(), 1, "upgraded pokeable downstream is poked, not starved");
        assertEq(harness.lastPoke(address(wrapper)), block.timestamp, "real poke records the cooldown");
    }

    function test_registerPokeable_monotonic_doesNotDowngrade() public {
        // First registration: oracle advertises IPokeable → cached true.
        MockPokeableOracle oracle = new MockPokeableOracle();
        harness.registerPokeable(address(oracle));
        assertTrue(harness.isPokeable(address(oracle)), "initially pokeable");

        // Oracle's IPokeable advertisement changes to false (e.g. a wrapper
        // downstream upgrade, or a transient ERC-165 failure). A later
        // registerPokeable from a different market creation must NOT downgrade
        // the cached true — the mapping is global per oracle, and downgrading
        // would disable pokes for all existing markets sharing this oracle.
        oracle.setAdvertisesPokeable(false);
        harness.registerPokeable(address(oracle));
        assertTrue(harness.isPokeable(address(oracle)), "monotonic: stays pokeable after downgrade signal");
    }

    function test_registerPokeable_upgradesFromFalseToTrue() public {
        // Initially non-pokeable → cached false.
        MockPokeableOracle oracle = new MockPokeableOracle();
        oracle.setAdvertisesPokeable(false);
        harness.registerPokeable(address(oracle));
        assertFalse(harness.isPokeable(address(oracle)), "initially not pokeable");

        // Later registration sees pokeable now → upgrades false to true.
        oracle.setAdvertisesPokeable(true);
        harness.registerPokeable(address(oracle));
        assertTrue(harness.isPokeable(address(oracle)), "false -> true allowed");
    }

    function test_registerPokeable_nonCanonicalBool_treatedAsFalse() public {
        // Oracle returns 0x7 (a non-canonical bool encoding). Two properties:
        //   1. The probe must NOT revert (the original `abi.decode(ret, (bool))`
        //      path would have reverted, propagating the failure to createMarket).
        //   2. ERC-165 specifies only `0` or `1`; non-canonical encodings register
        //      as `false` (strict, conservative) — only canonical `1` is treated
        //      as pokeable.
        MockNonCanonicalBoolOracle oracle = new MockNonCanonicalBoolOracle();
        harness.registerPokeable(address(oracle));
        assertFalse(harness.isPokeable(address(oracle)), "non-canonical bool is treated as not pokeable");
    }

    function test_poke_failureRollsBackDedup() public {
        // OraclePokeLib.poke advances `lastPokes` BEFORE the bounded call but
        // rolls it back if the call fails. Under-funded or transiently failing
        // pokes get clean retry semantics — next caller in the spacing window
        // can re-attempt.
        MockEmptyRevertOracle base = new MockEmptyRevertOracle();
        harness.registerPokeable(address(base));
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
        harness.registerPokeable(address(pokeable));
        harness.poke(address(pokeable));
        assertEq(pokeable.pokeCount(), 1, "poke should reach the oracle");
    }

    function test_poke_dedupsWithinSameBlock() public {
        harness.registerPokeable(address(pokeable));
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
        // Never registered — poke must be a silent no-op, not a revert.
        harness.poke(address(plain));
        harness.poke(address(0));
    }

    function test_poke_revertingOracle_isSwallowed() public {
        pokeable.setPokeReverts(true);
        harness.registerPokeable(address(pokeable));
        uint256 lastBefore = harness.lastPoke(address(pokeable));

        // A reverting poke must not bubble up...
        harness.poke(address(pokeable));
        assertEq(pokeable.pokeCount(), 0, "reverting poke records no progress");

        // ...and the dedup anchor is rolled back so the next caller can retry.
        assertEq(harness.lastPoke(address(pokeable)), lastBefore, "lastPoke rolled back on revert");
    }
}

/// @title UpdateMarketRateIndexPokeTest
/// @notice Integration tests: SwapCore.updateMarketRateIndex pokes pokeable oracles.
contract UpdateMarketRateIndexPokeTest is BaseTest {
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
            address(0), // expectedFeeToken
            0, // maxFeeAmount
            type(uint256).max // deadline
        );
    }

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

    function test_registerPokeable_supportsInterfaceGasGriefingIsBounded() public {
        // Oracle whose supportsInterface burns all available gas. createMarket
        // (which calls registerPokeable -> ERC-165 probe) must complete in
        // bounded gas regardless.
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

        // Wrapper advertises IPokeable unconditionally so the SwapCore cache stays
        // robust across downstream upgrades. The actual "is the downstream really
        // pokeable" gate lives in wrapper.poke() itself.
        assertTrue(wrapper.supportsInterface(type(IPokeable).interfaceId), "wrapper always advertises IPokeable");

        // wrapper.poke() now REVERTS when the downstream is not pokeable (L-18), so a
        // best-effort caller rolls back its cooldown bookkeeping instead of recording a
        // no-op poke that would starve a later pokeable downstream.
        vm.expectRevert(BaseUpgradableOracleWrapper.DownstreamNotPokeable.selector);
        wrapper.poke();

        // End-to-end: market creation + updateMarketRateIndex with a non-pokeable downstream
        // wrapper must still succeed — OraclePokeLib's low-level call swallows the revert.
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
        // explicit cache refresh — the cache stayed pokeable=true through the
        // upgrade because the wrapper advertises IPokeable unconditionally.
        vm.roll(block.number + 1);
        swapCore.updateMarketRateIndex(fId);
        assertEq(pokeBase.pokeCount(), 1, "upgraded downstream poked without manual cache refresh");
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
}
