// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

/// @notice Chainlink aggregator stand-in for the spot-reference suites: configurable decimals,
///         round fields set one by one, and switches for the ways a real proxy can fail.
contract SpotMockAggregator {
    uint80 public roundId;
    uint80 public answeredInRound;
    int256 public answer;
    uint256 public updatedAt;
    uint8 internal _decimals;
    bool public decimalsReverts;
    bool public latestRoundReverts;

    constructor(uint8 decimals_) {
        _decimals = decimals_;
    }

    /// @dev A new round, answered in itself.
    function post(int256 answer_, uint256 updatedAt_) external {
        roundId++;
        answeredInRound = roundId;
        answer = answer_;
        updatedAt = updatedAt_;
    }

    /// @dev A new round that carries the previous round's answer (answeredInRound < roundId).
    function postCarriedOver(uint256 updatedAt_) external {
        roundId++;
        updatedAt = updatedAt_;
    }

    function setDecimals(uint8 decimals_) external {
        _decimals = decimals_;
    }

    function setDecimalsReverts(bool reverts_) external {
        decimalsReverts = reverts_;
    }

    function setLatestRoundReverts(bool reverts_) external {
        latestRoundReverts = reverts_;
    }

    function decimals() external view returns (uint8) {
        require(!decimalsReverts, "decimals unavailable");
        return _decimals;
    }

    function description() external pure returns (string memory) {
        return "SOFR";
    }

    function version() external pure returns (uint256) {
        return 4;
    }

    function getRoundData(uint80) external view returns (uint80, int256, uint256, uint256, uint80) {
        return latestRoundData();
    }

    function latestRoundData() public view returns (uint80, int256, uint256, uint256, uint80) {
        require(!latestRoundReverts, "no data present");
        return (roundId, answer, updatedAt, updatedAt, answeredInRound);
    }
}

/// @notice L2 sequencer uptime feed stand-in: answer 0 = up, 1 = down; startedAt = last status change.
contract SpotMockSequencerFeed {
    int256 public answer;
    uint256 public startedAt;
    bool public reverts;

    function set(int256 answer_, uint256 startedAt_) external {
        answer = answer_;
        startedAt = startedAt_;
    }

    function setReverts(bool reverts_) external {
        reverts = reverts_;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        require(!reverts, "sequencer feed unavailable");
        return (1, answer, startedAt, startedAt, 1);
    }
}
