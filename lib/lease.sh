#!/usr/bin/env bash
# lib/lease.sh — Leasing subsystem
#
# Lease states: active → expired → revoked
#                      → revocation_pending (DB unreachable) → revoked (after retry)
#
# Every secret read creates a lease. Dynamic leases trigger DB cleanup on expiry.

LEASE_DIR="${DATA_DIR:-/data}/leases"
LEASE_DEFAULT_TTL="${LEASE_DEFAULT_TTL:-3600}"
LEASE_MAX_TTL="${LEASE_MAX_TTL:-86400}"
LEASE_REAPER_INTERVAL="${LEASE_REAPER_INTERVAL:-5}"

# ── Initialise ────────────────────────────────────────────────────────────────
lease_init() {
    mkdir -p "$LEASE_DIR"
}

# ── Create a lease ─────────────────────────────────────────────────────────────
# Usage: lease_id=$(lease_create <path> <token_id> <ttl_seconds> <type: static|dynamic>)
lease_create() {
    local path="$1"
    local token_id="$2"
    local ttl="${3:-$LEASE_DEFAULT_TTL}"
    local type="${4:-static}"

    # Cap TTL at max
    (( ttl > LEASE_MAX_TTL )) && ttl=$LEASE_MAX_TTL

    local lease_id
    lease_id=$(openssl rand -hex 16)

    local ts now expires_at
    now=$(date +%s)
    ts=$(date -u +%FT%TZ)
    expires_at=$(date -u -d "@$(( now + ttl ))" +%FT%TZ 2>/dev/null || \
                 date -u -r  "$(( now + ttl ))" +%FT%TZ 2>/dev/null)

    jq -n \
        --arg id "$lease_id" \
        --arg path "$path" \
        --arg token_id "$token_id" \
        --argjson ttl "$ttl" \
        --argjson created "$now" \
        --arg created_at "$ts" \
        --arg expires_at "$expires_at" \
        --arg type "$type" \
        '{"id":$id,"path":$path,"token_id":$token_id,"ttl":$ttl,
          "created_epoch":$created,"created_at":$created_at,
          "expires_at":$expires_at,"type":$type,
          "state":"active","retry_count":0}' \
        > "$LEASE_DIR/${lease_id}.json"

    echo "$lease_id"
}

# ── Renew a lease ─────────────────────────────────────────────────────────────
# Usage: result=$(lease_renew <lease_id>)
lease_renew() {
    local lease_id="$1"
    local lfile="$LEASE_DIR/${lease_id}.json"

    [ -f "$lfile" ] || { echo ""; return 1; }

    local state
    state=$(jq -r '.state' "$lfile")

    # Cannot renew expired or revoked leases
    if [ "$state" != "active" ]; then
        echo ""
        return 1
    fi

    local created ttl new_expires now
    created=$(jq -r '.created_epoch' "$lfile")
    ttl=$(jq -r '.ttl' "$lfile")
    now=$(date +%s)

    # New expiry from now, but capped at max TTL from creation
    local max_expires=$(( created + LEASE_MAX_TTL ))
    local new_epoch=$(( now + ttl ))
    (( new_epoch > max_expires )) && new_epoch=$max_expires

    # If already past max — cannot renew
    if (( now >= max_expires )); then
        echo ""
        return 1
    fi

    local new_expires_str
    new_expires_str=$(date -u -d "@${new_epoch}" +%FT%TZ 2>/dev/null || \
                      date -u -r  "${new_epoch}"  +%FT%TZ 2>/dev/null)

    jq --arg exp "$new_expires_str" --argjson epoch "$new_epoch" \
        '.expires_at = $exp | .expires_epoch = $epoch' \
        "$lfile" > "${lfile}.tmp" && mv "${lfile}.tmp" "$lfile"

    local new_ttl=$(( new_epoch - now ))
    jq -n --argjson ttl "$new_ttl" --arg exp "$new_expires_str" \
        '{"new_ttl":$ttl,"expires_at":$exp}'
}

