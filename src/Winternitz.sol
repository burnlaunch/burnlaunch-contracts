// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title Winternitz one-time signatures (WOTS, w = 16) over keccak256
/// @notice Hash-based signatures: their security rests only on keccak256 being one-way, so a
///         quantum computer (which breaks ECDSA) does not break them. Each key signs ONE message.
/// @dev    n = 32 bytes, w = 16 (4-bit digits), 64 message digits + 3 checksum digits = 67 chains.
///         Chain step:  F(seed, i, j, x) = keccak256(seed ‖ uint8(i) ‖ uint8(j) ‖ x)   (66 bytes)
///         Public key:  keccak256(seed ‖ end_0 ‖ … ‖ end_66), where end_i = F^15 applied to secret_i.
///         Signature:   sig_i = F applied d_i times to secret_i (d_i = digit i of the digest).
///         Verify:      apply F (15 - d_i) more times to sig_i and rebuild the public key.
///         The checksum digits stop anyone from moving a digit up (which would forge a new message).
library Winternitz {
    uint256 internal constant CHAINS = 67;
    uint256 internal constant W = 15; // highest digit (w - 1)

    /// @param pkHash  committed public key (keccak256 of seed and the 67 chain ends)
    /// @param seed    public per-key seed (domain separation; part of the public key)
    /// @param digest  32-byte message hash that was signed
    /// @param sig     the 67 chain values
    function verify(bytes32 pkHash, bytes32 seed, bytes32 digest, bytes32[67] calldata sig) internal pure returns (bool) {
        bytes32[67] memory ends;
        uint256 checksum;
        uint256 m = uint256(digest);
        for (uint256 i; i < 64; ++i) {
            uint256 d = (m >> (252 - 4 * i)) & 15;
            checksum += W - d;
            ends[i] = _chain(seed, i, d, sig[i]);
        }
        // checksum (max 64 * 15 = 960) as three base-16 digits, most significant first
        ends[64] = _chain(seed, 64, (checksum >> 8) & 15, sig[64]);
        ends[65] = _chain(seed, 65, (checksum >> 4) & 15, sig[65]);
        ends[66] = _chain(seed, 66, checksum & 15, sig[66]);
        return keccak256(abi.encodePacked(seed, ends)) == pkHash;
    }

    /// @dev Applies F from position `start` up to position 15 (exclusive end), starting from x.
    function _chain(bytes32 seed, uint256 i, uint256 start, bytes32 x) private pure returns (bytes32 out) {
        assembly ("memory-safe") {
            let p := mload(0x40) // scratch beyond the free pointer; not allocated, not kept
            mstore(p, seed)
            mstore8(add(p, 32), i)
            for { let j := start } lt(j, 15) { j := add(j, 1) } {
                mstore8(add(p, 33), j)
                mstore(add(p, 34), x)
                x := keccak256(p, 66)
            }
            out := x
        }
    }
}
