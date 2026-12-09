// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { RiskRateOracle } from "../contracts/oracles/RiskRateOracle.sol";
import { BaseTimelockedOracle } from "../contracts/oracles/BaseTimelockedOracle.sol";

/// @notice The contract's side of the cross-implementation `RiskPremiumUpdate` test vector
///         (`test-foundry/fixtures/risk_premium_update_vector.json`). Three signers of this payload
///         exist: this contract's verifier, the keeper (`packages/lambdas/keeper/risk_premium_update.ts`)
///         and Victory (`packages/lambdas/pricing_oracle_victory/output/kms_signer.py`). Each has a
///         test that asserts the same file, so none can drift from the contract unnoticed.
///
///         The contract is the source of truth. The real `RiskRateOracle` is deployed at the vector's
///         `verifyingContract` on the vector's chain id, and:
///           - every hash in the file is recomputed from the contract's own typehash and domain separator;
///           - the file's signature is what the test key signs over that digest;
///           - `postRiskPremiums` accepts that signature (or, for the negative-rate case, gets past
///             signature verification and stops at `NegativeRiskPremium`, which only a valid signature
///             can reach).
///
///         To regenerate after changing an input in the fixture (from packages/hardhat):
///           REGEN_RISK_PREMIUM_VECTOR=true forge test --match-path test-foundry/RiskPremiumUpdateVector.t.sol
///           cp test-foundry/results/risk_premium_update_vector.json test-foundry/fixtures/
///         then rerun this file, the keeper tests and the Victory test. A changed hash with unchanged
///         inputs means the contract's signing schema changed: both off-chain signers must follow.
contract RiskPremiumUpdateVectorTest is Test {
    string constant FIXTURE = "test-foundry/fixtures/risk_premium_update_vector.json";
    string constant REGEN_OUT = "test-foundry/results/risk_premium_update_vector.json";

    // The fixture's cases, by key.
    string constant ACCEPTED = "two_tenors";
    string constant NEGATIVE = "one_tenor_negative_lo_rate";

    /// Foundry default account 1 (a public test address). The oracle is its first deployment, so the
    /// oracle's address depends only on this address and nonce 0, never on the contract's bytecode.
    address constant DEPLOYER = 0x70997970C51812dc3A010C7d01b50e0d17dc79C8;

    // Wide enough for both cases; the negative floor lets a negative rate reach the sign check.
    uint256 constant MAX_AGE = 1 days;
    uint256 constant MAX_RATE_CHANGE = 1e18;
    int256 constant MAX_BOUND = 0.5e18;
    int256 constant MIN_BOUND = -0.1e18;
    int256 constant ABS_MAX = 2e18;
    int256 constant ABS_MIN = -1e18;
    uint256 constant MIN_INTERVAL = 1;

    struct Case {
        string path;
        uint256[] tenors;
        int256[] upRates;
        int256[] loRates;
        uint256 observedAt;
        uint256 deadline;
    }

    string json;
    uint256 signerPk;
    address signer;
    RiskRateOracle oracle;

    function setUp() public {
        json = vm.readFile(FIXTURE);
        signerPk = vm.parseUint(vm.parseJsonString(json, ".signer.privateKey"));
        signer = vm.parseJsonAddress(json, ".signer.address");
        assertEq(vm.addr(signerPk), signer, "signer.address is not signer.privateKey's address");
        vm.chainId(vm.parseJsonUint(json, ".domain.chainId"));
    }

    // ── Helpers ────────────────────────────────────────────────────────

    function _case(string memory name) internal view returns (Case memory c) {
        c.path = string.concat(".cases.", name);
        string[] memory tenors = vm.parseJsonStringArray(json, string.concat(c.path, ".tenors"));
        string[] memory up = vm.parseJsonStringArray(json, string.concat(c.path, ".upRates"));
        string[] memory lo = vm.parseJsonStringArray(json, string.concat(c.path, ".loRates"));
        c.tenors = new uint256[](tenors.length);
        c.upRates = new int256[](up.length);
        c.loRates = new int256[](lo.length);
        for (uint256 k = 0; k < tenors.length; k++) c.tenors[k] = vm.parseUint(tenors[k]);
        for (uint256 k = 0; k < up.length; k++) c.upRates[k] = vm.parseInt(up[k]);
        for (uint256 k = 0; k < lo.length; k++) c.loRates[k] = vm.parseInt(lo[k]);
        c.observedAt = vm.parseUint(vm.parseJsonString(json, string.concat(c.path, ".observedAt")));
        c.deadline = vm.parseUint(vm.parseJsonString(json, string.concat(c.path, ".deadline")));
    }

    /// Deploys the real oracle with the case's tenors as its buckets and the test key as sole signer,
    /// then moves the clock to the case's observation time.
    function _deployFor(Case memory c) internal {
        address[] memory signers = new address[](1);
        signers[0] = signer;
        vm.prank(DEPLOYER);
        oracle = new RiskRateOracle(
            "vector", MAX_AGE, MAX_RATE_CHANGE, MAX_BOUND, MIN_BOUND, ABS_MAX, ABS_MIN,
            MIN_INTERVAL, c.tenors, signers, 1, true
        );
        vm.warp(c.observedAt);
    }

    function _structHash(Case memory c) internal view returns (bytes32) {
        return keccak256(abi.encode(
            oracle.RISK_PREMIUM_UPDATE_TYPEHASH(),
            c.deadline,
            c.observedAt,
            keccak256(abi.encodePacked(c.tenors)),
            keccak256(abi.encodePacked(c.upRates)),
            keccak256(abi.encodePacked(c.loRates))
        ));
    }

    function _digest(Case memory c) internal view returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", oracle.domainSeparator(), _structHash(c)));
    }

    function _testKeySignature(bytes32 digest) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _vectorSignatures(Case memory c) internal view returns (bytes[] memory sigs) {
        sigs = new bytes[](1);
        sigs[0] = vm.parseJsonBytes(json, string.concat(c.path, ".signature"));
    }

    function _caseNames() internal view returns (string[] memory) {
        return vm.parseJsonKeys(json, ".cases");
    }

    // ── The file's hashes are the contract's ───────────────────────────

    function test_vector_domainAndTypehashAreTheContracts() public {
        _deployFor(_case(ACCEPTED));

        assertEq(address(oracle), vm.parseJsonAddress(json, ".domain.verifyingContract"), "verifyingContract");
        assertEq(
            keccak256(bytes(vm.parseJsonString(json, ".typeString"))),
            oracle.RISK_PREMIUM_UPDATE_TYPEHASH(),
            "typeString does not hash to the contract's typehash"
        );
        assertEq(vm.parseJsonBytes32(json, ".typeHash"), oracle.RISK_PREMIUM_UPDATE_TYPEHASH(), "typeHash");
        assertEq(vm.parseJsonBytes32(json, ".domainSeparator"), oracle.domainSeparator(), "domainSeparator");

        (, string memory name, string memory version, uint256 chainId, address verifyingContract,,) =
            oracle.eip712Domain();
        assertEq(name, vm.parseJsonString(json, ".domain.name"), "domain.name");
        assertEq(version, vm.parseJsonString(json, ".domain.version"), "domain.version");
        assertEq(chainId, vm.parseJsonUint(json, ".domain.chainId"), "domain.chainId");
        assertEq(verifyingContract, address(oracle), "domain.verifyingContract");
    }

    function test_vector_everyCaseHashAndSignatureIsTheContracts() public {
        string[] memory names = _caseNames();
        assertEq(names.length, 2, "a new case needs its own contract-outcome test below");
        _deployFor(_case(ACCEPTED)); // the domain does not depend on the buckets

        for (uint256 i = 0; i < names.length; i++) {
            Case memory c = _case(names[i]);
            string memory p = c.path;
            assertEq(
                vm.parseJsonBytes32(json, string.concat(p, ".tenorsHash")), keccak256(abi.encodePacked(c.tenors)), "tenorsHash"
            );
            assertEq(
                vm.parseJsonBytes32(json, string.concat(p, ".upRatesHash")), keccak256(abi.encodePacked(c.upRates)), "upRatesHash"
            );
            assertEq(
                vm.parseJsonBytes32(json, string.concat(p, ".loRatesHash")), keccak256(abi.encodePacked(c.loRates)), "loRatesHash"
            );
            assertEq(vm.parseJsonBytes32(json, string.concat(p, ".structHash")), _structHash(c), "structHash");
            assertEq(vm.parseJsonBytes32(json, string.concat(p, ".digest")), _digest(c), "digest");
            // RFC 6979: the same key and digest give the same signature in every implementation.
            assertEq(_vectorSignatures(c)[0], _testKeySignature(_digest(c)), "signature");
        }
    }

    // ── The contract's verdict on the file's signatures ────────────────

    function test_twoTenors_contractAcceptsTheVectorSignature() public {
        Case memory c = _case(ACCEPTED);
        assertEq(vm.parseJsonString(json, string.concat(c.path, ".contractOutcome")), "accepted");
        _deployFor(c);

        oracle.postRiskPremiums(c.tenors, c.upRates, c.loRates, c.observedAt, c.deadline, _vectorSignatures(c));

        assertEq(oracle.lastObservedAt(), c.observedAt, "lastObservedAt");
        for (uint256 k = 0; k < c.tenors.length; k++) {
            (int256 up, int256 lo, uint256 updatedAt) = oracle.riskPremiums(c.tenors[k]);
            assertEq(up, c.upRates[k], "stored up rate");
            assertEq(lo, c.loRates[k], "stored lo rate");
            assertEq(updatedAt, c.observedAt, "stored observation time");
        }
    }

    /// A negative rate is refused, but only AFTER the signature check: reaching `NegativeRiskPremium`
    /// proves the contract recovered an authorised signer from the file's signature over int256 values
    /// packed in two's complement.
    function test_negativeLoRate_vectorSignatureVerifies() public {
        Case memory c = _case(NEGATIVE);
        assertEq(vm.parseJsonString(json, string.concat(c.path, ".contractOutcome")), "NegativeRiskPremium");
        _deployFor(c);

        vm.expectRevert(
            abi.encodeWithSelector(RiskRateOracle.NegativeRiskPremium.selector, c.tenors[0], c.loRates[0])
        );
        oracle.postRiskPremiums(c.tenors, c.upRates, c.loRates, c.observedAt, c.deadline, _vectorSignatures(c));
    }

    /// The control for both tests above: the same signatures over a payload that differs in one signed
    /// field recover some other address and stop at the signature check.
    function test_vectorSignatureDoesNotCoverAChangedField() public {
        Case memory c = _case(ACCEPTED);
        _deployFor(c);
        bytes[] memory sigs = _vectorSignatures(c);

        vm.expectPartialRevert(BaseTimelockedOracle.UnauthorizedSigner.selector);
        oracle.postRiskPremiums(c.tenors, c.upRates, c.loRates, c.observedAt, c.deadline + 1, sigs);

        vm.expectPartialRevert(BaseTimelockedOracle.UnauthorizedSigner.selector);
        oracle.postRiskPremiums(c.tenors, c.loRates, c.upRates, c.observedAt, c.deadline, sigs);
    }

    // ── Regeneration ───────────────────────────────────────────────────

    /// Rewrites every generated value from the contract into `REGEN_OUT` (the one directory Foundry may
    /// write to). Skipped unless REGEN_RISK_PREMIUM_VECTOR=true; see the header for the full command.
    function test_regenerateVector() public {
        if (!vm.envOr("REGEN_RISK_PREMIUM_VECTOR", false)) {
            vm.skip(true);
            return;
        }
        vm.createDir("test-foundry/results", true);
        vm.writeFile(REGEN_OUT, json);

        string[] memory names = _caseNames();
        _deployFor(_case(ACCEPTED));
        _write(".domain.verifyingContract", vm.toString(address(oracle)));
        _write(".typeHash", vm.toString(oracle.RISK_PREMIUM_UPDATE_TYPEHASH()));
        _write(".domainSeparator", vm.toString(oracle.domainSeparator()));
        for (uint256 i = 0; i < names.length; i++) {
            Case memory c = _case(names[i]);
            _write(string.concat(c.path, ".tenorsHash"), vm.toString(keccak256(abi.encodePacked(c.tenors))));
            _write(string.concat(c.path, ".upRatesHash"), vm.toString(keccak256(abi.encodePacked(c.upRates))));
            _write(string.concat(c.path, ".loRatesHash"), vm.toString(keccak256(abi.encodePacked(c.loRates))));
            _write(string.concat(c.path, ".structHash"), vm.toString(_structHash(c)));
            _write(string.concat(c.path, ".digest"), vm.toString(_digest(c)));
            _write(string.concat(c.path, ".signature"), vm.toString(_testKeySignature(_digest(c))));
        }
    }

    function _write(string memory key, string memory value) internal {
        vm.writeJson(string.concat('"', value, '"'), REGEN_OUT, key);
    }
}
