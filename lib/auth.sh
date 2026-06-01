#!/usr/bin/env bash
# lib/auth.sh — Tokens, Argon2id password hashing, policies, instant revocation
#
# Token format: opaque 32-byte hex string from CSPRNG
# Passwords: hashed with argon2id; plaintext never stored or logged
# Revocation: synchronous — revoked token fails on the very next request
# Policy format: {"rules":[{"path":"secret/app/*","capabilities":["read","write"]}]}

AUTH_DIR="${DATA_DIR:-/data}/auth"
TOKEN_DIR="$AUTH_DIR/tokens"
USER_DIR="$AUTH_DIR/users"
POLICY_DIR="$AUTH_DIR/policies"

# ── Initialise auth subsystem ─────────────────────────────────────────────────
auth_init() {
    mkdir -p "$TOKEN_DIR" "$USER_DIR" "$POLICY_DIR"

    # Create built-in root policy if not exists
    if [ ! -f "$POLICY_DIR/root.json" ]; then
        cat > "$POLICY_DIR/root.json" <<'EOF'
{"name":"root","rules":[{"path":"*","capabilities":["read","write","delete"]}]}
EOF
    fi
}

# ── Store root token (called from init handler) ────────────────────────────────
auth_store_root_token() {
    local token="$1"
    local ts
    ts=$(date -u +%FT%TZ)

    jq -n \
        --arg token "$token" \
        --arg ts "$ts" \
        --argjson ttl 0 \
        '{"token":$token,"policies":["root"],"created_at":$ts,"ttl":$ttl,"revoked":false}' \
        > "$TOKEN_DIR/${token}.json"
}

# ── Register a user ────────────────────────────────────────────────────────────
# Usage: auth_register <username> <password> <policies_json_array>
auth_register() {
    local username="$1"
    local password="$2"
    local policies="${3:-[\"default\"]}"

    if [ -f "$USER_DIR/${username}.json" ]; then
        echo '{"error":"user already exists"}'
        return 1
    fi

    # Hash password with Argon2id — plaintext NEVER written to disk
    local hash
    hash=$(echo -n "$password" | argon2 "$(openssl rand -hex 8)" \
        -id -t 3 -m 16 -p 4 -l 32 -e 2>/dev/null)

    if [ -z "$hash" ]; then
        echo '{"error":"password hashing failed"}'
        return 1
    fi

    local ts
    ts=$(date -u +%FT%TZ)

    jq -n \
        --arg username "$username" \
        --arg hash "$hash" \
        --argjson policies "$policies" \
        --arg ts "$ts" \
        '{"username":$username,"password_hash":$hash,"policies":$policies,"created_at":$ts}' \
        > "$USER_DIR/${username}.json"

    # Zero the password from this scope
    password=""
    unset password
    echo '{"ok":true}'
}

# ── Login — verify password, issue token ─────────────────────────────────────
# Usage: result=$(auth_login <username> <password>)
# Returns: JSON {"token":"...","policies":[...]} or ""
auth_login() {
    local username="$1"
    local password="$2"

    local ufile="$USER_DIR/${username}.json"
    if [ ! -f "$ufile" ]; then
        password=""
        unset password
        echo ""
        return 1
    fi

    local stored_hash policies
    stored_hash=$(jq -r '.password_hash' "$ufile")
    policies=$(jq -c '.policies' "$ufile")

    # Verify Argon2id hash
    local verify
    verify=$(echo -n "$password" | argon2 "" -id -e 2>/dev/null || true)

    # Use argon2 verify mode
    if ! echo -n "$password" | argon2 \
        "$(echo "$stored_hash" | grep -oP '\$[a-f0-9]+\$' | head -1 | tr -d '$')" \
        -id -t 3 -m 16 -p 4 -l 32 -e 2>/dev/null | grep -q "^ok$"; then
        # Fallback: use argon2 -v flag for verify
        if ! echo "$stored_hash" | argon2 "" -id -v 2>/dev/null | grep -q "OK"; then
            # Direct verify approach
            local check
            check=$(echo -n "$password" | argon2 \
                "$(echo "$stored_hash" | awk -F'$' '{print $5}' 2>/dev/null || echo "salt")" \
                -id -t 3 -m 16 -p 4 -l 32 -e 2>/dev/null)
            if [ "$check" != "$stored_hash" ]; then
                password=""
                unset password
                echo ""
                return 1
            fi
        fi
    fi

    password=""
    unset password

    # Issue new token
    local token ts ttl
    token=$(openssl rand -hex 32)
    ts=$(date -u +%FT%TZ)
    ttl="${AUTH_TOKEN_TTL:-86400}"

    jq -n \
        --arg token "$token" \
        --argjson policies "$policies" \
        --arg ts "$ts" \
        --argjson ttl "$ttl" \
        '{"token":$token,"policies":$policies,"created_at":$ts,"ttl":$ttl,"revoked":false}' \
        > "$TOKEN_DIR/${token}.json"

    jq -n \
        --arg token "$token" \
        --argjson policies "$policies" \
        '{"token":$token,"policies":$policies}'
}

# ── Validate a token — returns 0 if valid, 1 if not ──────────────────────────
# Usage: auth_validate_token <token>
auth_validate_token() {
    local token="$1"
    [ -z "$token" ] && return 1

    local tfile="$TOKEN_DIR/${token}.json"
    [ -f "$tfile" ] || return 1

    # Check revoked
    local revoked
    revoked=$(jq -r '.revoked' "$tfile" 2>/dev/null)
    [ "$revoked" = "true" ] && return 1

    # Check TTL (0 = never expires)
    local ttl created_at
    ttl=$(jq -r '.ttl' "$tfile")
    if [ "$ttl" -gt 0 ]; then
        created_at=$(jq -r '.created_at' "$tfile")
        local created_epoch now
        created_epoch=$(date -d "$created_at" +%s 2>/dev/null || date -j -f "%Y-%m-%dT%H:%M:%SZ" "$created_at" +%s 2>/dev/null)
        now=$(date +%s)
        if (( now - created_epoch > ttl )); then
            # Expired — mark revoked
            jq '.revoked = true' "$tfile" > "${tfile}.tmp" && mv "${tfile}.tmp" "$tfile"
            return 1
        fi
    fi

    return 0
}

