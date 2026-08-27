// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import { SwapCore } from "../../contracts/SwapCore.sol";
import { Types } from "../../contracts/interfaces/Types.sol";

/// @notice Test-only SwapCore exposing internal bucket storage. Production keeps `buckets`
///         internal: the auto-getter for the 9-field struct costs ~150B of SwapCore's
///         EIP-170 headroom.
contract SwapCoreHarness is SwapCore {
    constructor(address admin_) SwapCore(admin_) {}

    function bucketAt(bytes32 marketId, uint256 bucketId) external view returns (Types.Bucket memory) {
        return buckets[marketId][bucketId];
    }

    /// @notice Test-only: seed the monotonic nonce so boundary tests can drive market/swap ID
    ///         generation up to the uint256 ceiling without looping 2^256 times. Production
    ///         SwapCore exposes no such setter; `globalNonce` is `internal` solely for this hook.
    function setGlobalNonce(uint256 n) external {
        globalNonce = n;
    }
}