# ── Revoke a lease ────────────────────────────────────────────────────────────
lease_revoke() {
    local lease_id="$1"
    local lfile="$LEASE_DIR/${lease_id}.json"

    [ -f "$lfile" ] || return 1

    local type path
    type=$(jq -r '.type' "$lfile")
    path=$(jq -r '.path' "$lfile")

    if [ "$type" = "dynamic" ]; then
        # Revoke DB credentials
        local username
        username=$(jq -r '.dynamic_username // empty' "$lfile")
        if [ -n "$username" ]; then
            if ! dynamic_revoke_credential "$username"; then
                # Mark as pending — reaper will retry
                jq '.state = "revocation_pending"' "$lfile" \
                    > "${lfile}.tmp" && mv "${lfile}.tmp" "$lfile"
                return 0
            fi
        fi
    fi

    jq '.state = "revoked"' "$lfile" > "${lfile}.tmp" && mv "${lfile}.tmp" "$lfile"
    return 0
}

# ── Get lease info ─────────────────────────────────────────────────────────────
lease_get() {
    local lease_id="$1"
    local lfile="$LEASE_DIR/${lease_id}.json"
    [ -f "$lfile" ] || { echo ""; return 1; }
    cat "$lfile"
}

# ── Background reaper loop ────────────────────────────────────────────────────
# Runs every LEASE_REAPER_INTERVAL seconds
# Marks expired leases and triggers dynamic revocation with retry backoff
lease_reaper_loop() {
    while true; do
        sleep "$LEASE_REAPER_INTERVAL"
        _lease_reap
    done
}

_lease_reap() {
    local now
    now=$(date +%s)

    [ -d "$LEASE_DIR" ] || return

    for lfile in "$LEASE_DIR"/*.json; do
        [ -f "$lfile" ] || continue

        local state ttl created expires type lease_id
        state=$(jq -r '.state'         "$lfile" 2>/dev/null)
        ttl=$(jq -r '.ttl'             "$lfile" 2>/dev/null)
        created=$(jq -r '.created_epoch' "$lfile" 2>/dev/null)
        type=$(jq -r '.type'           "$lfile" 2>/dev/null)
        lease_id=$(jq -r '.id'         "$lfile" 2>/dev/null)

        case "$state" in

            "active")
                # Check if expired
                if (( now > created + ttl )); then
                    jq '.state = "expired"' "$lfile" \
                        > "${lfile}.tmp" && mv "${lfile}.tmp" "$lfile"

                    # Dynamic leases: begin revocation
                    if [ "$type" = "dynamic" ]; then
                        _lease_revoke_dynamic "$lfile"
                    fi
                fi
                ;;

            "revocation_pending")
                # Retry with exponential backoff
                local retry_count last_retry
                retry_count=$(jq -r '.retry_count // 0' "$lfile")
                last_retry=$(jq -r '.last_retry_epoch // 0' "$lfile")

                # Backoff: 2^retry_count * 5 seconds, max 300s
                local backoff=$(( 5 * (1 << retry_count) ))
                (( backoff > 300 )) && backoff=300

                if (( now - last_retry >= backoff )); then
                    local username
                    username=$(jq -r '.dynamic_username // empty' "$lfile")

                    if [ -n "$username" ] && dynamic_revoke_credential "$username"; then
                        jq '.state = "revoked"' "$lfile" \
                            > "${lfile}.tmp" && mv "${lfile}.tmp" "$lfile"
                        log_info "REAPER: Successfully revoked pending lease $lease_id"
                    else
                        # Increment retry counter
                        local new_retry=$(( retry_count + 1 ))
                        jq --argjson r "$new_retry" --argjson t "$now" \
                            '.retry_count = $r | .last_retry_epoch = $t' \
                            "$lfile" > "${lfile}.tmp" && mv "${lfile}.tmp" "$lfile"
                        log_info "REAPER: Retry $new_retry for lease $lease_id (next in ${backoff}s)"
                    fi
                fi
                ;;
        esac
    done
}

_lease_revoke_dynamic() {
    local lfile="$1"
    local username lease_id
    username=$(jq -r '.dynamic_username // empty' "$lfile")
    lease_id=$(jq -r '.id' "$lfile")

    [ -z "$username" ] && return 0

    if dynamic_revoke_credential "$username"; then
        jq '.state = "revoked"' "$lfile" \
            > "${lfile}.tmp" && mv "${lfile}.tmp" "$lfile"
        log_info "REAPER: Revoked dynamic credential $username (lease $lease_id)"
    else
        jq '.state = "revocation_pending" | .retry_count = 0 | .last_retry_epoch = 0' \
            "$lfile" > "${lfile}.tmp" && mv "${lfile}.tmp" "$lfile"
        log_info "REAPER: DB unreachable — lease $lease_id marked revocation_pending"
    fi
}