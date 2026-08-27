// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import {ERC165} from "@openzeppelin/contracts/utils/introspection/ERC165.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import "../contracts/oracles/wrappers/BaseUpgradableOracleWrapper.sol";
import "../contracts/oracles/wrappers/UpgradableRateOracle.sol";
import "../contracts/oracles/wrappers/UpgradableTenorRateOracle.sol";
import "./mocks/MockOracle.sol";
import "../contracts/interfaces/External.sol";

/// @notice Mock with adjustable `decimals()` to exercise the decimals-mismatch path.
contract VariableDecimalsMockOracle is ERC165, IRateOracle, ITenorRateOracle, ICumulativeRateOracle {
    uint8 private _dec;
    int256 public rateValue = 0.05e18;
    bool public shouldRevert;
    bool public reportInvalid;
    string public description = "VariableDecimalsMockOracle";

    constructor(uint8 d) {
        _dec = d;
    }

    function setDecimals(uint8 d) external {
        _dec = d;
    }

    function setRate(int256 r) external {
        rateValue = r;
    }

    function setShouldRevert(bool s) external {
        shouldRevert = s;
    }

    function setReportInvalid(bool i) external {
        reportInvalid = i;
    }

    function decimals() external view override returns (uint8) {
        return _dec;
    }

    function getRate() external view override returns (int256, bool) {
        require(!shouldRevert, "reverted");
        return (rateValue, !reportInvalid);
    }

    function getRateByTenor(uint256) external view override returns (int256, bool) {
        require(!shouldRevert, "reverted");
        return (rateValue, !reportInvalid);
    }

    function getRates(uint256[] calldata tenors)
        external
        view
        override
        returns (int256[] memory rates, bool isValid)
    {
        require(!shouldRevert, "reverted");
        rates = new int256[](tenors.length);
        for (uint256 i = 0; i < tenors.length; i++) rates[i] = rateValue;
        return (rates, !reportInvalid);
    }

    function getCumulativeIndex() external view override returns (uint256, bool) {
        require(!shouldRevert, "reverted");
        return (1e27, !reportInvalid);
    }

    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC165) returns (bool) {
        return interfaceId == type(IOracleMetadata).interfaceId
            || interfaceId == type(IRateOracle).interfaceId
            || interfaceId == type(ITenorRateOracle).interfaceId
            || interfaceId == type(ICumulativeRateOracle).interfaceId
            || super.supportsInterface(interfaceId);
    }
}

/// @notice Tenor-addressable signed mock: flat positive default with per-tenor overrides,
///         always valid, batch positionally consistent with singles. Lets the L-08 sign-gate
///         tests drive a negative rate at exactly one probe tenor (a required tenor, or the
///         ordering-probe second tenor) while every other tenor stays healthy.
contract SignedTenorMockOracle is ERC165, IRateOracle, ITenorRateOracle {
    int256 public defaultRate = 0.05e18;
    mapping(uint256 => int256) private _tenorRate;
    mapping(uint256 => bool) private _hasTenorRate;

    function setDefaultRate(int256 r) external {
        defaultRate = r;
    }

    function setTenorRate(uint256 tenorSeconds, int256 r) external {
        _tenorRate[tenorSeconds] = r;
        _hasTenorRate[tenorSeconds] = true;
    }

    function _rateFor(uint256 tenorSeconds) internal view returns (int256) {
        return _hasTenorRate[tenorSeconds] ? _tenorRate[tenorSeconds] : defaultRate;
    }

    function decimals() external pure override returns (uint8) { return 18; }
    function description() external pure override returns (string memory) { return "SignedTenorMockOracle"; }

    function getRate() external view override returns (int256, bool) {
        return (defaultRate, true);
    }

    function getRateByTenor(uint256 tenorSeconds) external view override returns (int256, bool) {
        return (_rateFor(tenorSeconds), true);
    }

    function getRates(uint256[] calldata tenors) external view override returns (int256[] memory rates, bool) {
        rates = new int256[](tenors.length);
        for (uint256 i = 0; i < tenors.length; i++) rates[i] = _rateFor(tenors[i]);
        return (rates, true);
    }

    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC165) returns (bool) {
        return interfaceId == type(IOracleMetadata).interfaceId
            || interfaceId == type(IRateOracle).interfaceId
            || interfaceId == type(ITenorRateOracle).interfaceId
            || super.supportsInterface(interfaceId);
    }
}

/// @notice Implements ERC-165 + advertises IRateOracle but NOT IOracleMetadata.
///         Used to verify the wrapper rejects downstreams missing metadata advertisement.
contract NoMetadataOracle is ERC165, IRateOracle {
    function decimals() external pure override returns (uint8) { return 18; }
    function description() external pure override returns (string memory) { return "NoMetadataOracle"; }
    function getRate() external pure override returns (int256, bool) { return (1e18, true); }

    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC165) returns (bool) {
        return interfaceId == type(IRateOracle).interfaceId
            || super.supportsInterface(interfaceId);
    }
}

/// @notice Implements ERC-165 + IOracleMetadata but doesn't advertise the read
///         interface (IRateOracle / etc). Used to verify the wrapper rejects on
///         the read-interface check after passing the metadata check.
contract NonConformantOracle is ERC165 {
    function decimals() external pure returns (uint8) {
        return 18;
    }
    function description() external pure returns (string memory) {
        return "NonConformantOracle";
    }
    function getRate() external pure returns (int256, bool) {
        return (1e18, true);
    }

    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC165) returns (bool) {
        return interfaceId == type(IOracleMetadata).interfaceId
            || super.supportsInterface(interfaceId);
    }
}

/// @notice Contract with no ERC-165 support at all — its `supportsInterface` reverts.
contract NoErc165Oracle {
    function decimals() external pure returns (uint8) {
        return 18;
    }
    function description() external pure returns (string memory) {
        return "NoErc165";
    }
    function getRate() external pure returns (int256, bool) {
        return (1e18, true);
    }
}

/// @notice Fully ERC-165-conformant tenor oracle whose `getRates` always returns a
///         length-1 array regardless of how many tenors were requested. Used to
///         exercise the wrapper's response-length validation.
contract ShortBatchOracle is ERC165, IRateOracle, ITenorRateOracle {
    string public description = "ShortBatchOracle";

    function decimals() external pure override returns (uint8) {
        return 18;
    }

    function getRate() external pure override returns (int256, bool) {
        return (0.05e18, true);
    }

    function getRateByTenor(uint256) external pure override returns (int256, bool) {
        return (0.05e18, true);
    }

    function getRates(uint256[] calldata)
        external
        pure
        override
        returns (int256[] memory rates, bool isValid)
    {
        rates = new int256[](1);
        rates[0] = 0.05e18;
        return (rates, true);
    }

    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC165) returns (bool) {
        return interfaceId == type(IOracleMetadata).interfaceId
            || interfaceId == type(IRateOracle).interfaceId
            || interfaceId == type(ITenorRateOracle).interfaceId
            || super.supportsInterface(interfaceId);
    }
}

/// @notice ERC-165-conformant tenor oracle whose `getRates` returns at most 2 rates:
///         enough to pass the wrapper's 2-element health probe at construction/
///         activation, but mismatched for any larger request. Exercises the runtime
///         length check in `getRates` that the fixed-size health probe cannot cover.
contract CappedBatchOracle is ERC165, IRateOracle, ITenorRateOracle {
    string public description = "CappedBatchOracle";

    function decimals() external pure override returns (uint8) {
        return 18;
    }

    function getRate() external pure override returns (int256, bool) {
        return (0.05e18, true);
    }

    function getRateByTenor(uint256) external pure override returns (int256, bool) {
        return (0.05e18, true);
    }

    function getRates(uint256[] calldata tenors)
        external
        pure
        override
        returns (int256[] memory rates, bool isValid)
    {
        uint256 n = tenors.length > 2 ? 2 : tenors.length;
        rates = new int256[](n);
        for (uint256 i = 0; i < n; i++) rates[i] = 0.05e18;
        return (rates, true);
    }

    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC165) returns (bool) {
        return interfaceId == type(IOracleMetadata).interfaceId
            || interfaceId == type(IRateOracle).interfaceId
            || interfaceId == type(ITenorRateOracle).interfaceId
            || super.supportsInterface(interfaceId);
    }
}

/// @notice Tenor-VARYING single reads but a position-blind batch: getRates returns the
///         first requested tenor's rate in every slot. Passes the old [default, default]
///         probe (both slots carry the default's rate) but fails a heterogeneous positional
///         probe (L-15), since getRates(t)[1] no longer matches getRateByTenor(t[1]).
contract PositionBlindBatchOracle is ERC165, IRateOracle, ITenorRateOracle {
    string public description = "PositionBlindBatchOracle";

    function decimals() external pure override returns (uint8) { return 18; }
    function getRate() external pure override returns (int256, bool) { return (1e18, true); }

    function getRateByTenor(uint256 tenor) external pure override returns (int256, bool) {
        return (int256(tenor), true); // tenor-dependent: distinct tenors give distinct rates
    }

    function getRates(uint256[] calldata tenors)
        external
        pure
        override
        returns (int256[] memory rates, bool isValid)
    {
        rates = new int256[](tenors.length);
        int256 first = tenors.length > 0 ? int256(tenors[0]) : int256(0);
        for (uint256 i = 0; i < tenors.length; i++) rates[i] = first; // ignores position
        return (rates, true);
    }

    function supportsInterface(bytes4 id) public view virtual override(ERC165) returns (bool) {
        return id == type(IOracleMetadata).interfaceId
            || id == type(IRateOracle).interfaceId
            || id == type(ITenorRateOracle).interfaceId
            || super.supportsInterface(id);
    }
}

