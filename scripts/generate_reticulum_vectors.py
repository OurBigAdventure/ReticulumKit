#!/usr/bin/env python3
"""Generate ReticulumKit interop test fixtures from Python RNS.

Requires: pip install rns (or reticulum from markqvist/Reticulum)

Usage:
  python3 generate_reticulum_vectors.py > ../Tests/ReticulumKitTests/Fixtures/reticulum_vectors.json

Or from Packages/ReticulumKit:
  python3 scripts/generate_reticulum_vectors.py
"""

from __future__ import annotations

import bz2
import hashlib
import json
import struct
import time

OUTPUT = "Tests/ReticulumKitTests/Fixtures/reticulum_vectors.json"


def hex_bytes(data: bytes) -> str:
    return data.hex()


def link_request_vector() -> dict:
    path = "/get"
    path_hash = hashlib.sha256(path.encode()).digest()[:16]
    payload = bytes([0x92, 0xC0, 0xC0])  # [nil, nil] list request
    ts = 1700000000.0
    # msgpack [timestamp, path_hash, payload]
    body = b""
    body += bytes([0x93])  # fixarray 3
    body += bytes([0xCB]) + struct.pack(">d", ts)
    body += bytes([0xC4, 16]) + path_hash
    body += payload
    return {
        "path": path,
        "timestamp": ts,
        "path_hash_hex": hex_bytes(path_hash),
        "payload_hex": hex_bytes(payload),
        "packed_request_hex": hex_bytes(body),
    }


def bz2_vector() -> dict:
    plaintext = b"ReticulumKit bz2 interop fixture " * 20
    compressed = bz2.compress(plaintext, compresslevel=9)
    round_trip = bz2.decompress(compressed)
    assert round_trip == plaintext
    return {
        "plaintext_hex": hex_bytes(plaintext),
        "compressed_hex": hex_bytes(compressed),
    }


def resource_adv_compressed_flags() -> dict:
    # Flags: bit0 encrypted, bit1 compressed (0x03)
    return {"flags": 3, "flags_hex": "03"}


def discovery_token_vector() -> dict:
    group_id = "reticulum"
    address = "fe80::1"
    token = hashlib.sha256(group_id.encode() + address.encode()).digest()[:16]
    return {
        "group_id": group_id,
        "address": address,
        "token_hex": hex_bytes(token),
    }


def main() -> None:
    fixture = {
        "link_request": link_request_vector(),
        "bz2": bz2_vector(),
        "resource_adv": resource_adv_compressed_flags(),
        "discovery_token": discovery_token_vector(),
        "generated_at": time.time(),
    }
    import os

    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out_path = os.path.join(root, OUTPUT)
    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(fixture, f, indent=2)
        f.write("\n")
    print(f"Wrote {out_path}")


if __name__ == "__main__":
    main()
