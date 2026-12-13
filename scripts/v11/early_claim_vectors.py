#!/usr/bin/env python3
"""early_claim_vectors.py - Ed25519 test vectors for failover::claim_parent_quorum.

Signs failover::early_claim_message(...) with the fixed test keys of
move/tests/early_claim_tests.move (private key k = 32 bytes of value k) and
prints the SIG constants to paste into that file. The same message layout is
built in Java by failover.EarlyClaim (plugin) - PluginEarlyClaimVectorTest
checks it against these vectors.

    python3 scripts/v11/early_claim_vectors.py <cluster-object-id>

The cluster id is the one early_claim_print_cluster_id prints.
"""
import struct
import sys

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

DOMAIN = b"sui-om2m/early-claim/v1"
PARENT = 0xBEEF
CANDIDATE = 0xC0FFEE
T0, LEASE, SIGNED_AT = 1_000_000, 1_200_000, 1_010_000
A4 = "0xa6ab0f1337bdb36bfd9733866e28f4aa0eec865a2bd8a4632f25456e5f02f0c7"


def addr(a):
    if isinstance(a, int):
        return a.to_bytes(32, "big")
    h = a[2:] if a.startswith("0x") else a
    return bytes.fromhex(h.rjust(64, "0"))


def message(cluster, epoch, parent, lease_expires_ms, candidate, signed_at_ms):
    return (DOMAIN + addr(cluster) + struct.pack("<Q", epoch) + addr(parent)
            + struct.pack("<Q", lease_expires_ms) + addr(candidate) + struct.pack("<Q", signed_at_ms))


def main():
    cluster = sys.argv[1]
    m = message(cluster, 0, PARENT, T0 + LEASE, CANDIDATE, SIGNED_AT)
    print("// message:", m.hex())
    for k in (1, 2, 3, 4):
        sig = Ed25519PrivateKey.from_private_bytes(bytes([k]) * 32).sign(m)
        print(f'    const SIG{k}: vector<u8> = x"{sig.hex()}";')
    other = message(cluster, 0, PARENT, T0 + LEASE, A4, SIGNED_AT)
    sig = Ed25519PrivateKey.from_private_bytes(bytes([1]) * 32).sign(other)
    print(f'    const SIG1_OTHER_CAND: vector<u8> = x"{sig.hex()}";')


if __name__ == "__main__":
    main()
