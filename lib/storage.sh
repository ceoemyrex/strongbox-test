#!/usr/bin/env bash
# lib/storage.sh — In-memory versioned secret store
#
# Storage Interface (swap this section for BoltDB/Redis in half a day):
# ┌─────────────────────────────────────────────────────────────────────┐
# │  storage_init                          → initialise store           │
# │  storage_put  <path> <json_data> <kek> → version number (int)       │
# │  storage_get  <path> [version]   <kek> → JSON data or ""            │
# │  storage_delete <path>                 → 0 on success               │
# │  storage_list [prefix]                 → newline-separated paths    │
# │  storage_exists <path>                 → 0 if exists, 1 if not      │
# └─────────────────────────────────────────────────────────────────────┘
#
# Internal format per path (in DATA_DIR/secrets/):
#   <path_encoded>/meta.json       → {"latest":N, "versions":[1,2,...]}
#   <path_encoded>/v<N>.json       → {"dek_wrapped":"...", "nonce":"...", "ct":"...", "version":N, "created_at":"..."}

STORAGE_BASE_DIR="${DATA_DIR:-/data}/secrets"

# ── Encode path to filesystem-safe name ───────────────────────────────────────
_storage_encode_path() {
    echo -n "$1" | sed 's|/|__|g' | sed 's|[^a-zA-Z0-9_.-]|_|g'
}

# ── Initialise storage ────────────────────────────────────────────────────────
storage_init() {
    mkdir -p "$STORAGE_BASE_DIR"
}

# ── Write a secret (creates new version) ──────────────────────────────────────
# Returns: version number
storage_put() {
    local path="$1"
    local json_data="$2"
    local kek="$3"

    local encoded
    encoded=$(_storage_encode_path "$path")
    local dir="$STORAGE_BASE_DIR/$encoded"
    mkdir -p "$dir"

    # Read current version
    local latest=0
    if [ -f "$dir/meta.json" ]; then
        latest=$(jq -r '.latest' "$dir/meta.json" 2>/dev/null || echo 0)
    fi
    local new_version=$(( latest + 1 ))

    # Generate a fresh DEK for this version
    local dek
    dek=$(crypto_gen_dek)

    # Encrypt the data
    local ct
    ct=$(crypto_encrypt_secret "$json_data" "$dek")

    # Wrap the DEK with the KEK
    local wrapped_dek
    wrapped_dek=$(crypto_wrap_dek "$dek" "$kek")

    # Zero the DEK immediately after use
    crypto_zero dek

    local ts
    ts=$(date -u +%FT%TZ)

    # Write version file
    jq -n \
        --arg ct "$ct" \
        --arg dek "$wrapped_dek" \
        --argjson ver "$new_version" \
        --arg ts "$ts" \
        '{"ct":$ct,"dek_wrapped":$dek,"version":$ver,"created_at":$ts}' \
        > "$dir/v${new_version}.json"

    # Update meta
    local versions_arr
    if [ -f "$dir/meta.json" ]; then
        versions_arr=$(jq ".versions + [$new_version]" "$dir/meta.json")
    else
        versions_arr="[$new_version]"
    fi

    jq -n \
        --argjson latest "$new_version" \
        --argjson versions "$versions_arr" \
        '{"latest":$latest,"versions":$versions}' \
        > "$dir/meta.json"

    echo "$new_version"
}

# ── Read a secret ─────────────────────────────────────────────────────────────
# Returns: decrypted JSON data or ""
storage_get() {
    local path="$1"
    local version="$2"   # optional — empty means latest
    local kek="$3"

    local encoded
    encoded=$(_storage_encode_path "$path")
    local dir="$STORAGE_BASE_DIR/$encoded"

    [ -d "$dir" ] || { echo ""; return 1; }
    [ -f "$dir/meta.json" ] || { echo ""; return 1; }

    # Resolve version
    if [ -z "$version" ]; then
        version=$(jq -r '.latest' "$dir/meta.json")
    fi

    local vfile="$dir/v${version}.json"
    [ -f "$vfile" ] || { echo ""; return 1; }

    local ct wrapped_dek
    ct=$(jq -r '.ct' "$vfile")
    wrapped_dek=$(jq -r '.dek_wrapped' "$vfile")

    # Unwrap DEK
    local dek
    dek=$(crypto_unwrap_dek "$wrapped_dek" "$kek")

    if [ -z "$dek" ]; then
        echo ""
        return 1
    fi

    # Decrypt
    local plaintext
    plaintext=$(crypto_decrypt_secret "$ct" "$dek")
    crypto_zero dek

    echo "$plaintext"
}

# ── Get metadata (version list) without decrypting ────────────────────────────
storage_get_meta() {
    local path="$1"

    local encoded
    encoded=$(_storage_encode_path "$path")
    local dir="$STORAGE_BASE_DIR/$encoded"

    [ -f "$dir/meta.json" ] || { echo "{}"; return 1; }
    cat "$dir/meta.json"
}

# ── Delete a secret (all versions) ───────────────────────────────────────────
storage_delete() {
    local path="$1"

    local encoded
    encoded=$(_storage_encode_path "$path")
    local dir="$STORAGE_BASE_DIR/$encoded"

    if [ -d "$dir" ]; then
        rm -rf "$dir"
        return 0
    fi
    return 1
}

# ── List paths (optionally filtered by prefix) ────────────────────────────────
storage_list() {
    local prefix="${1:-}"

    [ -d "$STORAGE_BASE_DIR" ] || return

    for dir in "$STORAGE_BASE_DIR"/*/; do
        [ -d "$dir" ] || continue
        local encoded
        encoded=$(basename "$dir")
        local path
        path=$(echo "$encoded" | sed 's|__|/|g')
        if [ -z "$prefix" ] || [[ "$path" == "$prefix"* ]]; then
            echo "$path"
        fi
    done
}

# ── Check existence ───────────────────────────────────────────────────────────
storage_exists() {
    local path="$1"
    local encoded
    encoded=$(_storage_encode_path "$path")
    [ -f "$STORAGE_BASE_DIR/$encoded/meta.json" ]
}