#!/usr/bin/env python3
"""
lib/shamir.py — Shamir's Secret Sharing over GF(2^8)
Usage:
  python3 shamir.py split <hex_secret> <n> <k>   → JSON array of hex shares
  python3 shamir.py combine <json_shares_array>   → hex secret
"""

import sys
import json
import secrets
import re

# ── GF(2^8) arithmetic (irreducible poly: x^8 + x^4 + x^3 + x + 1 = 0x11b) ──

GF_MOD = 0x11b

def gf_add(a, b):
    return a ^ b

def gf_mul(a, b):
    """Multiply two elements in GF(2^8) using Russian peasant algorithm."""
    result = 0
    for _ in range(8):
        if b & 1:
            result ^= a
        hi = a & 0x80
        a = (a << 1) & 0xFF
        if hi:
            a ^= (GF_MOD & 0xFF)
        b >>= 1
    return result

def gf_pow(base, exp):
    result = 1
    for _ in range(exp):
        result = gf_mul(result, base)
    return result

def gf_inv(a):
    """Multiplicative inverse in GF(2^8) via extended Euclidean."""
    if a == 0:
        raise ValueError("No inverse for 0 in GF(2^8)")
    return gf_pow(a, 254)  # Fermat: a^(2^8 - 2) = a^-1

def gf_div(a, b):
    return gf_mul(a, gf_inv(b))

# ── Polynomial evaluation and interpolation ────────────────────────────────────

def poly_eval(coeffs, x):
    """Evaluate polynomial with coefficients over GF(2^8) at point x."""
    result = 0
    for c in reversed(coeffs):
        result = gf_add(gf_mul(result, x), c)
    return result

def lagrange_interpolate(x_vals, y_vals, x=0):
    """Lagrange interpolation over GF(2^8) — recover secret at x=0."""
    k = len(x_vals)
    secret = 0
    for i in range(k):
        num = 1
        den = 1
        for j in range(k):
            if i == j:
                continue
            num = gf_mul(num, gf_add(x, x_vals[j]))
            den = gf_mul(den, gf_add(x_vals[i], x_vals[j]))
        term = gf_mul(y_vals[i], gf_div(num, den))
        secret = gf_add(secret, term)
    return secret

# ── Split and combine ──────────────────────────────────────────────────────────

def split(secret_hex: str, n: int, k: int) -> list[str]:
    """
    Split a hex-encoded secret into n shares, any k of which reconstruct it.
    Returns list of hex-encoded shares in format "XX-YYYYYY..." (x-coord + y bytes).
    """
    secret_bytes = bytes.fromhex(secret_hex)
    length = len(secret_bytes)

    shares = [[] for _ in range(n)]
    x_coords = list(range(1, n + 1))  # x = 1..n (never 0)

    for byte in secret_bytes:
        # Generate random polynomial of degree k-1 with free term = secret_byte
        coeffs = [byte] + [secrets.randbelow(256) for _ in range(k - 1)]
        for i, x in enumerate(x_coords):
            shares[i].append(poly_eval(coeffs, x))

    # Encode each share as "hex_x:hex_bytes"
    result = []
    for i, share_bytes in enumerate(shares):
        x_hex = format(x_coords[i], '02x')
        y_hex = bytes(share_bytes).hex()
        result.append(f"{x_hex}:{y_hex}")

    return result

def combine(shares: list[str]) -> str:
    """
    Reconstruct secret from k or more hex-encoded shares.
    Each share format: "hex_x:hex_bytes"
    Returns hex-encoded secret.
    """
    parsed = []
    for s in shares:
        parts = s.split(':', 1)
        if len(parts) != 2:
            raise ValueError(f"Invalid share format: {s}")
        x = int(parts[0], 16)
        y = bytes.fromhex(parts[1])
        parsed.append((x, y))

    if not parsed:
        raise ValueError("No shares provided")

    length = len(parsed[0][1])
    if not all(len(p[1]) == length for p in parsed):
        raise ValueError("Share length mismatch")

    secret_bytes = []
    for byte_idx in range(length):
        x_vals = [p[0] for p in parsed]
        y_vals = [p[1][byte_idx] for p in parsed]
        secret_bytes.append(lagrange_interpolate(x_vals, y_vals))

    return bytes(secret_bytes).hex()

# ── CLI interface ──────────────────────────────────────────────────────────────

def main():
    if len(sys.argv) < 2:
        print("Usage: shamir.py split <hex_secret> <n> <k>", file=sys.stderr)
        print("       shamir.py combine '<json_array>'", file=sys.stderr)
        sys.exit(1)

    cmd = sys.argv[1]

    if cmd == "split":
        if len(sys.argv) != 5:
            print("Usage: shamir.py split <hex_secret> <n> <k>", file=sys.stderr)
            sys.exit(1)
        secret_hex = sys.argv[2]
        n = int(sys.argv[3])
        k = int(sys.argv[4])
        if k > n:
            print("Error: k must be <= n", file=sys.stderr)
            sys.exit(1)
        shares = split(secret_hex, n, k)
        print(json.dumps(shares))

    elif cmd == "combine":
        if len(sys.argv) != 3:
            print("Usage: shamir.py combine '<json_array>'", file=sys.stderr)
            sys.exit(1)
        shares = json.loads(sys.argv[2])
        secret_hex = combine(shares)
        print(secret_hex)

    else:
        print(f"Unknown command: {cmd}", file=sys.stderr)
        sys.exit(1)

if __name__ == "__main__":
    main()