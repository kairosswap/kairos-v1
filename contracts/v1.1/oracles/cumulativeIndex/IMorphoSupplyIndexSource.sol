// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.34;

/// @title IMorphoSupplyIndexSource
/// @notice Type marker for a *ratcheted Morpho supply* cumulative-index source, i.e.
///         `CumulativeIndexSupplyMorpho`. Advertised via ERC-165 and used by the two
///         Morpho base-rate oracles to discriminate a supply source from a borrow one at
///         construction: `MorphoSupplyBaseRateV1` requires it, `MorphoBaseRateV1` rejects it.
/// @dev Why this exists. Both Morpho index adapters expose `marketId()`, so the base-rate
///      constructor's `source.marketId() == marketId` binding cannot tell them apart — a
///      supply source wired into the borrow oracle passes every constructor check and then
///      quotes the wrong leg at `isValid = true`. That mis-wire used to be caught on the read
///      path by `MorphoBaseRateV1`'s `_realizedSpotCc` high-water guard, which tripped on the
///      supply index's rollbacks under bad debt. Ratcheting the supply adapter removed those
///      rollbacks, so the guard no longer detects it. This marker is the replacement, and it
///      is strictly better: it fails at deploy time rather than on the first write-down, and
///      it covers the reverse mis-wire (a borrow source in the supply oracle) too.
///
///      Both members are declared here rather than inheriting `IPokeable` so the ERC-165 id is
///      the XOR of the two selectors — a compound value distinct from `type(IPokeable).interfaceId`
///      and from any other marker. An interface with no functions would have id `0x00000000`,
///      which collides with every other empty marker and is the value a caller probing with
///      zero gets back, so the marker must carry real surface.
///
///      The surface is the supply adapter's own: `liveShareRatio()` is share-based and exists
///      only on the Morpho supply adapter, and `poke()` is what the supply base-rate oracle
///      calls to checkpoint the source before recording its value. The borrow adapter has
///      neither, so it fails the probe on both members.
interface IMorphoSupplyIndexSource {
    /// @notice Crystallizes the live index into the committed checkpoint and re-anchors.
    /// @dev Permissionless and never reverts. A consumer that records this source's value
    ///      MUST call this first — between pokes the reported index carries growth the
    ///      checkpoint has not absorbed, which a write-down nets away.
    function poke() external;

    /// @notice Raw Morpho supply share ratio (RAY), projection included — the total-return
    ///         measure the adapter strips losses out of. Monitoring only; not the index.
    function liveShareRatio() external view returns (uint256 ratio, bool isValid);
}
