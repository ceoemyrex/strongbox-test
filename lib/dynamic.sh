#!/usr/bin/env bash
# lib/dynamic.sh — Dynamic PostgreSQL credential engine
#
# On read: CREATE ROLE with LOGIN + configured GRANTs → return credentials
# On expiry: REVOKE ALL + DROP ROLE
# DB unreachable: mark revocation_pending, retry with backoff (never silent drop)

PG_HOST="${PG_HOST:-postgres}"
PG_PORT="${PG_PORT:-5432}"
PG_DB="${PG_DB:-strongbox}"
PG_USER="${PG_USER:-sbadmin}"
PG_PASSWORD="${PG_PASSWORD:-}"
DYNAMIC_LEASE_TTL="${DYNAMIC_LEASE_TTL:-3600}"
DYNAMIC_MAX_TTL="${DYNAMIC_MAX_TTL:-14400}"

# ── Initialise dynamic subsystem ──────────────────────────────────────────────
dynamic_init() {
    : # No-op — PG connection details come from environment
}

# ── Run a psql command ────────────────────────────────────────────────────────
_psql() {
    PGPASSWORD="$PG_PASSWORD" psql \
        -h "$PG_HOST" \
        -p "$PG_PORT" \
        -U "$PG_USER" \
        -d "$PG_DB" \
        -v ON_ERROR_STOP=1 \
        -t -A -c "$1" 2>/dev/null
}

# ── Test DB connectivity ──────────────────────────────────────────────────────
dynamic_db_reachable() {
    PGPASSWORD="$PG_PASSWORD" pg_isready \
        -h "$PG_HOST" \
        -p "$PG_PORT" \
        -U "$PG_USER" \
        -d "$PG_DB" \
        -q 2>/dev/null
}

# ── Create a dynamic credential ───────────────────────────────────────────────
# Usage: result=$(dynamic_postgres_create <role_hint>)
# Returns: JSON {"username":"...","password":"..."} or ""
dynamic_postgres_create() {
    local role_hint="$1"

    if ! dynamic_db_reachable; then
        log_error "DYNAMIC: PostgreSQL unreachable at ${PG_HOST}:${PG_PORT}"
        echo ""
        return 1
    fi

    # Generate unique username and strong password
    local suffix ts_suffix
    suffix=$(openssl rand -hex 6)
    ts_suffix=$(date +%s)

    # Sanitize role_hint — only alphanumeric and underscore
    local safe_hint
    safe_hint=$(echo "$role_hint" | tr -cd '[:alnum:]_' | cut -c1-20)
    local username="sb_${safe_hint}_${suffix}"
    local password
    password=$(openssl rand -base64 24 | tr -d '/+=' | head -c 32)

    # Create the role in PostgreSQL
    if ! _psql "CREATE ROLE \"${username}\" WITH LOGIN PASSWORD '${password}' VALID UNTIL '$(date -u -d "+${DYNAMIC_LEASE_TTL} seconds" +%FT%TZ 2>/dev/null || date -u +%FT%TZ)';" ; then
        log_error "DYNAMIC: Failed to CREATE ROLE $username"
        password=""
        unset password
        echo ""
        return 1
    fi

    # Grant configured permissions
    _psql "GRANT CONNECT ON DATABASE \"${PG_DB}\" TO \"${username}\";" || true
    _psql "GRANT SELECT ON ALL TABLES IN SCHEMA public TO \"${username}\";" || true

    log_info "DYNAMIC: Created role $username"

    # Return credentials — password zeroed after this
    local result
    result=$(jq -n \
        --arg user "$username" \
        --arg pass "$password" \
        '{"username":$user,"password":$pass}')

    password=""
    unset password

    echo "$result"
}

# ── Revoke a dynamic credential ───────────────────────────────────────────────
# Usage: dynamic_revoke_credential <username>
# Returns: 0 on success, 1 on failure (DB unreachable)
dynamic_revoke_credential() {
    local username="$1"

    [ -z "$username" ] && return 0

    if ! dynamic_db_reachable; then
        log_error "DYNAMIC: DB unreachable — cannot revoke $username yet"
        return 1
    fi

    # Terminate active connections
    _psql "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '${username}';" || true

    # Revoke all privileges
    _psql "REVOKE ALL PRIVILEGES ON ALL TABLES IN SCHEMA public FROM \"${username}\";" || true
    _psql "REVOKE CONNECT ON DATABASE \"${PG_DB}\" FROM \"${username}\";" || true

    # Drop the role
    if _psql "DROP ROLE IF EXISTS \"${username}\";"; then
        log_info "DYNAMIC: Dropped role $username"
        return 0
    else
        log_error "DYNAMIC: Failed to DROP ROLE $username"
        return 1
    fi
}

# ── Check if a role exists in pg_roles ────────────────────────────────────────
dynamic_role_exists() {
    local username="$1"
    local result
    result=$(_psql "SELECT 1 FROM pg_roles WHERE rolname = '${username}'" 2>/dev/null)
    [ "$result" = "1" ]
}