/// @notice Tenor-varying and positionally correct: getRates(t)[i] == getRateByTenor(t[i]).
///         The stricter L-15 probe must accept it.
contract PositionalBatchOracle is ERC165, IRateOracle, ITenorRateOracle {
    string public description = "PositionalBatchOracle";

    function decimals() external pure override returns (uint8) { return 18; }
    function getRate() external pure override returns (int256, bool) { return (1e18, true); }

    function getRateByTenor(uint256 tenor) external pure override returns (int256, bool) {
        return (int256(tenor), true);
    }

    function getRates(uint256[] calldata tenors)
        external
        pure
        override
        returns (int256[] memory rates, bool isValid)
    {
        rates = new int256[](tenors.length);
        for (uint256 i = 0; i < tenors.length; i++) rates[i] = int256(tenors[i]);
        return (rates, true);
    }

    function supportsInterface(bytes4 id) public view virtual override(ERC165) returns (bool) {
        return id == type(IOracleMetadata).interfaceId
            || id == type(IRateOracle).interfaceId
            || id == type(ITenorRateOracle).interfaceId
            || super.supportsInterface(id);
    }
}

/// @notice Tenor-gated oracle: serves only a configurable set of tenors (valid + tenor-keyed
///         rate), returning (0, false) for any other tenor. getRates stays positionally
///         consistent with getRateByTenor. Used to exercise required-tenor coverage (L-16).
contract TenorSetOracle is ERC165, IRateOracle, ITenorRateOracle {
    string public description = "TenorSetOracle";
    mapping(uint256 => bool) public supported;

    function setSupported(uint256 tenor, bool s) external { supported[tenor] = s; }

    function decimals() external pure override returns (uint8) { return 18; }
    function getRate() external pure override returns (int256, bool) { return (1e18, true); }

    function getRateByTenor(uint256 tenor) external view override returns (int256, bool) {
        if (!supported[tenor]) return (0, false);
        return (int256(tenor), true);
    }

    function getRates(uint256[] calldata tenors)
        external
        view
        override
        returns (int256[] memory rates, bool isValid)
    {
        rates = new int256[](tenors.length);
        isValid = true;
        for (uint256 i = 0; i < tenors.length; i++) {
            if (supported[tenors[i]]) {
                rates[i] = int256(tenors[i]);
            } else {
                isValid = false;
            }
        }
    }

    function supportsInterface(bytes4 id) public view virtual override(ERC165) returns (bool) {
        return id == type(IOracleMetadata).interfaceId
            || id == type(IRateOracle).interfaceId
            || id == type(ITenorRateOracle).interfaceId
            || super.supportsInterface(id);
    }
}

/// @notice getRateByTenor reads valid and getRates returns the CORRECT values, but its batch
///         isValid flag is always false — a broken batch path. The health check must reject it,
///         since wrapper.getRates would otherwise propagate isValid=false into SwapCore's MtM.
contract BrokenBatchValidityOracle is ERC165, IRateOracle, ITenorRateOracle {
    string public description = "BrokenBatchValidityOracle";

    function decimals() external pure override returns (uint8) { return 18; }
    function getRate() external pure override returns (int256, bool) { return (1e18, true); }

    function getRateByTenor(uint256 tenor) external pure override returns (int256, bool) {
        return (int256(tenor), true);
    }

    function getRates(uint256[] calldata tenors)
        external
        pure
        override
        returns (int256[] memory rates, bool isValid)
    {
        rates = new int256[](tenors.length);
        for (uint256 i = 0; i < tenors.length; i++) rates[i] = int256(tenors[i]);
        return (rates, false); // correct values, but the batch isValid flag is broken
    }

    function supportsInterface(bytes4 id) public view virtual override(ERC165) returns (bool) {
        return id == type(IOracleMetadata).interfaceId
            || id == type(IRateOracle).interfaceId
            || id == type(ITenorRateOracle).interfaceId
            || super.supportsInterface(id);
    }
}

/// @notice Serves a configurable tenor set on the single path, but its batch path WHOLE-BATCH
///         INVALIDATES: if any requested tenor is unsupported it returns isValid=false AND leaves
///         every slot zeroed (rather than per-entry validity, like TenorSetOracle). This is
///         legitimate downstream behavior. The ordering probe (L-15) must therefore SKIP its
///         positional check when the second probe tenor is itself unsupported — otherwise the
///         zeroed slot 0 would not match the validated default rate and the probe would
///         false-reject a healthy downstream.
contract WholeBatchInvalidatingOracle is ERC165, IRateOracle, ITenorRateOracle {
    string public description = "WholeBatchInvalidatingOracle";
    mapping(uint256 => bool) public supported;

    function setSupported(uint256 tenor, bool s) external { supported[tenor] = s; }

    function decimals() external pure override returns (uint8) { return 18; }
    function getRate() external pure override returns (int256, bool) { return (1e18, true); }

    function getRateByTenor(uint256 tenor) external view override returns (int256, bool) {
        if (!supported[tenor]) return (0, false);
        return (int256(tenor), true);
    }

    function getRates(uint256[] calldata tenors)
        external
        view
        override
        returns (int256[] memory rates, bool isValid)
    {
        // Whole-batch validity: any unsupported tenor invalidates the entire response and
        // leaves every slot zeroed — slot 0 included.
        for (uint256 i = 0; i < tenors.length; i++) {
            if (!supported[tenors[i]]) return (new int256[](tenors.length), false);
        }
        rates = new int256[](tenors.length);
        for (uint256 i = 0; i < tenors.length; i++) rates[i] = int256(tenors[i]);
        return (rates, true);
    }

    function supportsInterface(bytes4 id) public view virtual override(ERC165) returns (bool) {
        return id == type(IOracleMetadata).interfaceId
            || id == type(IRateOracle).interfaceId
            || id == type(ITenorRateOracle).interfaceId
            || super.supportsInterface(id);
    }
}

/// @notice Serves every tenor valid and positionally-correct on the single path, and getRates is
///         positional, BUT it whole-batch-invalidates (isValid=false) whenever the request includes
///         a tenor longer than `batchCeiling`. It therefore passes the construction probes (default
///         + the default/2 ordering tenor, both short) yet fails the combined [default + a long
///         required tenor] batch — the exact gap a per-tenor-only setRequiredTenors would miss.
contract LongTenorBatchInvalidatingOracle is ERC165, IRateOracle, ITenorRateOracle {
    string public description = "LongTenorBatchInvalidatingOracle";
    uint256 public immutable batchCeiling;

    constructor(uint256 _batchCeiling) { batchCeiling = _batchCeiling; }

    function decimals() external pure override returns (uint8) { return 18; }
    function getRate() external pure override returns (int256, bool) { return (1e18, true); }

    function getRateByTenor(uint256 tenor) external pure override returns (int256, bool) {
        return (int256(tenor), true); // every tenor reads valid individually
    }

    function getRates(uint256[] calldata tenors)
        external
        view
        override
        returns (int256[] memory rates, bool isValid)
    {
        rates = new int256[](tenors.length);
        isValid = true;
        for (uint256 i = 0; i < tenors.length; i++) {
            rates[i] = int256(tenors[i]); // positionally correct values
            if (tenors[i] > batchCeiling) isValid = false; // but the batch breaks on a long tenor
        }
    }

    function supportsInterface(bytes4 id) public view virtual override(ERC165) returns (bool) {
        return id == type(IOracleMetadata).interfaceId
            || id == type(IRateOracle).interfaceId
            || id == type(ITenorRateOracle).interfaceId
            || super.supportsInterface(id);
    }
}

