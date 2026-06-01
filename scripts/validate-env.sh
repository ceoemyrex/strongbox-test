#!/usr/bin/env bash
# scripts/validate-env.sh — Check all required env vars are set and non-default
# Usage: bash scripts/validate-env.sh
# Run before docker compose up to catch misconfigurations early.

set -uo pipefail

ENV_FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.env"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
ERRORS=0

check_set() {
    local key="$1" val="$2" required="${3:-true}"
    if [ -z "$val" ]; then
        echo -e "${RED}✗ MISSING${NC}: $key"
        (( ERRORS++ ))
    else
        echo -e "${GREEN}✓${NC}: $key = ${val:0:8}..."
    fi
}

check_not_default() {
    local key="$1" val="$2" bad="$3"
    if [ "$val" = "$bad" ] || [[ "$val" == *"changeme"* ]]; then
        echo -e "${RED}✗ STILL DEFAULT${NC}: $key — please set a real value"
        (( ERRORS++ ))
    fi
}

check_numeric() {
    local key="$1" val="$2" min="$3" max="$4"
    if ! [[ "$val" =~ ^[0-9]+$ ]]; then
        echo -e "${RED}✗ NOT NUMERIC${NC}: $key = '$val'"
        (( ERRORS++ ))
    elif (( val < min || val > max )); then
        echo -e "${YELLOW}⚠ OUT OF RANGE${NC}: $key = $val (expected $min–$max)"
    fi
}

echo "StrongBox Environment Validator"
echo "Checking: $ENV_FILE"
echo "────────────────────────────────────────"

# Load .env
if [ -f "$ENV_FILE" ]; then
    set -a
    # shellcheck disable=SC1090
    source "$ENV_FILE"
    set +a
else
    echo -e "${RED}ERROR: .env not found at $ENV_FILE${NC}"
    echo "Run: bash scripts/gen-env.sh"
    exit 1
fi

echo ""
echo "── Required secrets ──────────────────────────────────────────────────────"
check_set "PG_PASSWORD"        "${PG_PASSWORD:-}"
check_not_default "PG_PASSWORD" "${PG_PASSWORD:-}" "changeme"

check_set "AUDIT_HMAC_SECRET"  "${AUDIT_HMAC_SECRET:-}"
check_not_default "AUDIT_HMAC_SECRET" "${AUDIT_HMAC_SECRET:-}" "changeme"

# Check AUDIT_HMAC_SECRET length (should be 64 hex chars = 32 bytes)
HMAC_LEN=${#AUDIT_HMAC_SECRET}
if (( HMAC_LEN < 32 )); then
    echo -e "${RED}✗ WEAK${NC}: AUDIT_HMAC_SECRET is only $HMAC_LEN chars — should be ≥64 hex chars"
    (( ERRORS++ ))
fi

echo ""
echo "── Election timing (ms) ──────────────────────────────────────────────────"
check_numeric "ELECTION_TIMEOUT_MIN_MS" "${ELECTION_TIMEOUT_MIN_MS:-150}"  50  1000
check_numeric "ELECTION_TIMEOUT_MAX_MS" "${ELECTION_TIMEOUT_MAX_MS:-300}" 100  2000
check_numeric "HEARTBEAT_INTERVAL_MS"   "${HEARTBEAT_INTERVAL_MS:-50}"      10   500

if (( ${ELECTION_TIMEOUT_MIN_MS:-150} >= ${ELECTION_TIMEOUT_MAX_MS:-300} )); then
    echo -e "${RED}✗ INVALID${NC}: ELECTION_TIMEOUT_MIN_MS must be < ELECTION_TIMEOUT_MAX_MS"
    (( ERRORS++ ))
fi

if (( ${HEARTBEAT_INTERVAL_MS:-50} >= ${ELECTION_TIMEOUT_MIN_MS:-150} )); then
    echo -e "${RED}✗ INVALID${NC}: HEARTBEAT_INTERVAL_MS must be < ELECTION_TIMEOUT_MIN_MS"
    (( ERRORS++ ))
fi

echo ""
echo "── Lease TTLs (seconds) ──────────────────────────────────────────────────"
check_numeric "LEASE_DEFAULT_TTL"    "${LEASE_DEFAULT_TTL:-3600}"    60   604800
check_numeric "LEASE_MAX_TTL"        "${LEASE_MAX_TTL:-86400}"       60  2592000
check_numeric "LEASE_REAPER_INTERVAL" "${LEASE_REAPER_INTERVAL:-5}"   1      300

if (( ${LEASE_DEFAULT_TTL:-3600} > ${LEASE_MAX_TTL:-86400} )); then
    echo -e "${RED}✗ INVALID${NC}: LEASE_DEFAULT_TTL must be ≤ LEASE_MAX_TTL"
    (( ERRORS++ ))
fi

echo ""
echo "── Dynamic Postgres TTLs (seconds) ──────────────────────────────────────"
check_numeric "DYNAMIC_LEASE_TTL"  "${DYNAMIC_LEASE_TTL:-3600}"   60  604800
check_numeric "DYNAMIC_MAX_TTL"    "${DYNAMIC_MAX_TTL:-14400}"    60  604800

echo ""
echo "── Auth ──────────────────────────────────────────────────────────────────"
check_numeric "AUTH_TOKEN_TTL" "${AUTH_TOKEN_TTL:-86400}" 60 2592000

echo ""
echo "────────────────────────────────────────"
if [ "$ERRORS" -eq 0 ]; then
    echo -e "${GREEN}✓ All checks passed — environment is valid${NC}"
    exit 0
else
    echo -e "${RED}✗ $ERRORS error(s) found — fix before deploying${NC}"
    exit 1
fi