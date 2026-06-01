#!/usr/bin/env bash
# lib/audit.sh — Tamper-evident audit log
#
# Each entry is a JSON line containing:
#   index, ts, token_id, op, path, result, prev_hash, hmac
#
# The HMAC covers: index + ts + token_id + op + path + result + prev_hash
# chained so any modification to any entry breaks all subsequent HMACs.
# HMAC key = $AUDIT_HMAC_SECRET (env var, never logged).

AUDIT_LOG="${DATA_DIR:-/data}/audit.log"
AUDIT_HMAC_SECRET="${AUDIT_HMAC_SECRET:-default-audit-secret-change-me}"

# Running state — updated in memory as entries are appended
_AUDIT_PREV_HASH=""
_AUDIT_INDEX=0

# ── Initialise audit subsystem ────────────────────────────────────────────────
audit_init() {
    mkdir -p "$(dirname "$AUDIT_LOG")"

    if [ ! -f "$AUDIT_LOG" ]; then
        # Write genesis entry
        local ts
        ts=$(date -u +%FT%TZ)
        local genesis_hash
        genesis_hash=$(crypto_sha256 "GENESIS:${NODE_ID:-node}:${ts}")

        local genesis_data="index=0|ts=${ts}|token=system|op=genesis|path=/|result=ok|prev_hash=0000000000000000"
        local genesis_hmac
        genesis_hmac=$(crypto_hmac_str "$AUDIT_HMAC_SECRET" "$genesis_data")

        jq -n \
            --arg ts "$ts" \
            --arg genesis_hmac "$genesis_hmac" \
            --arg genesis_hash "$genesis_hash" \
            '{"index":0,"ts":$ts,"token_id":"system","op":"genesis","path":"/","result":"ok","prev_hash":"0000000000000000","hmac":$genesis_hmac}' \
            >> "$AUDIT_LOG"

        _AUDIT_PREV_HASH="$genesis_hmac"
        _AUDIT_INDEX=1
    else
        # Resume from existing log
        _AUDIT_INDEX=$(wc -l < "$AUDIT_LOG")
        _AUDIT_PREV_HASH=$(tail -1 "$AUDIT_LOG" | jq -r '.hmac' 2>/dev/null || echo "")
    fi
}

# ── Append an audit entry ─────────────────────────────────────────────────────
# Usage: audit_append <token_id> <op> <path> <result>
audit_append() {
    local token_id="$1"
    local op="$2"
    local path="$3"
    local result="$4"

    local ts
    ts=$(date -u +%FT%TZ)

    local idx="$_AUDIT_INDEX"

    # Build HMAC input — covers all fields including chain link
    local hmac_input
    hmac_input="index=${idx}|ts=${ts}|token=${token_id}|op=${op}|path=${path}|result=${result}|prev_hash=${_AUDIT_PREV_HASH}"

    local hmac
    hmac=$(crypto_hmac_str "$AUDIT_HMAC_SECRET" "$hmac_input")

    # Write entry
    jq -n \
        --argjson index "$idx" \
        --arg ts "$ts" \
        --arg token_id "$token_id" \
        --arg op "$op" \
        --arg path "$path" \
        --arg result "$result" \
        --arg prev_hash "$_AUDIT_PREV_HASH" \
        --arg hmac "$hmac" \
        '{"index":$index,"ts":$ts,"token_id":$token_id,"op":$op,"path":$path,"result":$result,"prev_hash":$prev_hash,"hmac":$hmac}' \
        >> "$AUDIT_LOG"

    # Advance chain state
    _AUDIT_PREV_HASH="$hmac"
    (( _AUDIT_INDEX++ ))
}

# ── Query audit log ────────────────────────────────────────────────────────────
# Usage: audit_query [token_id_filter]
# Returns: JSON array of entries
audit_query() {
    local filter_token="${1:-}"

    [ -f "$AUDIT_LOG" ] || { echo "[]"; return; }

    if [ -n "$filter_token" ]; then
        jq -s --arg t "$filter_token" \
            '[.[] | select(.token_id == $t)] | [.[] | {ts,token_id,op,path,result}]' \
            "$AUDIT_LOG" 2>/dev/null || echo "[]"
    else
        jq -s '[.[] | {ts,token_id,op,path,result}]' "$AUDIT_LOG" 2>/dev/null || echo "[]"
    fi
}