contract UpgradableOracleWrappersTest is Test {
    address internal owner = address(0xA11CE);
    address internal nonOwner = address(0xBAD);

    MockOracle internal mock1;
    MockOracle internal mock2;

    UpgradableRateOracle internal rateWrapper;
    UpgradableTenorRateOracle internal tenorWrapper;

    uint256 internal constant TIMELOCK = 3 days;

    event DownstreamQueued(address indexed newDownstream, uint256 activationTime);
    event DownstreamActivated(address indexed oldDownstream, address indexed newDownstream);
    event DownstreamCancelled(address indexed cancelledDownstream);
    event EmergencyCutoffEngaged();
    event EmergencyCutoffReleased();
    event EmergencyCutoffLockedPermanent();
    event RenounceUpgradabilityQueued(uint256 activationTime);
    event UpgradabilityRenounced();
    event RenounceUpgradabilityCancelled();

    function setUp() public {
        mock1 = new MockOracle();
        mock2 = new MockOracle();
        mock1.setValue(0.05e18);
        mock2.setValue(0.07e18);

        rateWrapper = new UpgradableRateOracle(false, address(mock1), owner);
        tenorWrapper = new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(mock1), owner);
    }

    // ============ Downstream health: heterogeneous positional probe (L-15) ============

    /// @dev A downstream whose getRates ignores argument position (returns the first tenor's
    ///      rate in every slot) passes the old same-tenor [default, default] probe but must be
    ///      rejected by the heterogeneous positional probe: getRates(t)[1] no longer equals
    ///      getRateByTenor(t[1]).
    function test_Constructor_RejectsPositionBlindBatch_L15() public {
        PositionBlindBatchOracle bad = new PositionBlindBatchOracle();
        vm.expectRevert(BaseUpgradableOracleWrapper.DownstreamUnhealthy.selector);
        new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(bad), owner);
    }

    /// @dev A tenor-varying downstream whose getRates is positionally correct must still be
    ///      accepted — the stricter probe rejects only mis-ordering, not heterogeneity.
    function test_Constructor_AcceptsPositionallyCorrectBatch_L15() public {
        PositionalBatchOracle good = new PositionalBatchOracle();
        UpgradableTenorRateOracle w = new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(good), owner);
        (int256 r, bool ok) = w.getRateByTenor(1 days);
        assertTrue(ok, "positionally-correct downstream reads valid");
        assertEq(r, int256(uint256(1 days)), "wrapper forwards the tenor-specific rate");
    }

    /// @dev The position-blind downstream is also rejected when queued as an upgrade and
    ///      activated, not only at construction.
    function test_Activate_RejectsPositionBlindBatch_L15() public {
        PositionBlindBatchOracle bad = new PositionBlindBatchOracle();
        vm.prank(owner);
        tenorWrapper.queueDownstream(address(bad));
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.DownstreamUnhealthy.selector);
        tenorWrapper.activateDownstream();
    }

    /// @dev A downstream that legitimately WHOLE-BATCH-INVALIDATES (returns isValid=false and zeros
    ///      every slot once any requested tenor is unsupported) must NOT be false-rejected by the
    ///      ordering probe. The probe's second tenor (defaultTenorSeconds/2 = 12h) is outside this
    ///      downstream's supported set, so the second single read is invalid and the fix skips the
    ///      positional ordering check — an unsupported tenor is not a usable ordering reference.
    ///      Pre-fix, probe B ignored the second read's validity, ran getRates([default, 12h]) — which
    ///      the downstream whole-batch-zeroed, clobbering slot 0 — and reverted DownstreamUnhealthy
    ///      on a perfectly healthy downstream. The complementary positive case (ordering probe still
    ///      FIRES when the second tenor IS supported) is pinned by the PositionBlindBatch tests.
    function test_Constructor_AcceptsWholeBatchInvalidatingDownstream_OrderingProbeSkips() public {
        WholeBatchInvalidatingOracle ds = new WholeBatchInvalidatingOracle();
        ds.setSupported(1 days, true); // default supported; the 12h ordering-probe tenor is not

        // Construction runs _validateDownstreamHealth; with the fix it must not revert.
        UpgradableTenorRateOracle w = new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(ds), owner);

        (int256 r, bool ok) = w.getRateByTenor(1 days);
        assertTrue(ok, "default tenor reads valid through the wrapper");
        assertEq(r, int256(uint256(1 days)), "wrapper forwards the default-tenor rate");

        // And the same candidate activates cleanly as an upgrade, not only at construction.
        WholeBatchInvalidatingOracle ds2 = new WholeBatchInvalidatingOracle();
        ds2.setSupported(1 days, true);
        vm.prank(owner);
        w.queueDownstream(address(ds2));
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        w.activateDownstream();
        assertEq(w.downstream(), address(ds2), "whole-batch-invalidating candidate activated");
    }

    // ============ Required-tenor coverage on activation (L-16) ============

    /// @dev setRequiredTenors validates against the CURRENT downstream, so a tenor the live
    ///      downstream cannot serve is never recorded.
    function test_setRequiredTenors_revertsIfCurrentDownstreamLacksTenor_L16() public {
        TenorSetOracle ds = new TenorSetOracle();
        ds.setSupported(1 days, true); // default only
        UpgradableTenorRateOracle w = new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(ds), owner);

        uint256[] memory req = new uint256[](1);
        req[0] = 90 days; // not served by the current downstream
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.DownstreamUnhealthy.selector);
        w.setRequiredTenors(req);
    }

    /// @dev setRequiredTenors must validate the FULL combined batch, not just per-tenor single
    ///      reads. This downstream serves every tenor valid individually (a per-tenor check would
    ///      accept 90d) and is positionally correct, but whole-batch-invalidates once a tenor > 2d
    ///      is present. Construction (default 1d + ordering probe 12h, both short) passes; recording
    ///      90d as required must be rejected by the full-batch health check, and the rejected set
    ///      must not persist.
    function test_setRequiredTenors_revertsIfCombinedBatchUnhealthy_L16() public {
        LongTenorBatchInvalidatingOracle ds = new LongTenorBatchInvalidatingOracle(2 days);
        UpgradableTenorRateOracle w = new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(ds), owner);

        // 90d reads valid on the single path — a per-tenor-only setter would have accepted it.
        (, bool singleOk) = ds.getRateByTenor(90 days);
        assertTrue(singleOk, "90d reads valid individually");

        uint256[] memory req = new uint256[](1);
        req[0] = 90 days;
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.DownstreamUnhealthy.selector);
        w.setRequiredTenors(req);

        assertEq(w.requiredTenorsCount(), 0, "rejected required-tenor set must not persist");
    }

    /// @dev A candidate downstream that serves the default but DROPS a required market term must
    ///      be rejected at activation — the whole point of L-16. The pre-L-16 check only probed
    ///      the default and would have activated it, silently breaking the 90d market's reads.
    function test_activate_rejectsDownstreamMissingRequiredTenor_L16() public {
        TenorSetOracle a = new TenorSetOracle();
        a.setSupported(1 days, true);
        a.setSupported(90 days, true);
        UpgradableTenorRateOracle w = new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(a), owner);

        uint256[] memory req = new uint256[](1);
        req[0] = 90 days;
        vm.prank(owner);
        w.setRequiredTenors(req);
        assertEq(w.requiredTenorsCount(), 1, "required tenor recorded");

        TenorSetOracle b = new TenorSetOracle();
        b.setSupported(1 days, true); // serves the default but NOT the required 90d
        vm.prank(owner);
        w.queueDownstream(address(b));
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.DownstreamUnhealthy.selector);
        w.activateDownstream();
    }

    /// @dev A candidate serving the default AND every required term activates normally.
    function test_activate_acceptsDownstreamServingAllRequiredTenors_L16() public {
        TenorSetOracle a = new TenorSetOracle();
        a.setSupported(1 days, true);
        a.setSupported(90 days, true);
        UpgradableTenorRateOracle w = new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(a), owner);

        uint256[] memory req = new uint256[](1);
        req[0] = 90 days;
        vm.prank(owner);
        w.setRequiredTenors(req);

        TenorSetOracle c = new TenorSetOracle();
        c.setSupported(1 days, true);
        c.setSupported(90 days, true);
        vm.prank(owner);
        w.queueDownstream(address(c));
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        w.activateDownstream();
        assertEq(w.downstream(), address(c), "downstream serving all required tenors activated");
    }

    /// @dev A downstream whose getRates returns correct VALUES but isValid=false (a broken batch
    ///      path) must be rejected. The valid-tenor probe requires getRates' isValid=true, so the
    ///      wrapper never activates a downstream that would propagate false to batch consumers.
    function test_construct_rejectsBrokenBatchValidityFlag() public {
        BrokenBatchValidityOracle broken = new BrokenBatchValidityOracle();
        vm.expectRevert(BaseUpgradableOracleWrapper.DownstreamUnhealthy.selector);
        new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(broken), owner);
    }

    // ============ Construction ============

    function test_Construction_StoresExpectedState() public view {
        assertEq(rateWrapper.downstream(), address(mock1));
        assertEq(rateWrapper.owner(), owner);
        // decimals() and description() forward to downstream
        assertEq(rateWrapper.decimals(), mock1.decimals());
        assertEq(rateWrapper.description(), mock1.description());
        assertEq(rateWrapper.DOWNSTREAM_TIMELOCK(), TIMELOCK);
        assertEq(rateWrapper.pendingDownstream(), address(0));
        assertEq(rateWrapper.pendingDownstreamActivation(), 0);
        assertFalse(rateWrapper.emergencyCutoff());
        assertFalse(rateWrapper.cutoffPermanent());
    }

    function test_Construction_EmitsInitialDownstreamActivated() public {
        vm.expectEmit(true, true, false, true);
        emit DownstreamActivated(address(0), address(mock1));
        new UpgradableRateOracle(false, address(mock1), owner);
    }

    function test_Construction_RevertsZeroDownstream() public {
        vm.expectRevert(BaseUpgradableOracleWrapper.ZeroAddress.selector);
        new UpgradableRateOracle(false, address(0), owner);
    }

    function test_Construction_RevertsZeroOwner() public {
        // Ownable's own constructor reverts before the wrapper's body runs.
        vm.expectRevert();
        new UpgradableRateOracle(false, address(mock1), address(0));
    }

    function test_Construction_RevertsNonConformantDownstream() public {
        NonConformantOracle bad = new NonConformantOracle();
        vm.expectRevert(
            abi.encodeWithSelector(
                BaseUpgradableOracleWrapper.InterfaceNotSupported.selector,
                type(IRateOracle).interfaceId
            )
        );
        new UpgradableRateOracle(false, address(bad), owner);
    }

    function test_Construction_RevertsNoErc165Downstream() public {
        NoErc165Oracle bad = new NoErc165Oracle();
        vm.expectRevert(BaseUpgradableOracleWrapper.DownstreamUnhealthy.selector);
        new UpgradableRateOracle(false, address(bad), owner);
    }

    // ============ ERC-165 self-advertisement ============

    function test_RequiredDownstreamInterface_RateWrapper() public view {
        assertEq(rateWrapper.requiredDownstreamInterface(), type(IRateOracle).interfaceId);
    }

    function test_RequiredDownstreamInterface_TenorWrapper() public view {
        assertEq(tenorWrapper.requiredDownstreamInterface(), type(ITenorRateOracle).interfaceId);
    }

    function test_SupportsInterface_RateWrapper() public view {
        assertTrue(rateWrapper.supportsInterface(type(IRateOracle).interfaceId));
        assertTrue(rateWrapper.supportsInterface(type(IOracleMetadata).interfaceId));
        assertTrue(rateWrapper.supportsInterface(type(IERC165).interfaceId));
        assertFalse(rateWrapper.supportsInterface(type(ICumulativeRateOracle).interfaceId));
    }

    function test_SupportsInterface_TenorWrapper() public view {
        assertTrue(tenorWrapper.supportsInterface(type(ITenorRateOracle).interfaceId));
        assertTrue(tenorWrapper.supportsInterface(type(IOracleMetadata).interfaceId));
        // Tenor wrapper now also exposes IRateOracle.getRate() via its default tenor,
        // so it advertises IRateOracle conformance for SwapCore's riskPremiumOracle slot.
        assertTrue(tenorWrapper.supportsInterface(type(IRateOracle).interfaceId));
    }

    // ============ Forwarded metadata ============

    function test_Metadata_DescriptionForwardsAndTracksDownstream() public {
        VariableDecimalsMockOracle alt = new VariableDecimalsMockOracle(18);
        UpgradableRateOracle w = new UpgradableRateOracle(false, address(alt), owner);
        assertEq(w.description(), "VariableDecimalsMockOracle");
        // Description is determined by downstream — wrapper has no setter.
    }

    function test_Metadata_DecimalsForwardsToDownstream() public {
        VariableDecimalsMockOracle alt = new VariableDecimalsMockOracle(6);
        UpgradableRateOracle w = new UpgradableRateOracle(false, address(alt), owner);
        assertEq(w.decimals(), 6);
    }

    // ============ Pass-through reads ============

    function test_RateWrapper_PassesThroughGetRate() public {
        mock1.setValue(0.123e18);
        (int256 r, bool ok) = rateWrapper.getRate();
        assertEq(r, 0.123e18);
        assertTrue(ok);
    }

    function test_TenorWrapper_PassesThroughGetRateByTenor() public {
        mock1.setValue(0.05e18);
        (int256 r, bool ok) = tenorWrapper.getRateByTenor(86400);
        assertEq(r, 0.05e18);
        assertTrue(ok);
    }

    function test_TenorWrapper_PassesThroughBatchRates() public {
        mock1.setTenorRate(1 days, 0.04e18);
        mock1.setTenorRate(30 days, 0.06e18);

        uint256[] memory tenors = new uint256[](2);
        tenors[0] = 1 days;
        tenors[1] = 30 days;

        (int256[] memory rates, bool ok) = tenorWrapper.getRates(tenors);
        assertTrue(ok);
        assertEq(rates.length, 2);
        assertEq(rates[0], 0.04e18);
        assertEq(rates[1], 0.06e18);
    }


    function test_TenorWrapper_GetRates_RevertsOnShortBatch() public {
        // CappedBatchOracle passes the 2-element construction health probe but
        // mismatches for larger requests — the gap the runtime check covers.
        CappedBatchOracle cappedOracle = new CappedBatchOracle();
        UpgradableTenorRateOracle w = new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(cappedOracle), owner);

        uint256[] memory tenors = new uint256[](3);
        tenors[0] = 1 days;
        tenors[1] = 30 days;
        tenors[2] = 90 days;

        vm.expectRevert(UpgradableTenorRateOracle.BatchLengthMismatch.selector);
        w.getRates(tenors);
    }

    function test_Construction_RevertsIfDownstreamReturnsShortBatch() public {
        ShortBatchOracle shortOracle = new ShortBatchOracle();
        vm.expectRevert(BaseUpgradableOracleWrapper.DownstreamUnhealthy.selector);
        new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(shortOracle), owner);
    }

    function test_Activate_RevertsIfDownstreamReturnsShortBatch() public {
        ShortBatchOracle shortOracle = new ShortBatchOracle();
        vm.prank(owner);
        tenorWrapper.queueDownstream(address(shortOracle));

        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.DownstreamUnhealthy.selector);
        tenorWrapper.activateDownstream();
    }

    // ============ Queue / Activate ============

    function test_QueueActivate_HappyPath() public {
        vm.prank(owner);
        vm.expectEmit(true, false, false, true);
        emit DownstreamQueued(address(mock2), block.timestamp + TIMELOCK);
        rateWrapper.queueDownstream(address(mock2));

        assertEq(rateWrapper.pendingDownstream(), address(mock2));
        assertEq(rateWrapper.pendingDownstreamActivation(), block.timestamp + TIMELOCK);

        // Active downstream still mock1
        mock1.setValue(0.11e18);
        (int256 r, ) = rateWrapper.getRate();
        assertEq(r, 0.11e18);

        // Wait full timelock
        vm.warp(block.timestamp + TIMELOCK);

        vm.prank(owner);
        vm.expectEmit(true, true, false, true);
        emit DownstreamActivated(address(mock1), address(mock2));
        rateWrapper.activateDownstream();

        assertEq(rateWrapper.downstream(), address(mock2));
        assertEq(rateWrapper.pendingDownstream(), address(0));
        assertEq(rateWrapper.pendingDownstreamActivation(), 0);

        mock2.setValue(0.22e18);
        (int256 r2, ) = rateWrapper.getRate();
        assertEq(r2, 0.22e18);
    }

    function test_Queue_RevertsBeforeTimelockElapsed() public {
        vm.prank(owner);
        rateWrapper.queueDownstream(address(mock2));

        // 1 second short
        vm.warp(block.timestamp + TIMELOCK - 1);

        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(BaseUpgradableOracleWrapper.TimelockNotElapsed.selector, block.timestamp + 1)
        );
        rateWrapper.activateDownstream();
    }

    function test_Queue_RevertsZeroAddress() public {
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.ZeroAddress.selector);
        rateWrapper.queueDownstream(address(0));
    }

    function test_Queue_RevertsSameDownstream() public {
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.SameDownstream.selector);
        rateWrapper.queueDownstream(address(mock1));
    }

    function test_Queue_RevertsSelfReference() public {
        // A wrapper advertises both IOracleMetadata and its read interface, so
        // address(this) passes _requireDownstreamInterface. Pointing downstream at
        // the wrapper itself would make every read recurse to out-of-gas with no
        // recovery path — queueDownstream must reject it up front.
        assertTrue(rateWrapper.supportsInterface(type(IOracleMetadata).interfaceId));
        assertTrue(rateWrapper.supportsInterface(type(IRateOracle).interfaceId));

        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.SameDownstream.selector);
        rateWrapper.queueDownstream(address(rateWrapper));
    }

    function test_Queue_RevertsSelfReference_TenorWrapper() public {
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.SameDownstream.selector);
        tenorWrapper.queueDownstream(address(tenorWrapper));
    }

    function test_Queue_RevertsDecimalsMismatch() public {
        VariableDecimalsMockOracle nine = new VariableDecimalsMockOracle(9);
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(BaseUpgradableOracleWrapper.DecimalsMismatch.selector, uint8(18), uint8(9))
        );
        rateWrapper.queueDownstream(address(nine));
    }

    function test_Queue_RevertsNonConformantInterface() public {
        // Implements ERC-165 + IOracleMetadata but doesn't advertise IRateOracle.
        NonConformantOracle bad = new NonConformantOracle();
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                BaseUpgradableOracleWrapper.InterfaceNotSupported.selector,
                type(IRateOracle).interfaceId
            )
        );
        rateWrapper.queueDownstream(address(bad));
    }

    function test_Queue_RevertsMissingOracleMetadata() public {
        // Advertises IRateOracle but not IOracleMetadata — fails on the metadata check.
        NoMetadataOracle bad = new NoMetadataOracle();
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                BaseUpgradableOracleWrapper.InterfaceNotSupported.selector,
                type(IOracleMetadata).interfaceId
            )
        );
        rateWrapper.queueDownstream(address(bad));
    }

    function test_Queue_RevertsNoErc165Support() public {
        // Doesn't implement supportsInterface at all — try/catch surfaces DownstreamUnhealthy.
        NoErc165Oracle bad = new NoErc165Oracle();
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.DownstreamUnhealthy.selector);
        rateWrapper.queueDownstream(address(bad));
    }

    function test_Queue_RevertsAlreadyPending() public {
        vm.prank(owner);
        rateWrapper.queueDownstream(address(mock2));

        MockOracle mock3 = new MockOracle();
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.ChangeAlreadyPending.selector);
        rateWrapper.queueDownstream(address(mock3));
    }

    function test_Cancel_ClearsPending() public {
        vm.prank(owner);
        rateWrapper.queueDownstream(address(mock2));

        vm.prank(owner);
        vm.expectEmit(true, false, false, true);
        emit DownstreamCancelled(address(mock2));
        rateWrapper.cancelPendingDownstream();

        assertEq(rateWrapper.pendingDownstream(), address(0));
        assertEq(rateWrapper.pendingDownstreamActivation(), 0);

        // Re-queueing starts a fresh 3-day window
        uint256 t1 = vm.getBlockTimestamp() + 1000;
        vm.warp(t1);
        vm.prank(owner);
        rateWrapper.queueDownstream(address(mock2));
        assertEq(rateWrapper.pendingDownstreamActivation(), t1 + TIMELOCK);
    }

    function test_Cancel_RevertsNoPending() public {
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.NoPendingChange.selector);
        rateWrapper.cancelPendingDownstream();
    }

    function test_Activate_RevertsNoPending() public {
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.NoPendingChange.selector);
        rateWrapper.activateDownstream();
    }

    function test_Activate_RevertsIfDownstreamUnhealthyAtActivation() public {
        vm.prank(owner);
        rateWrapper.queueDownstream(address(mock2));

        // Downstream goes bad between queue and activate
        mock2.setShouldRevert(true);

        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.DownstreamUnhealthy.selector);
        rateWrapper.activateDownstream();

        // Pending state retained (so owner can fix downstream and retry)
        assertEq(rateWrapper.pendingDownstream(), address(mock2));
    }

    function test_Activate_RevertsIfDecimalsChangedSinceQueue() public {
        // Wrap a mock with decimals=18, queue another mock with decimals=18,
        // then mutate the candidate's decimals to 6 before activation.
        VariableDecimalsMockOracle base = new VariableDecimalsMockOracle(18);
        UpgradableRateOracle w = new UpgradableRateOracle(false, address(base), owner);
        VariableDecimalsMockOracle candidate = new VariableDecimalsMockOracle(18);

        vm.prank(owner);
        w.queueDownstream(address(candidate));

        // Decimals shifts between queue and activate.
        candidate.setDecimals(6);

        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(BaseUpgradableOracleWrapper.DecimalsMismatch.selector, uint8(18), uint8(6))
        );
        w.activateDownstream();
    }

    function test_Activate_RevertsIfDownstreamReportsInvalid() public {
        VariableDecimalsMockOracle invalidOracle = new VariableDecimalsMockOracle(18);
        vm.prank(owner);
        rateWrapper.queueDownstream(address(invalidOracle));

        invalidOracle.setReportInvalid(true);

        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.DownstreamUnhealthy.selector);
        rateWrapper.activateDownstream();
    }

    // ============ Emergency Cutoff ============

    function test_EngageCutoff_FlipsIsValid() public {
        (, bool okBefore) = rateWrapper.getRate();
        assertTrue(okBefore);

        vm.prank(owner);
        vm.expectEmit(false, false, false, true);
        emit EmergencyCutoffEngaged();
        rateWrapper.engageEmergencyCutoff();

        (int256 r, bool okAfter) = rateWrapper.getRate();
        // Cutoff short-circuits before the downstream call: a zeroed, invalid response.
        assertEq(r, 0);
        assertFalse(okAfter);
    }

    function test_Cutoff_StableInvalidWhenDownstreamReverts_RateWrapper() public {
        // The cutoff must produce a stable invalid response even when the active
        // downstream has started reverting — the exact failure mode an operator
        // engages the cutoff to contain.
        VariableDecimalsMockOracle bad = new VariableDecimalsMockOracle(18);
        UpgradableRateOracle w = new UpgradableRateOracle(false, address(bad), owner);

        vm.prank(owner);
        w.engageEmergencyCutoff();

        bad.setShouldRevert(true);

        (int256 r, bool ok) = w.getRate();
        assertEq(r, 0);
        assertFalse(ok);
    }

    function test_Cutoff_StableInvalidWhenDownstreamReverts_TenorWrapper() public {
        VariableDecimalsMockOracle bad = new VariableDecimalsMockOracle(18);
        UpgradableTenorRateOracle w = new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(bad), owner);

        vm.prank(owner);
        w.engageEmergencyCutoff();

        bad.setShouldRevert(true);

        (int256 byTenor, bool tenorOk) = w.getRateByTenor(7 days);
        assertEq(byTenor, 0);
        assertFalse(tenorOk);

        (int256 viaGetRate, bool getRateOk) = w.getRate();
        assertEq(viaGetRate, 0);
        assertFalse(getRateOk);

        uint256[] memory tenors = new uint256[](3);
        tenors[0] = 1 days;
        tenors[1] = 30 days;
        tenors[2] = 90 days;
        (int256[] memory rates, bool batchOk) = w.getRates(tenors);
        // Zero-filled array matching the requested tenor count — positional consumers
        // (Utils.getBaseRateOracleBatch) still get a length-consistent response.
        assertEq(rates.length, 3);
        assertEq(rates[0], 0);
        assertEq(rates[1], 0);
        assertEq(rates[2], 0);
        assertFalse(batchOk);
    }

    function test_ReleaseCutoff_RestoresValidity() public {
        vm.prank(owner);
        rateWrapper.engageEmergencyCutoff();

        vm.prank(owner);
        vm.expectEmit(false, false, false, true);
        emit EmergencyCutoffReleased();
        rateWrapper.releaseEmergencyCutoff();

        (, bool ok) = rateWrapper.getRate();
        assertTrue(ok);
    }

    function test_LockPermanent_RequiresEngaged() public {
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.CutoffNotEngaged.selector);
        rateWrapper.lockEmergencyCutoffPermanent();
    }

    function test_EngageCutoff_RevertsIfAlreadyEngaged() public {
        vm.prank(owner);
        rateWrapper.engageEmergencyCutoff();

        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.CutoffAlreadyEngaged.selector);
        rateWrapper.engageEmergencyCutoff();
    }

    function test_ReleaseCutoff_RevertsIfNotEngaged() public {
        // Cutoff is in its default disengaged state; release should revert without
        // emitting a misleading EmergencyCutoffReleased.
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.CutoffNotEngaged.selector);
        rateWrapper.releaseEmergencyCutoff();
    }

    function test_LockPermanent_RevertsIfAlreadyLocked() public {
        vm.prank(owner);
        rateWrapper.engageEmergencyCutoff();
        vm.prank(owner);
        rateWrapper.lockEmergencyCutoffPermanent();

        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.CutoffLocked.selector);
        rateWrapper.lockEmergencyCutoffPermanent();
    }

    function test_LockPermanent_BlocksRelease() public {
        vm.prank(owner);
        rateWrapper.engageEmergencyCutoff();

        vm.prank(owner);
        vm.expectEmit(false, false, false, true);
        emit EmergencyCutoffLockedPermanent();
        rateWrapper.lockEmergencyCutoffPermanent();

        assertTrue(rateWrapper.cutoffPermanent());

        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.CutoffLocked.selector);
        rateWrapper.releaseEmergencyCutoff();
    }

    function test_Cutoff_AppliesToAllReadFunctions() public {
        vm.prank(owner);
        tenorWrapper.engageEmergencyCutoff();

        (, bool tenorOk) = tenorWrapper.getRateByTenor(86400);
        assertFalse(tenorOk);

        uint256[] memory tenors = new uint256[](1);
        tenors[0] = 1 days;
        (, bool batchOk) = tenorWrapper.getRates(tenors);
        assertFalse(batchOk);
    }

    // ============ Access Control ============

    function test_OnlyOwner_QueueDownstream() public {
        vm.prank(nonOwner);
        vm.expectRevert();
        rateWrapper.queueDownstream(address(mock2));
    }

    function test_OnlyOwner_CancelPending() public {
        vm.prank(owner);
        rateWrapper.queueDownstream(address(mock2));
        vm.prank(nonOwner);
        vm.expectRevert();
        rateWrapper.cancelPendingDownstream();
    }

    function test_OnlyOwner_ActivateDownstream() public {
        vm.prank(owner);
        rateWrapper.queueDownstream(address(mock2));
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(nonOwner);
        vm.expectRevert();
        rateWrapper.activateDownstream();
    }

    function test_OnlyOwner_EngageCutoff() public {
        vm.prank(nonOwner);
        vm.expectRevert();
        rateWrapper.engageEmergencyCutoff();
    }

    function test_OnlyOwner_ReleaseCutoff() public {
        vm.prank(owner);
        rateWrapper.engageEmergencyCutoff();
        vm.prank(nonOwner);
        vm.expectRevert();
        rateWrapper.releaseEmergencyCutoff();
    }

    function test_OnlyOwner_LockPermanent() public {
        vm.prank(owner);
        rateWrapper.engageEmergencyCutoff();
        vm.prank(nonOwner);
        vm.expectRevert();
        rateWrapper.lockEmergencyCutoffPermanent();
    }

    // ============ Decimals stability across upgrade ============

    function test_Decimals_StableAcrossUpgrade() public {
        assertEq(rateWrapper.decimals(), 18);

        vm.prank(owner);
        rateWrapper.queueDownstream(address(mock2));
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        rateWrapper.activateDownstream();

        assertEq(rateWrapper.decimals(), 18);
    }

    // ============ Renounce Upgradability ============

    function test_Renounce_HappyPath() public {
        vm.prank(owner);
        vm.expectEmit(false, false, false, true);
        emit RenounceUpgradabilityQueued(block.timestamp + TIMELOCK);
        rateWrapper.queueRenounceUpgradability();

        assertEq(rateWrapper.pendingRenouncementActivation(), block.timestamp + TIMELOCK);
        assertFalse(rateWrapper.upgradabilityRenounced());

        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        vm.expectEmit(false, false, false, true);
        emit UpgradabilityRenounced();
        rateWrapper.activateRenounceUpgradability();

        assertTrue(rateWrapper.upgradabilityRenounced());
        assertEq(rateWrapper.pendingRenouncementActivation(), 0);
    }

    function test_Renounce_RevertsBeforeTimelockElapsed() public {
        vm.prank(owner);
        rateWrapper.queueRenounceUpgradability();
        vm.warp(block.timestamp + TIMELOCK - 1);

        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(BaseUpgradableOracleWrapper.TimelockNotElapsed.selector, block.timestamp + 1)
        );
        rateWrapper.activateRenounceUpgradability();
    }

    function test_Renounce_BlocksQueueDownstream() public {
        _renounce(rateWrapper);

        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.Renounced.selector);
        rateWrapper.queueDownstream(address(mock2));
    }

    function test_Renounce_BlocksActivateDownstream() public {
        // Queue a downstream first; then try to renounce (which strands the queued upgrade)
        vm.prank(owner);
        rateWrapper.queueDownstream(address(mock2));

        _renounce(rateWrapper);

        // Pending downstream was cleared by activateRenounceUpgradability
        assertEq(rateWrapper.pendingDownstream(), address(0));
        assertEq(rateWrapper.pendingDownstreamActivation(), 0);

        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.Renounced.selector);
        rateWrapper.activateDownstream();
    }

    function test_Renounce_StrandsInFlightDownstreamChange() public {
        vm.prank(owner);
        rateWrapper.queueDownstream(address(mock2));
        assertEq(rateWrapper.pendingDownstream(), address(mock2));

        // Renouncement should emit DownstreamCancelled for the stranded queue.
        vm.prank(owner);
        rateWrapper.queueRenounceUpgradability();
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        vm.expectEmit(true, false, false, true);
        emit DownstreamCancelled(address(mock2));
        rateWrapper.activateRenounceUpgradability();

        assertEq(rateWrapper.pendingDownstream(), address(0));
        assertEq(rateWrapper.pendingDownstreamActivation(), 0);
        // Active downstream unchanged
        assertEq(rateWrapper.downstream(), address(mock1));
    }

    function test_Renounce_BlocksEngageCutoff() public {
        _renounce(rateWrapper);

        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.Renounced.selector);
        rateWrapper.engageEmergencyCutoff();
    }

    function test_Renounce_BlocksReleaseCutoff() public {
        // Engage cutoff before renouncing — owner is choosing to retire wrapper into cutoff state.
        vm.prank(owner);
        rateWrapper.engageEmergencyCutoff();

        _renounce(rateWrapper);

        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.Renounced.selector);
        rateWrapper.releaseEmergencyCutoff();

        // Cutoff is permanently engaged — reads still surface isValid=false.
        (, bool ok) = rateWrapper.getRate();
        assertFalse(ok);
    }

    function test_Renounce_BlocksLockPermanent() public {
        vm.prank(owner);
        rateWrapper.engageEmergencyCutoff();

        _renounce(rateWrapper);

        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.Renounced.selector);
        rateWrapper.lockEmergencyCutoffPermanent();
    }

    function test_Renounce_BlocksCancelPendingDownstream() public {
        _renounce(rateWrapper);

        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.Renounced.selector);
        rateWrapper.cancelPendingDownstream();
    }

    function test_Renounce_BlocksCancelRenounceUpgradability() public {
        _renounce(rateWrapper);

        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.AlreadyRenounced.selector);
        rateWrapper.cancelRenounceUpgradability();
    }

    function test_Renounce_BlocksActivateRenounceUpgradability() public {
        _renounce(rateWrapper);

        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.AlreadyRenounced.selector);
        rateWrapper.activateRenounceUpgradability();
    }

    function test_Renounce_FreezesDownstreamReads() public {
        // Lock in mock1 forever.
        _renounce(rateWrapper);

        // mock1 still updates underlying value; reads pass through normally because the
        // wrapper is permanently pointed at it.
        mock1.setValue(0.42e18);
        (int256 r, bool ok) = rateWrapper.getRate();
        assertEq(r, 0.42e18);
        assertTrue(ok);
    }

    function test_Renounce_QueueAlreadyRenouncedReverts() public {
        _renounce(rateWrapper);

        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.AlreadyRenounced.selector);
        rateWrapper.queueRenounceUpgradability();
    }

    function test_Renounce_QueueAlreadyPendingReverts() public {
        vm.prank(owner);
        rateWrapper.queueRenounceUpgradability();

        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.ChangeAlreadyPending.selector);
        rateWrapper.queueRenounceUpgradability();
    }

    function test_Renounce_Cancel() public {
        vm.prank(owner);
        rateWrapper.queueRenounceUpgradability();

        vm.prank(owner);
        vm.expectEmit(false, false, false, true);
        emit RenounceUpgradabilityCancelled();
        rateWrapper.cancelRenounceUpgradability();

        assertEq(rateWrapper.pendingRenouncementActivation(), 0);

        // Owner can still upgrade after cancelling
        vm.prank(owner);
        rateWrapper.queueDownstream(address(mock2));
    }

    function test_Renounce_CancelRevertsNoPending() public {
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.NoPendingChange.selector);
        rateWrapper.cancelRenounceUpgradability();
    }

    function test_Renounce_ActivateRevertsNoPending() public {
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.NoPendingChange.selector);
        rateWrapper.activateRenounceUpgradability();
    }

    function test_OnlyOwner_QueueRenounce() public {
        vm.prank(nonOwner);
        vm.expectRevert();
        rateWrapper.queueRenounceUpgradability();
    }

    function test_OnlyOwner_CancelRenounce() public {
        vm.prank(owner);
        rateWrapper.queueRenounceUpgradability();
        vm.prank(nonOwner);
        vm.expectRevert();
        rateWrapper.cancelRenounceUpgradability();
    }

    function test_OnlyOwner_ActivateRenounce() public {
        vm.prank(owner);
        rateWrapper.queueRenounceUpgradability();
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(nonOwner);
        vm.expectRevert();
        rateWrapper.activateRenounceUpgradability();
    }

    // ============ Renounce Ownership (disabled) ============

    function test_RenounceOwnership_RevertsForOwner() public {
        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.RenounceOwnershipDisabled.selector);
        rateWrapper.renounceOwnership();

        // Ownership and the wrapper's own renouncement state are untouched.
        assertEq(rateWrapper.owner(), owner);
        assertFalse(rateWrapper.upgradabilityRenounced());
    }

    function test_RenounceOwnership_RevertsForNonOwner() public {
        vm.prank(nonOwner);
        vm.expectRevert(BaseUpgradableOracleWrapper.RenounceOwnershipDisabled.selector);
        rateWrapper.renounceOwnership();

        assertEq(rateWrapper.owner(), owner);
    }

    function test_RenounceOwnership_RevertsAfterUpgradabilityRenounced() public {
        // Even once upgradability is permanently renounced, ownership cannot be
        // orphaned — it remains transferable via the Ownable2Step handshake.
        _renounce(rateWrapper);

        vm.prank(owner);
        vm.expectRevert(BaseUpgradableOracleWrapper.RenounceOwnershipDisabled.selector);
        rateWrapper.renounceOwnership();

        assertEq(rateWrapper.owner(), owner);
    }

    function test_TransferOwnership_StillWorks() public {
        // The supported path: two-step transfer is unaffected by the renounce override.
        vm.prank(owner);
        rateWrapper.transferOwnership(nonOwner);
        vm.prank(nonOwner);
        rateWrapper.acceptOwnership();
        assertEq(rateWrapper.owner(), nonOwner);
    }

    // ============ Compounded-quote continuity on upgrade (check C) ============

    /// @dev A downstream upgrade that keeps the same quote type (simple → simple) activates.
    function test_Activate_AcceptsSameCompoundedFlag_SimpleToSimple() public {
        // tenorWrapper's current downstream is mock1 (compounded flag defaults to false).
        assertFalse(ICompoundedTenorQuote(address(tenorWrapper)).isCompoundedTenorQuote());
        // mock2 also simple.
        assertFalse(mock2.isCompoundedTenorQuote());

        vm.prank(owner);
        tenorWrapper.queueDownstream(address(mock2));
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        tenorWrapper.activateDownstream();
        assertEq(tenorWrapper.downstream(), address(mock2), "same-quote-type upgrade activated");
    }

    /// @dev A downstream upgrade that keeps the same quote type (compound → compound) activates.
    function test_Activate_AcceptsSameCompoundedFlag_CompoundToCompound() public {
        MockOracle a = new MockOracle();
        MockOracle b = new MockOracle();
        a.setValue(0.05e18);
        b.setValue(0.06e18);
        a.setCompoundedQuote(true);
        b.setCompoundedQuote(true);

        UpgradableTenorRateOracle w = new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(a), owner);
        assertTrue(ICompoundedTenorQuote(address(w)).isCompoundedTenorQuote());

        vm.prank(owner);
        w.queueDownstream(address(b));
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        w.activateDownstream();
        assertEq(w.downstream(), address(b), "compound->compound upgrade activated");
    }

    /// @dev Flipping the quote type simple → compound under a live wrapper is rejected: it would
    ///      retroactively change how every in-flight swap's fixed leg accrues.
    function test_Activate_RejectsFlip_SimpleToCompound() public {
        mock2.setCompoundedQuote(true); // current downstream (mock1) is simple

        vm.prank(owner);
        tenorWrapper.queueDownstream(address(mock2));
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        vm.expectRevert(UpgradableTenorRateOracle.CompoundedQuoteMismatch.selector);
        tenorWrapper.activateDownstream();
    }

    /// @dev Flipping the quote type compound → simple is likewise rejected.
    function test_Activate_RejectsFlip_CompoundToSimple() public {
        MockOracle compoundDs = new MockOracle();
        compoundDs.setValue(0.05e18);
        compoundDs.setCompoundedQuote(true);
        UpgradableTenorRateOracle w = new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(compoundDs), owner);

        MockOracle simpleDs = new MockOracle();
        simpleDs.setValue(0.06e18); // compounded flag defaults to false

        vm.prank(owner);
        w.queueDownstream(address(simpleDs));
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        vm.expectRevert(UpgradableTenorRateOracle.CompoundedQuoteMismatch.selector);
        w.activateDownstream();
    }

    /// @dev A downstream that does not implement ICompoundedTenorQuote reads as simple (false)
    ///      inside the check (try/catch), so upgrading between two such downstreams (both
    ///      effectively simple) still activates. The wrapper's PUBLIC isCompoundedTenorQuote()
    ///      would revert on these — the internal `_compoundedFlag` catches that and treats it as
    ///      false, matching the consuming valuation.
    function test_Activate_AcceptsUnimplementedInterface_TreatedAsSimple() public {
        PositionalBatchOracle a = new PositionalBatchOracle(); // no ICompoundedTenorQuote
        UpgradableTenorRateOracle w = new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(a), owner);

        PositionalBatchOracle b = new PositionalBatchOracle();
        vm.prank(owner);
        w.queueDownstream(address(b));
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        w.activateDownstream();
        assertEq(w.downstream(), address(b), "simple(unimplemented)->simple(unimplemented) activated");
    }

    /// @dev Recovery from a downstream that has gone fully dead on the capability getter is NOT
    ///      blocked: check (C) compares the replacement against the flag frozen at construction, not a
    ///      live read of the dead outgoing downstream. Under the earlier live-read design the dead
    ///      downstream read as false and blocked a healthy compound replacement (true != false).
    function test_Activate_CompoundRecovery_WhenCurrentDownstreamRevertsOnFlag() public {
        MockOracle deadish = new MockOracle();
        deadish.setValue(0.05e18);
        deadish.setCompoundedQuote(true); // compound at construction -> immutable frozen true
        UpgradableTenorRateOracle w = new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(deadish), owner);
        assertTrue(ICompoundedTenorQuote(address(w)).isCompoundedTenorQuote(), "frozen compound");

        // The current downstream now reverts on the capability getter (simulating a bricked contract).
        deadish.setCompoundedQuoteReverts(true);

        // A healthy compound replacement must still activate.
        MockOracle healthy = new MockOracle();
        healthy.setValue(0.06e18);
        healthy.setCompoundedQuote(true);

        vm.prank(owner);
        w.queueDownstream(address(healthy));
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        w.activateDownstream();

        assertEq(w.downstream(), address(healthy), "compound replacement activated despite dead flag getter");
        assertTrue(ICompoundedTenorQuote(address(w)).isCompoundedTenorQuote(), "still advertises compound");
    }

    /// @dev setRequiredTenors validates the CURRENT downstream via _validateDownstreamHealth, which
    ///      runs check (C). The `newDownstream != downstream` guard skips check (C) here (the
    ///      downstream isn't changing), so a current downstream that has gone dead ONLY on its flag
    ///      getter (still healthy on rates) does not block governance from updating required tenors.
    function test_setRequiredTenors_SucceedsWhenCurrentDownstreamRevertsOnFlag() public {
        MockOracle ds = new MockOracle();
        ds.setValue(0.05e18);
        ds.setCompoundedQuote(true); // compound at construction -> immutable frozen true
        UpgradableTenorRateOracle w = new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(ds), owner);

        // Downstream goes dead on the flag getter only (getRateByTenor/getRates still healthy).
        ds.setCompoundedQuoteReverts(true);

        uint256[] memory req = new uint256[](1);
        req[0] = 90 days;
        vm.prank(owner);
        w.setRequiredTenors(req); // must not revert on the redundant check (C)
        assertEq(w.requiredTenorsCount(), 1, "required tenors updated despite dead flag getter");
    }

    // ============ Cumulative Sign Gate (L-08) ============

    /// @dev A Cumulative-profile wrapper cannot be deployed around a downstream that is
    ///      currently reporting a negative rate: consumers of a Cumulative market reject
    ///      negative base quotes outright (E512), so the wrapper would be born unusable.
    function test_Construct_CumulativeProfileRejectsNegativeDownstream_L08() public {
        VariableDecimalsMockOracle neg = new VariableDecimalsMockOracle(18);
        neg.setRate(-0.05e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                BaseUpgradableOracleWrapper.NegativeDownstreamRate.selector, 1 days, -0.05e18
            )
        );
        new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(neg), owner);
    }

    /// @dev Spot/SpotCompound domains legitimately include negative rates (e.g. perp funding,
    ///      FixedRatePricingOracle downstreams) — a Spot-profile wrapper must deploy over and
    ///      forward a negative downstream untouched. Non-regression half of the sign gate.
    function test_Construct_SpotProfileForwardsNegativeDownstream_L08() public {
        VariableDecimalsMockOracle neg = new VariableDecimalsMockOracle(18);
        neg.setRate(-0.05e18);
        UpgradableTenorRateOracle w =
            new UpgradableTenorRateOracle(1 days, Types.RateConvention.SpotRate, address(neg), owner);

        (int256 r, bool ok) = w.getRateByTenor(1 days);
        assertEq(r, -0.05e18, "spot profile must forward the negative rate");
        assertTrue(ok);
        (r, ok) = w.getRate();
        assertEq(r, -0.05e18);
        assertTrue(ok);
    }

    /// @dev The finding's exact scenario: a fully interface-compatible, isValid=true downstream
    ///      reporting -5% passes every pre-fix health check and, once past the 3-day timelock,
    ///      would wedge every projected-rate consumer (E512) of the markets this wrapper backs.
    ///      Activation must reject it and keep the healthy downstream active.
    function test_Activate_RejectsNegativeDownstream_Cumulative_L08() public {
        VariableDecimalsMockOracle neg = new VariableDecimalsMockOracle(18);
        neg.setRate(-0.05e18);

        vm.prank(owner);
        tenorWrapper.queueDownstream(address(neg));
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                BaseUpgradableOracleWrapper.NegativeDownstreamRate.selector, 1 days, -0.05e18
            )
        );
        tenorWrapper.activateDownstream();

        assertEq(tenorWrapper.downstream(), address(mock1), "healthy downstream must remain active");
        (int256 r, bool ok) = tenorWrapper.getRateByTenor(1 days);
        assertEq(r, 0.05e18);
        assertTrue(ok);
    }

    /// @dev Negative only on a governance-required tenor (default tenor healthy): the (A)
    ///      coverage probe walks every required tenor, so the sign gate must fire there too.
    function test_Activate_RejectsNegativeRequiredTenor_L08() public {
        SignedTenorMockOracle healthy = new SignedTenorMockOracle();
        UpgradableTenorRateOracle w =
            new UpgradableTenorRateOracle(1 days, Types.RateConvention.Cumulative, address(healthy), owner);
        uint256[] memory req = new uint256[](1);
        req[0] = 30 days;
        vm.prank(owner);
        w.setRequiredTenors(req);

        SignedTenorMockOracle candidate = new SignedTenorMockOracle();
        candidate.setTenorRate(30 days, -1);

        vm.prank(owner);
        w.queueDownstream(address(candidate));
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                BaseUpgradableOracleWrapper.NegativeDownstreamRate.selector, 30 days, int256(-1)
            )
        );
        w.activateDownstream();
    }

    /// @dev Negative only at the (B) ordering-probe tenor (defaultTenor / 2): the sign gate
    ///      also covers the second single-tenor read the ordering probe validates against.
    function test_Activate_RejectsNegativeSecondTenorProbe_L08() public {
        SignedTenorMockOracle candidate = new SignedTenorMockOracle();
        candidate.setTenorRate(1 days / 2, -1);

        vm.prank(owner);
        tenorWrapper.queueDownstream(address(candidate));
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                BaseUpgradableOracleWrapper.NegativeDownstreamRate.selector, 1 days / 2, int256(-1)
            )
        );
        tenorWrapper.activateDownstream();
    }

    /// @dev Spot-profile wrappers accept a negative replacement — the gate is profile-keyed,
    ///      not global.
    function test_Activate_SpotProfileAcceptsNegativeDownstream_L08() public {
        VariableDecimalsMockOracle pos = new VariableDecimalsMockOracle(18);
        UpgradableTenorRateOracle w =
            new UpgradableTenorRateOracle(1 days, Types.RateConvention.SpotRate, address(pos), owner);

        VariableDecimalsMockOracle neg = new VariableDecimalsMockOracle(18);
        neg.setRate(-0.05e18);

        vm.prank(owner);
        w.queueDownstream(address(neg));
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        w.activateDownstream();

        (int256 r, bool ok) = w.getRateByTenor(1 days);
        assertEq(r, -0.05e18);
        assertTrue(ok);
    }

    /// @dev Runtime defense in depth: a downstream that flips negative POST-activation is
    ///      invalidated in the exact emergency-cutoff shape — (0,false) singles, zero-filled
    ///      isValid=false batch — never forwarded and never a revert, so `tryBaseRateOracle`'s
    ///      liquidation fallback stays alive while hard consumers surface E611.
    function test_Runtime_NegativeFlipReadsInvalid_Cumulative_L08() public {
        mock1.setValue(-1);

        (int256 r, bool ok) = tenorWrapper.getRateByTenor(1 days);
        assertEq(r, 0);
        assertFalse(ok);
        (r, ok) = tenorWrapper.getRate();
        assertEq(r, 0);
        assertFalse(ok);

        uint256[] memory tenors = new uint256[](2);
        tenors[0] = 1 days;
        tenors[1] = 30 days;
        (int256[] memory rates, bool batchOk) = tenorWrapper.getRates(tenors);
        assertEq(rates.length, 2, "invalid batch keeps the requested length");
        assertEq(rates[0], 0);
        assertEq(rates[1], 0);
        assertFalse(batchOk);
    }

    /// @dev Spot-profile runtime reads forward negatives untouched.
    function test_Runtime_NegativeFlipForwards_SpotProfile_L08() public {
        VariableDecimalsMockOracle ds = new VariableDecimalsMockOracle(18);
        UpgradableTenorRateOracle w =
            new UpgradableTenorRateOracle(1 days, Types.RateConvention.SpotRate, address(ds), owner);
        ds.setRate(-0.05e18);

        (int256 r, bool ok) = w.getRateByTenor(1 days);
        assertEq(r, -0.05e18);
        assertTrue(ok);

        uint256[] memory tenors = new uint256[](1);
        tenors[0] = 1 days;
        (int256[] memory rates, bool batchOk) = w.getRates(tenors);
        assertEq(rates[0], -0.05e18);
        assertTrue(batchOk);
    }

    /// @dev setRequiredTenors re-runs the full health probe against the live downstream, so it
    ///      also refuses to run while the downstream is reporting a negative Cumulative rate.
    function test_setRequiredTenors_RevertsAgainstNegativeDownstream_L08() public {
        mock1.setValue(-1);
        uint256[] memory req = new uint256[](1);
        req[0] = 30 days;
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                BaseUpgradableOracleWrapper.NegativeDownstreamRate.selector, 1 days, int256(-1)
            )
        );
        tenorWrapper.setRequiredTenors(req);
    }

    /// @dev Recovery drill (audit L-08 ask): live downstream flips negative → reads invalid
    ///      (same surface as the cutoff) → owner engages the cutoff → queues a healthy
    ///      replacement → after the 3-day timelock, releases the cutoff and activates →
    ///      reads are valid at the new rate.
    function test_Runtime_NegativeFlip_CutoffThenReplaceRecovers_L08() public {
        mock1.setValue(-1);
        (, bool ok) = tenorWrapper.getRateByTenor(1 days);
        assertFalse(ok, "negative flip reads invalid");

        vm.prank(owner);
        tenorWrapper.engageEmergencyCutoff();
        (, ok) = tenorWrapper.getRateByTenor(1 days);
        assertFalse(ok, "cutoff reads invalid: same surface");

        vm.prank(owner);
        tenorWrapper.queueDownstream(address(mock2));
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        tenorWrapper.releaseEmergencyCutoff();
        vm.prank(owner);
        tenorWrapper.activateDownstream();

        (int256 r, bool ok2) = tenorWrapper.getRateByTenor(1 days);
        assertEq(r, 0.07e18, "recovered at the replacement's rate");
        assertTrue(ok2);
    }

    /// @dev The profile is a public immutable — deploy artifacts and tooling can read it.
    function test_RateConventionGetter_L08() public {
        assertEq(uint8(tenorWrapper.rateConvention()), uint8(Types.RateConvention.Cumulative));
        VariableDecimalsMockOracle ds = new VariableDecimalsMockOracle(18);
        UpgradableTenorRateOracle spotW =
            new UpgradableTenorRateOracle(1 days, Types.RateConvention.SpotRate, address(ds), owner);
        assertEq(uint8(spotW.rateConvention()), uint8(Types.RateConvention.SpotRate));
    }

    /// @dev UpgradableRateOracle with requireNonNegative=true (risk-premium profile): a
    ///      negative replacement is rejected at activation. Tenor-less read → tenor 0 in the
    ///      error.
    function test_RateWrapper_RequireNonNegative_ActivateRejectsNegative_L08() public {
        UpgradableRateOracle w = new UpgradableRateOracle(true, address(mock1), owner);

        VariableDecimalsMockOracle neg = new VariableDecimalsMockOracle(18);
        neg.setRate(-0.05e18);

        vm.prank(owner);
        w.queueDownstream(address(neg));
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                BaseUpgradableOracleWrapper.NegativeDownstreamRate.selector, 0, -0.05e18
            )
        );
        w.activateDownstream();
    }

    /// @dev requireNonNegative runtime guard: negative reads are invalidated in the cutoff
    ///      shape. (The constructor deliberately does not probe — parity with the sided
    ///      premium wrapper, whose downstream may be unposted at deploy — so a negative
    ///      initial downstream simply reads invalid until it recovers.)
    function test_RateWrapper_RequireNonNegative_RuntimeReadsInvalid_L08() public {
        UpgradableRateOracle w = new UpgradableRateOracle(true, address(mock1), owner);
        mock1.setValue(-1);
        (int256 r, bool ok) = w.getRate();
        assertEq(r, 0);
        assertFalse(ok);
    }

    /// @dev requireNonNegative=false (signed profile, e.g. a Spot reference slot) forwards
    ///      negatives at runtime and accepts a negative replacement at activation.
    function test_RateWrapper_SignedProfile_ForwardsNegative_L08() public {
        mock1.setValue(-1);
        (int256 r, bool ok) = rateWrapper.getRate();
        assertEq(r, -1);
        assertTrue(ok, "signed-profile wrapper forwards negative reads");

        VariableDecimalsMockOracle neg = new VariableDecimalsMockOracle(18);
        neg.setRate(-0.05e18);
        vm.prank(owner);
        rateWrapper.queueDownstream(address(neg));
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        rateWrapper.activateDownstream();
        (r, ok) = rateWrapper.getRate();
        assertEq(r, -0.05e18);
        assertTrue(ok);
    }

    // ============ helpers ============

    function _renounce(BaseUpgradableOracleWrapper w) internal {
        vm.prank(owner);
        w.queueRenounceUpgradability();
        vm.warp(block.timestamp + TIMELOCK);
        vm.prank(owner);
        w.activateRenounceUpgradability();
    }
}
