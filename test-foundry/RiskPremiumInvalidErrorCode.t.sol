// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { Utils } from "../contracts/lib/Utils.sol";
import { Errors } from "../contracts/lib/Errors.sol";

/// @notice I-15: Utils.getRiskPremiumOracleRate must report an invalid (isValid == false)
///         risk premium oracle answer with the risk-premium-specific selector E605 — the
///         same selector market creation (probeOraclesForMarketCreation) uses for the same
///         riskPremiumOracle.getRate() invalid flag — not the generic stale-oracle E610.
///         Negative premiums stay on E612, and the happy path stays WAD-normalized.
contract MockRiskPremiumRateOracle {
    int256 public rate;
    bool public valid;
    uint8 public dec;

    constructor(int256 _rate, bool _valid, uint8 _dec) {
        rate = _rate;
        valid = _valid;
        dec = _dec;
    }

    function getRate() external view returns (int256, bool) {
        return (rate, valid);
    }

    function decimals() external view returns (uint8) {
        return dec;
    }
}

contract RiskPremiumInvalidErrorCodeTest is Test {
    function test_invalidRiskPremium_revertsE605() public {
        MockRiskPremiumRateOracle oracle = new MockRiskPremiumRateOracle(0.02e18, false, 18);
        vm.expectRevert(Errors.E605.selector);
        Utils.getRiskPremiumOracleRate(address(oracle));
    }

    function test_negativeRiskPremium_revertsE612() public {
        MockRiskPremiumRateOracle oracle = new MockRiskPremiumRateOracle(-1, true, 18);
        vm.expectRevert(Errors.E612.selector);
        Utils.getRiskPremiumOracleRate(address(oracle));
    }

    function test_validRiskPremium_returnsWad() public {
        MockRiskPremiumRateOracle oracle = new MockRiskPremiumRateOracle(0.02e18, true, 18);
        assertEq(Utils.getRiskPremiumOracleRate(address(oracle)), 0.02e18, "valid premium passes through");
    }

    function test_unsetOracle_returnsZero() public view {
        assertEq(Utils.getRiskPremiumOracleRate(address(0)), 0, "unset oracle yields zero premium");
    }
}