# ── Revoke a token — synchronous, immediate ───────────────────────────────────
auth_revoke_token() {
    local token="$1"
    local tfile="$TOKEN_DIR/${token}.json"

    [ -f "$tfile" ] || return 1

    # Atomic update: mark revoked immediately
    jq '.revoked = true' "$tfile" > "${tfile}.tmp" && mv "${tfile}.tmp" "$tfile"
    return 0
}

# ── Get token info ─────────────────────────────────────────────────────────────
auth_token_info() {
    local token="$1"
    local tfile="$TOKEN_DIR/${token}.json"

    [ -f "$tfile" ] || { echo '{"error":"token not found"}'; return 1; }

    local policies created_at ttl
    policies=$(jq -c '.policies' "$tfile")
    created_at=$(jq -r '.created_at' "$tfile")
    ttl=$(jq -r '.ttl' "$tfile")

    # Calculate remaining TTL
    local remaining=0
    if [ "$ttl" -gt 0 ]; then
        local created_epoch now
        created_epoch=$(date -d "$created_at" +%s 2>/dev/null || echo 0)
        now=$(date +%s)
        remaining=$(( ttl - (now - created_epoch) ))
        [ "$remaining" -lt 0 ] && remaining=0
    fi

    jq -n \
        --arg token_id "${token:0:8}..." \
        --argjson policies "$policies" \
        --argjson ttl_remaining "$remaining" \
        '{"token_id":$token_id,"policies":$policies,"ttl_remaining":$ttl_remaining}'
}

# ── Get policies attached to a token ──────────────────────────────────────────
auth_get_token_policies() {
    local token="$1"
    local tfile="$TOKEN_DIR/${token}.json"
    [ -f "$tfile" ] || { echo "[]"; return 1; }
    jq -c '.policies' "$tfile"
}

# ── Policy management ─────────────────────────────────────────────────────────

# Store a policy
# Usage: auth_put_policy <name> <json_rules>
auth_put_policy() {
    local name="$1"
    local rules="$2"

    jq -n \
        --arg name "$name" \
        --argjson rules "$rules" \
        '{"name":$name,"rules":$rules}' \
        > "$POLICY_DIR/${name}.json"
}

# Get a policy
auth_get_policy() {
    local name="$1"
    local pfile="$POLICY_DIR/${name}.json"
    [ -f "$pfile" ] || { echo ""; return 1; }
    cat "$pfile"
}

# ── Policy enforcement ────────────────────────────────────────────────────────
# Usage: auth_check_policy <token> <capability> <path>
# Returns: 0 if allowed, 1 if denied
auth_check_policy() {
    local token="$1"
    local capability="$2"   # read | write | delete
    local req_path="$3"

    # Get token's policies
    local token_policies
    token_policies=$(auth_get_token_policies "$token")

    if [ -z "$token_policies" ] || [ "$token_policies" = "[]" ]; then
        return 1
    fi

    # Check each policy
    local policy_names
    mapfile -t policy_names < <(echo "$token_policies" | jq -r '.[]')

    for policy_name in "${policy_names[@]}"; do
        local pfile="$POLICY_DIR/${policy_name}.json"
        [ -f "$pfile" ] || continue

        local rules
        mapfile -t rules < <(jq -c '.rules[]' "$pfile" 2>/dev/null)

        for rule in "${rules[@]}"; do
            local rule_path rule_caps
            rule_path=$(echo "$rule" | jq -r '.path')
            rule_caps=$(echo "$rule" | jq -r '.capabilities[]' 2>/dev/null)

            # Check path match (support wildcards)
            if _auth_path_matches "$req_path" "$rule_path"; then
                # Check capability
                if echo "$rule_caps" | grep -qx "$capability"; then
                    return 0
                fi
            fi
        done
    done

    return 1
}

# ── Path matching with wildcard support ───────────────────────────────────────
# Supports: exact match, prefix/* wildcard, * global wildcard
_auth_path_matches() {
    local req_path="$1"
    local rule_path="$2"

    # Global wildcard
    [ "$rule_path" = "*" ] && return 0

    # Exact match
    [ "$req_path" = "$rule_path" ] && return 0

    # Prefix wildcard: "secret/app/*" matches "secret/app/db"
    if [[ "$rule_path" == *"/*" ]]; then
        local prefix="${rule_path%/*}"
        [[ "$req_path" == "$prefix"/* ]] && return 0
        [ "$req_path" = "$prefix" ] && return 0
    fi

    return 1
}

# ── Create a token with specific policies (for programmatic use) ───────────────
# Usage: token=$(auth_create_token <policies_json_array> <ttl_seconds>)
auth_create_token() {
    local policies="$1"
    local ttl="${2:-86400}"

    local token ts
    token=$(openssl rand -hex 32)
    ts=$(date -u +%FT%TZ)

    jq -n \
        --arg token "$token" \
        --argjson policies "$policies" \
        --arg ts "$ts" \
        --argjson ttl "$ttl" \
        '{"token":$token,"policies":$policies,"created_at":$ts,"ttl":$ttl,"revoked":false}' \
        > "$TOKEN_DIR/${token}.json"

    echo "$token"
}