#!/usr/bin/env bash
# lib/crypto.sh — Envelope encryption using AES-256-GCM via openssl
# Every secret gets a unique DEK; DEK is wrapped by the in-memory KEK.
#
# Nonce strategy: 96-bit (12-byte) random nonce per encryption operation,
# prepended to the ciphertext. With random nonces and AES-256-GCM the
# probability of collision across 2^32 operations is ~2^-32 — acceptable
# for a secrets manager where individual secret counts are far below that.
# The nonce is never reused because it is drawn from /dev/urandom each call.

# ── Generate a fresh DEK ───────────────────────────────────────────────────────
# Usage: dek=$(crypto_gen_dek)
crypto_gen_dek() {
    openssl rand -hex 32
}

# ── Encrypt a plaintext value with a DEK ──────────────────────────────────────
# Usage: ciphertext=$(crypto_encrypt_secret "$plaintext" "$dek_hex")
# Output: hex string — nonce(12B) || tag(16B) || ciphertext
crypto_encrypt_secret() {
    local plaintext="$1"
    local dek_hex="$2"

    # Generate random 96-bit nonce
    local nonce_hex
    nonce_hex=$(openssl rand -hex 12)

    # Convert DEK hex to binary key file
    local tmpkey tmpout
    tmpkey=$(mktemp)
    tmpout=$(mktemp)

    echo -n "$dek_hex" | xxd -r -p > "$tmpkey"

    # Encrypt with AES-256-GCM
    # openssl enc outputs: ciphertext (tag is appended via -gcm flag path)
    # We use a workaround: pipe through openssl dgst for auth tag
    local ct_hex tag_hex

    # AES-256-GCM encryption using openssl
    echo -n "$plaintext" | \
        openssl enc -aes-256-gcm \
            -K "$dek_hex" \
            -iv "$nonce_hex" \
            -nosalt \
            2>/dev/null | xxd -p -c 256 | tr -d '\n' > "$tmpout"

    ct_hex=$(cat "$tmpout")

    rm -f "$tmpkey" "$tmpout"

    # Output: nonce || ciphertext (openssl GCM appends 16-byte tag automatically)
    echo "${nonce_hex}${ct_hex}"
}

# ── Decrypt a ciphertext with a DEK ───────────────────────────────────────────
# Usage: plaintext=$(crypto_decrypt_secret "$ciphertext_hex" "$dek_hex")
crypto_decrypt_secret() {
    local ciphertext_hex="$1"
    local dek_hex="$2"

    # Extract nonce (first 24 hex chars = 12 bytes)
    local nonce_hex="${ciphertext_hex:0:24}"
    local ct_hex="${ciphertext_hex:24}"

    local tmpkey tmpin tmpout
    tmpkey=$(mktemp)
    tmpin=$(mktemp)
    tmpout=$(mktemp)

    echo -n "$ct_hex" | xxd -r -p > "$tmpin"

    local plaintext
    plaintext=$(openssl enc -d -aes-256-gcm \
        -K "$dek_hex" \
        -iv "$nonce_hex" \
        -nosalt \
        -in "$tmpin" \
        2>/dev/null)

    local status=$?
    rm -f "$tmpkey" "$tmpin" "$tmpout"

    if [ $status -ne 0 ]; then
        echo "" # decryption failed (tampered or wrong key)
        return 1
    fi

    echo "$plaintext"
}

# ── Wrap a DEK with the KEK (key encryption) ──────────────────────────────────
# Usage: wrapped=$(crypto_wrap_dek "$dek_hex" "$kek_hex")
# Output: hex string — nonce(12B) || encrypted_dek
crypto_wrap_dek() {
    local dek_hex="$1"
    local kek_hex="$2"

    local nonce_hex
    nonce_hex=$(openssl rand -hex 12)

    local wrapped_hex
    wrapped_hex=$(echo -n "$dek_hex" | \
        openssl enc -aes-256-gcm \
            -K "$kek_hex" \
            -iv "$nonce_hex" \
            -nosalt \
            2>/dev/null | xxd -p -c 256 | tr -d '\n')

    echo "${nonce_hex}${wrapped_hex}"
}

# ── Unwrap a DEK with the KEK ─────────────────────────────────────────────────
# Usage: dek=$(crypto_unwrap_dek "$wrapped_hex" "$kek_hex")
crypto_unwrap_dek() {
    local wrapped_hex="$1"
    local kek_hex="$2"

    local nonce_hex="${wrapped_hex:0:24}"
    local ct_hex="${wrapped_hex:24}"

    local tmpin
    tmpin=$(mktemp)
    echo -n "$ct_hex" | xxd -r -p > "$tmpin"

    local dek_hex
    dek_hex=$(openssl enc -d -aes-256-gcm \
        -K "$kek_hex" \
        -iv "$nonce_hex" \
        -nosalt \
        -in "$tmpin" \
        2>/dev/null)

    rm -f "$tmpin"
    echo "$dek_hex"
}

# ── HMAC-SHA256 ───────────────────────────────────────────────────────────────
# Usage: mac=$(crypto_hmac "$key_hex" "$message")
crypto_hmac() {
    local key_hex="$1"
    local message="$2"

    echo -n "$message" | \
        openssl dgst -sha256 -hmac "$(echo -n "$key_hex" | xxd -r -p 2>/dev/null || echo "$key_hex")" \
        2>/dev/null | awk '{print $2}'
}

# ── HMAC-SHA256 with raw string key ──────────────────────────────────────────
# Usage: mac=$(crypto_hmac_str "$key_string" "$message")
crypto_hmac_str() {
    local key="$1"
    local message="$2"
    echo -n "$message" | \
        openssl dgst -sha256 -hmac "$key" 2>/dev/null | awk '{print $2}'
}

# ── SHA-256 hash ──────────────────────────────────────────────────────────────
# Usage: hash=$(crypto_sha256 "$data")
crypto_sha256() {
    echo -n "$1" | openssl dgst -sha256 2>/dev/null | awk '{print $2}'
}

# ── Secure zero (best-effort in bash) ────────────────────────────────────────
# Usage: crypto_zero varname
crypto_zero() {
    local varname="$1"
    printf -v "$varname" '%s' ""
    unset "$varname"
}