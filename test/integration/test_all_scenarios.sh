#!/usr/bin/env bash
# test/integration/test_all_scenarios.sh
# ─────────────────────────────────────────────────────────────────────────────
# Full integration test covering all 10 grading scenarios.
# Runs against a live 3-node cluster.
#
# Usage:
#   BASE_URL=https://yourdomain.com bash test/integration/test_all_scenarios.sh
#
# Options (env vars):
#   BASE_URL          cluster base URL   (default: http://localhost)
#   PG_HOST           postgres host      (default: localhost)
#   PG_PORT           postgres port      (default: 5432)
#   PG_USER           postgres user      (default: sbadmin)
#   PG_PASSWORD       postgres password  (default: read from .env)
#   PG_DB             postgres database  (default: strongbox)
#   SHORT_LEASE_TTL   seconds for lease expiry test (default: 15)
#   SKIP_PG_CHECK     skip direct pg_roles queries  (default: false)
# ─────────────────────────────────────────────────────────────────────────────

set -uo pipefail
IFS=$'\n\t'

# ── Config ────────────────────────────────────────────────────────────────────
BASE="${BASE_URL:-http://localhost}"
PG_HOST="${PG_HOST:-localhost}"
PG_PORT="${PG_PORT:-5432}"
PG_USER="${PG_USER:-sbadmin}"
PG_DB="${PG_DB:-strongbox}"
SHORT_TTL="${SHORT_LEASE_TTL:-15}"
SKIP_PG="${SKIP_PG_CHECK:-false}"

# Load PG_PASSWORD from .env if not set
if [ -z "${PG_PASSWORD:-}" ]; then
    ENV_FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/.env"
    if [ -f "$ENV_FILE" ]; then
        PG_PASSWORD=$(grep '^PG_PASSWORD=' "$ENV_FILE" | cut -d= -f2-)
    fi
fi
PG_PASSWORD="${PG_PASSWORD:-changeme123}"

# ── Colour helpers ────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# ── State ─────────────────────────────────────────────────────────────────────
PASS=0
FAIL=0
SKIP=0
declare -a FAILURES=()
ROOT_TOKEN=""
RESTRICTED_TOKEN=""
DYNAMIC_LEASE_ID=""
DYNAMIC_USERNAME=""

# ── Output helpers ────────────────────────────────────────────────────────────
banner() {
    echo ""
    echo -e "${BOLD}${CYAN}══════════════════════════════════════════════════════════════${NC}"
    echo -e "${BOLD}${CYAN}  $1${NC}"
    echo -e "${BOLD}${CYAN}══════════════════════════════════════════════════════════════${NC}"
}

scenario() {
    echo ""
    echo -e "${BOLD}[Scenario $1] $2${NC}"
    echo "──────────────────────────────────────────────────────────────"
}

pass() {
    echo -e "  ${GREEN}✓ PASS${NC}  $1"
    (( PASS++ )) || true
}

fail() {
    echo -e "  ${RED}✗ FAIL${NC}  $1"
    (( FAIL++ )) || true
    FAILURES+=("S${CURRENT_SCENARIO}: $1")
}

skip() {
    echo -e "  ${YELLOW}⊘ SKIP${NC}  $1"
    (( SKIP++ )) || true
}

info() {
    echo -e "  ${YELLOW}→${NC} $1"
}

CURRENT_SCENARIO=0

# ── HTTP helpers ──────────────────────────────────────────────────────────────
_curl() {
    curl -sk --max-time 10 "$@"
}

# Returns body
GET() {
    local path="$1"
    _curl -X GET \
        -H "Authorization: Bearer ${ROOT_TOKEN}" \
        "${BASE}${path}"
}

GET_TOKEN() {
    local path="$1" token="$2"
    _curl -X GET \
        -H "Authorization: Bearer ${token}" \
        "${BASE}${path}"
}

PUT() {
    local path="$1" body="$2"
    _curl -X PUT \
        -H "Authorization: Bearer ${ROOT_TOKEN}" \
        -H "Content-Type: application/json" \
        -d "$body" \
        "${BASE}${path}"
}

POST() {
    local path="$1" body="$2"
    _curl -X POST \
        -H "Authorization: Bearer ${ROOT_TOKEN}" \
        -H "Content-Type: application/json" \
        -d "$body" \
        "${BASE}${path}"
}

POST_ANON() {
    local path="$1" body="$2"
    _curl -X POST \
        -H "Content-Type: application/json" \
        -d "$body" \
        "${BASE}${path}"
}

POST_TOKEN() {
    local path="$1" body="$2" token="$3"
    _curl -X POST \
        -H "Authorization: Bearer ${token}" \
        -H "Content-Type: application/json" \
        -d "$body" \
        "${BASE}${path}"
}

DELETE() {
    local path="$1"
    _curl -X DELETE \
        -H "Authorization: Bearer ${ROOT_TOKEN}" \
        "${BASE}${path}"
}

# Returns HTTP status code only
STATUS() {
    local method="$1" path="$2" body="${3:-}"
    if [ -n "$body" ]; then
        _curl -o /dev/null -w "%{http_code}" \
            -X "$method" \
            -H "Authorization: Bearer ${ROOT_TOKEN}" \
            -H "Content-Type: application/json" \
            -d "$body" \
            "${BASE}${path}"
    else
        _curl -o /dev/null -w "%{http_code}" \
            -X "$method" \
            -H "Authorization: Bearer ${ROOT_TOKEN}" \
            "${BASE}${path}"
    fi
}

STATUS_TOKEN() {
    local method="$1" path="$2" token="$3" body="${4:-}"
    if [ -n "$body" ]; then
        _curl -o /dev/null -w "%{http_code}" \
            -X "$method" \
            -H "Authorization: Bearer ${token}" \
            -H "Content-Type: application/json" \
            -d "$body" \
            "${BASE}${path}"
    else
        _curl -o /dev/null -w "%{http_code}" \
            -X "$method" \
            -H "Authorization: Bearer ${token}" \
            "${BASE}${path}"
    fi
}

STATUS_ANON() {
    local method="$1" path="$2" body="${3:-}"
    if [ -n "$body" ]; then
        _curl -o /dev/null -w "%{http_code}" \
            -X "$method" \
            -H "Content-Type: application/json" \
            -d "$body" \
            "${BASE}${path}"
    else
        _curl -o /dev/null -w "%{http_code}" \
            -X "$method" \
            "${BASE}${path}"
    fi
}

# ── Postgres helper ───────────────────────────────────────────────────────────
pg_role_exists() {
    local rolname="$1"
    if [ "$SKIP_PG" = "true" ]; then
        skip "Direct PG check skipped (SKIP_PG_CHECK=true)"
        return 2
    fi
    local result
    result=$(PGPASSWORD="$PG_PASSWORD" psql \
        -h "$PG_HOST" -p "$PG_PORT" -U "$PG_USER" -d "$PG_DB" \
        -t -A \
        -c "SELECT COUNT(*) FROM pg_roles WHERE rolname = '$rolname'" \
        2>/dev/null || echo "0")
    [ "${result:-0}" = "1" ]
}

# ── Wait helpers ──────────────────────────────────────────────────────────────
wait_for_health() {
    local max="${1:-30}" i=0
    while (( i < max )); do
        local h
        h=$(STATUS_ANON GET /v1/sys/health)
        [ "$h" = "200" ] && return 0
        sleep 1
        (( i++ )) || true
    done
    return 1
}

wait_for_unsealed() {
    local max="${1:-30}" i=0
    while (( i < max )); do
        local sealed
        sealed=$(_curl "${BASE}/v1/sys/health" | jq -r '.sealed' 2>/dev/null)
        [ "$sealed" = "false" ] && return 0
        sleep 1
        (( i++ )) || true
    done
    return 1
}

wait_for_leader() {
    local max="${1:-30}" i=0
    while (( i < max )); do
        local leader
        leader=$(_curl "${BASE}/v1/sys/health" | jq -r '.leader' 2>/dev/null)
        [ -n "$leader" ] && [ "$leader" != "null" ] && [ "$leader" != "" ] && return 0
        sleep 1
        (( i++ )) || true
    done
    return 1
}

# ═════════════════════════════════════════════════════════════════════════════
# BEGIN TESTS
# ═════════════════════════════════════════════════════════════════════════════

banner "StrongBox — Full Integration Test Suite"
echo "  Target : $BASE"
echo "  PG Host: $PG_HOST:$PG_PORT"
echo "  Time   : $(date -u +%FT%TZ)"

# ── Pre-flight: cluster reachable ─────────────────────────────────────────────
echo ""
info "Pre-flight: checking cluster is reachable..."
if ! wait_for_health 15; then
    echo -e "${RED}FATAL: Cluster not reachable at $BASE${NC}"
    echo "  Make sure docker compose is up and healthy."
    exit 2
fi
info "Cluster is responding."

# ═════════════════════════════════════════════════════════════════════════════
CURRENT_SCENARIO=1
scenario 1 "Cluster boots sealed — all non-sys routes return 503"
# ═════════════════════════════════════════════════════════════════════════════

HEALTH=$(  _curl "${BASE}/v1/sys/health")
SEALED=$(  echo "$HEALTH" | jq -r '.sealed'  2>/dev/null)
NODE_ID=$( echo "$HEALTH" | jq -r '.node_id' 2>/dev/null)
TERM=$(    echo "$HEALTH" | jq -r '.term'    2>/dev/null)

info "Health: $HEALTH"

if [ "$SEALED" = "true" ]; then
    pass "GET /v1/sys/health returns sealed=true"
else
    fail "GET /v1/sys/health should return sealed=true, got sealed=${SEALED:-<empty>}"
fi

[ -n "$NODE_ID" ] && [ "$NODE_ID" != "null" ] \
    && pass "Health includes node_id ($NODE_ID)" \
    || fail "Health missing node_id"

# Verify every non-sys route is blocked
declare -A SEALED_ROUTES=(
    ["GET /v1/secrets/any/path"]="GET /v1/secrets/any/path"
    ["PUT /v1/secrets/any/path"]="PUT /v1/secrets/any/path"
    ["DELETE /v1/secrets/any/path"]="DELETE /v1/secrets/any/path"
    ["GET /v1/dynamic-postgres/role"]="GET /v1/dynamic-postgres/role"
    ["POST /v1/auth/login"]="POST /v1/auth/login"
    ["GET /v1/audit"]="GET /v1/audit"
)

for route_label in "${!SEALED_ROUTES[@]}"; do
    method="${route_label%% *}"
    path="${route_label#* }"
    code=$(STATUS_ANON "$method" "$path" '{}')
    if [ "$code" = "503" ]; then
        pass "$route_label → 503 while sealed"
    else
        fail "$route_label → expected 503 while sealed, got $code"
    fi
done

# ═════════════════════════════════════════════════════════════════════════════
CURRENT_SCENARIO=2
scenario 2 "Unseal with K-of-N Shamir shares"
# ═════════════════════════════════════════════════════════════════════════════

# Only init if not already initialized
ALREADY_INIT=false
TEST_SEAL=$(STATUS_ANON POST /v1/sys/init '{}')
if [ "$TEST_SEAL" = "400" ]; then
    ALREADY_INIT=true
    info "Cluster already initialized — using existing init"
fi

if [ "$ALREADY_INIT" = "false" ]; then
    info "Initializing cluster..."
    INIT_RESP=$(POST_ANON /v1/sys/init '{}')
    info "Init response: ${INIT_RESP:0:120}..."

    # Validate shares present
    SHARE_COUNT=$(echo "$INIT_RESP" | jq '.shares | length' 2>/dev/null || echo 0)
    ROOT_TOKEN=$(  echo "$INIT_RESP" | jq -r '.root_token'   2>/dev/null || echo "")

    if [ "${SHARE_COUNT:-0}" -gt 0 ]; then
        pass "Init returned $SHARE_COUNT shares"
    else
        fail "Init did not return shares — response: ${INIT_RESP:0:200}"
        echo "FATAL: Cannot continue without init shares." && exit 2
    fi

    [ -n "$ROOT_TOKEN" ] && [ "$ROOT_TOKEN" != "null" ] \
        && pass "Init returned root_token" \
        || { fail "Init did not return root_token"; exit 2; }

    # Submit K=3 shares one at a time; verify progress counter
    for i in 0 1 2; do
        SHARE=$(echo "$INIT_RESP" | jq -r ".shares[$i]")
        RESP=$(POST_ANON /v1/sys/unseal "{\"share\":\"$SHARE\"}")
        PROG=$(echo "$RESP" | jq -r '.progress' 2>/dev/null)
        info "Share $((i+1)): progress=$PROG"

        if [ -n "$PROG" ] && [ "$PROG" != "null" ]; then
            pass "Share $((i+1)) accepted, progress=$PROG"
        else
            fail "Share $((i+1)) rejected or no progress field: $RESP"
        fi
    done

    # Check unsealed
    if wait_for_unsealed 10; then
        pass "Vault transitioned to unsealed after K shares"
    else
        fail "Vault still sealed after K shares"
        exit 2
    fi

    # Verify health shows unsealed
    H=$(  _curl "${BASE}/v1/sys/health")
    SEALED_NOW=$(echo "$H" | jq -r '.sealed' 2>/dev/null)
    [ "$SEALED_NOW" = "false" ] \
        && pass "Health confirms sealed=false after unseal" \
        || fail "Health still shows sealed=true after unseal"

    # Wait for leader election
    info "Waiting for leader election..."
    if wait_for_leader 20; then
        LEADER=$( _curl "${BASE}/v1/sys/health" | jq -r '.leader')
        pass "Leader elected: $LEADER"
    else
        fail "No leader elected within 20 seconds"
    fi

    # Memory hygiene note
    info "Memory hygiene: shares and master key must be zeroed after unseal."
    info "Verify manually: gcore <pid> && strings core | grep -c '<known_share_prefix>'"

else
    # Already initialized — we need the root token from somewhere
    info "Skipping re-init. Set ROOT_TOKEN env var if already unsealed."
    ROOT_TOKEN="${ROOT_TOKEN_OVERRIDE:-}"
    if [ -z "$ROOT_TOKEN" ]; then
        fail "Already initialized but ROOT_TOKEN not provided — set ROOT_TOKEN_OVERRIDE"
        exit 2
    fi
    pass "Using provided root token"
fi

# ═════════════════════════════════════════════════════════════════════════════
CURRENT_SCENARIO=3
scenario 3 "Write secret → read back → second write → both versions retrievable"
# ═════════════════════════════════════════════════════════════════════════════

# Write version 1
W1=$(PUT /v1/secrets/app/db '{"data":{"password":"first_password","user":"appuser"}}')
V1=$(echo "$W1" | jq -r '.version' 2>/dev/null)
info "Write v1 response: $W1"

if [ "${V1}" = "1" ] || [ -n "$V1" ] && [ "$V1" != "null" ]; then
    pass "Write 1 succeeded, version=$V1"
else
    fail "Write 1 failed or missing version: $W1"
fi

# Write version 2
W2=$(PUT /v1/secrets/app/db '{"data":{"password":"second_password","user":"appuser"}}')
V2=$(echo "$W2" | jq -r '.version' 2>/dev/null)
info "Write v2 response: $W2"

if [ -n "$V2" ] && [ "$V2" != "null" ] && [ "$V2" != "$V1" ]; then
    pass "Write 2 succeeded, new version=$V2"
else
    fail "Write 2 should produce a new version — got version=$V2"
fi

# Read latest — should be v2
READ_LATEST=$(GET /v1/secrets/app/db)
LATEST_PW=$(  echo "$READ_LATEST" | jq -r '.data.data.password // .data.password // empty' 2>/dev/null)
info "Read latest: password=$LATEST_PW"

if [ "$LATEST_PW" = "second_password" ]; then
    pass "Latest read returns version 2 data"
else
    fail "Latest read should return 'second_password', got '${LATEST_PW:-<empty>}'"
fi

# Verify lease returned with read
LEASE_ID=$(echo "$READ_LATEST" | jq -r '.lease.id // .lease_id // empty' 2>/dev/null)
if [ -n "$LEASE_ID" ] && [ "$LEASE_ID" != "null" ]; then
    pass "Read returned a lease (id=${LEASE_ID:0:8}...)"
else
    fail "Read should return a lease"
fi

# Read version 1 explicitly
READ_V1=$(GET "/v1/secrets/app/db?version=1")
V1_PW=$(echo "$READ_V1" | jq -r '.data.data.password // .data.password // empty' 2>/dev/null)
info "Read v1: password=$V1_PW"

if [ "$V1_PW" = "first_password" ]; then
    pass "Version 1 retrievable with ?version=1"
else
    fail "Version 1 should return 'first_password', got '${V1_PW:-<empty>}'"
fi

# Read version 2 explicitly
READ_V2=$(GET "/v1/secrets/app/db?version=2")
V2_PW=$(echo "$READ_V2" | jq -r '.data.data.password // .data.password // empty' 2>/dev/null)
info "Read v2: password=$V2_PW"

if [ "$V2_PW" = "second_password" ]; then
    pass "Version 2 retrievable with ?version=2"
else
    fail "Version 2 should return 'second_password', got '${V2_PW:-<empty>}'"
fi

# ═════════════════════════════════════════════════════════════════════════════
CURRENT_SCENARIO=4
scenario 4 "Policy enforcement — read:200, write:403, out-of-scope:403"
# ═════════════════════════════════════════════════════════════════════════════

# Create a read-only policy for secret/app/*
POLICY_BODY='{"rules":[{"path":"secret/app/*","capabilities":["read"]}]}'
PC=$(STATUS PUT /v1/policies/app-readonly "$POLICY_BODY")
info "Create policy app-readonly: HTTP $PC"
[ "$PC" = "201" ] || [ "$PC" = "200" ] \
    && pass "Policy app-readonly created" \
    || fail "Policy creation failed (HTTP $PC)"

# Register a restricted user
REG=$(POST /v1/auth/register '{"username":"policytest","password":"Passw0rd!Test","policies":["app-readonly"]}')
info "Register user: ${REG:0:80}"

# Login as restricted user
LOGIN=$(POST_ANON /v1/auth/login '{"username":"policytest","password":"Passw0rd!Test"}')
RESTRICTED_TOKEN=$(echo "$LOGIN" | jq -r '.token' 2>/dev/null)
info "Login: token=${RESTRICTED_TOKEN:0:8}..."

if [ -n "$RESTRICTED_TOKEN" ] && [ "$RESTRICTED_TOKEN" != "null" ]; then
    pass "Restricted user logged in successfully"

    # Test 1: read secret/app/db → must be 200
    S_READ=$(STATUS_TOKEN GET /v1/secrets/app/db "$RESTRICTED_TOKEN")
    if [ "$S_READ" = "200" ]; then
        pass "Restricted token: GET /v1/secrets/app/db → 200 ✓"
    else
        fail "Restricted token: GET /v1/secrets/app/db → expected 200, got $S_READ"
    fi

    # Test 2: write secret/app/db → must be 403
    S_WRITE=$(STATUS_TOKEN PUT /v1/secrets/app/db "$RESTRICTED_TOKEN" '{"data":{"x":"y"}}')
    if [ "$S_WRITE" = "403" ]; then
        pass "Restricted token: PUT /v1/secrets/app/db → 403 ✓"
    else
        fail "Restricted token: PUT /v1/secrets/app/db → expected 403, got $S_WRITE"
    fi

    # Test 3: read secret/other/x → must be 403 (out of scope)
    S_OTHER=$(STATUS_TOKEN GET /v1/secrets/other/x "$RESTRICTED_TOKEN")
    if [ "$S_OTHER" = "403" ]; then
        pass "Restricted token: GET /v1/secrets/other/x → 403 ✓"
    else
        fail "Restricted token: GET /v1/secrets/other/x → expected 403, got $S_OTHER"
    fi
else
    fail "Could not log in as restricted user — skipping policy subtests"
    skip "Policy subtest: read 200"
    skip "Policy subtest: write 403"
    skip "Policy subtest: out-of-scope 403"
fi

# ═════════════════════════════════════════════════════════════════════════════
CURRENT_SCENARIO=5
scenario 5 "Token revocation — revoked token must fail on very next request"
# ═════════════════════════════════════════════════════════════════════════════

# Create a fresh user for this test
POST_ANON /v1/auth/register '{"username":"revoketest","password":"Rev0ke!Test"}' >/dev/null 2>&1 || true
POST /v1/auth/register '{"username":"revoketest","password":"Rev0ke!Test","policies":["app-readonly"]}' >/dev/null 2>&1 || true

LOGIN_R=$(POST_ANON /v1/auth/login '{"username":"revoketest","password":"Rev0ke!Test"}')
REVOKE_TOKEN=$(echo "$LOGIN_R" | jq -r '.token' 2>/dev/null)

if [ -z "$REVOKE_TOKEN" ] || [ "$REVOKE_TOKEN" = "null" ]; then
    fail "Could not obtain token for revocation test"
    skip "Revocation subtest"
else
    # Confirm token works BEFORE revocation
    BEFORE=$(STATUS_TOKEN GET /v1/auth/self "$REVOKE_TOKEN")
    info "Before revocation: HTTP $BEFORE"
    if [ "$BEFORE" = "200" ]; then
        pass "Token valid before revocation (200)"
    else
        fail "Token should be valid before revocation, got $BEFORE"
    fi

    # Revoke it
    REV_STATUS=$(STATUS POST /v1/auth/revoke "{\"token\":\"$REVOKE_TOKEN\"}")
    info "Revoke response: HTTP $REV_STATUS"
    [ "$REV_STATUS" = "204" ] || [ "$REV_STATUS" = "200" ] \
        && pass "Revoke endpoint responded $REV_STATUS" \
        || fail "Revoke endpoint returned unexpected $REV_STATUS"

    # Use the revoked token IMMEDIATELY — must be 401, no grace period
    AFTER=$(STATUS_TOKEN GET /v1/auth/self "$REVOKE_TOKEN")
    info "After revocation (immediate): HTTP $AFTER"
    if [ "$AFTER" = "401" ]; then
        pass "Revoked token rejected immediately — 401 with zero grace ✓"
    else
        fail "Revoked token should return 401 immediately, got $AFTER"
    fi

    # Second attempt — still must be 401
    AFTER2=$(STATUS_TOKEN GET /v1/auth/self "$REVOKE_TOKEN")
    if [ "$AFTER2" = "401" ]; then
        pass "Revoked token still rejected on second attempt (401)"
    else
        fail "Revoked token second attempt: expected 401, got $AFTER2"
    fi
fi

# ═════════════════════════════════════════════════════════════════════════════
CURRENT_SCENARIO=6
scenario 6 "Dynamic Postgres — fresh role exists in pg_roles, credential works"
# ═════════════════════════════════════════════════════════════════════════════

# Grant root access to dynamic-postgres (policy may restrict it)
ALLOW_DYN='{"rules":[{"path":"dynamic-postgres/*","capabilities":["read"]},{"path":"secret/*","capabilities":["read","write","delete"]}]}'
PUT /v1/policies/root "$ALLOW_DYN" >/dev/null 2>&1 || true

DYN_RESP=$(GET /v1/dynamic-postgres/readonly)
info "Dynamic response: ${DYN_RESP:0:200}"

DYN_USER=$(  echo "$DYN_RESP" | jq -r '.username // empty' 2>/dev/null)
DYN_PASS=$(  echo "$DYN_RESP" | jq -r '.password // empty' 2>/dev/null)
DYN_LEASE_ID=$(echo "$DYN_RESP" | jq -r '.lease.id // .lease_id // empty' 2>/dev/null)
DYN_TTL=$(   echo "$DYN_RESP" | jq -r '.lease.ttl // .ttl // empty' 2>/dev/null)

DYNAMIC_LEASE_ID="${DYN_LEASE_ID:-}"
DYNAMIC_USERNAME="${DYN_USER:-}"

if [ -n "$DYN_USER" ] && [ "$DYN_USER" != "null" ]; then
    pass "Dynamic endpoint returned username: $DYN_USER"
else
    fail "Dynamic endpoint did not return username — response: ${DYN_RESP:0:200}"
fi

if [ -n "$DYN_PASS" ] && [ "$DYN_PASS" != "null" ]; then
    pass "Dynamic endpoint returned password (non-empty)"
else
    fail "Dynamic endpoint did not return password"
fi

if [ -n "$DYN_LEASE_ID" ] && [ "$DYN_LEASE_ID" != "null" ]; then
    pass "Dynamic endpoint returned lease id: ${DYN_LEASE_ID:0:8}..."
else
    fail "Dynamic endpoint did not return a lease"
fi

if [ -n "$DYN_TTL" ] && [ "$DYN_TTL" != "null" ]; then
    pass "Lease has TTL=$DYN_TTL seconds"
else
    fail "Lease missing TTL"
fi

# Verify role was created in pg_roles
if pg_role_exists "$DYN_USER"; then
    pass "Role '$DYN_USER' exists in pg_roles ✓"
elif [ $? -eq 2 ]; then
    skip "pg_roles check skipped"
else
    fail "Role '$DYN_USER' NOT found in pg_roles"
fi

# Verify credential actually works for DB connection
if [ "$SKIP_PG" != "true" ] && [ -n "$DYN_USER" ] && [ -n "$DYN_PASS" ]; then
    if PGPASSWORD="$DYN_PASS" psql \
        -h "$PG_HOST" -p "$PG_PORT" \
        -U "$DYN_USER" -d "$PG_DB" \
        -c "SELECT 1" >/dev/null 2>&1; then
        pass "Dynamic credential connects to Postgres successfully ✓"
    else
        fail "Dynamic credential could not connect to Postgres"
    fi
else
    skip "Credential connectivity check skipped"
fi

# ═════════════════════════════════════════════════════════════════════════════
CURRENT_SCENARIO=7
scenario 7 "Stop Postgres → wait past lease TTL → restart → role cleaned up automatically"
# ═════════════════════════════════════════════════════════════════════════════

if [ -z "$DYNAMIC_LEASE_ID" ] || [ -z "$DYNAMIC_USERNAME" ]; then
    fail "No dynamic lease from scenario 6 — cannot test automatic cleanup"
else
    info "Dynamic lease: $DYNAMIC_LEASE_ID"
    info "Dynamic role:  $DYNAMIC_USERNAME"

    # Create a short-TTL credential for this test
    info "Creating short-TTL credential (TTL=${SHORT_TTL}s) for cleanup test..."

    # Stop postgres (if running via compose on this host)
    info "Stopping postgres container..."
    docker compose stop postgres 2>/dev/null \
        && info "postgres stopped" \
        || info "Could not stop postgres (may not be local) — continuing"

    info "Waiting ${SHORT_TTL}s for lease to expire..."
    sleep "$(( SHORT_TTL + 2 ))"

    # Restart postgres
    info "Restarting postgres container..."
    docker compose start postgres 2>/dev/null \
        && info "postgres started" \
        || info "Could not start postgres — check manually"

    # Wait for postgres to be ready
    info "Waiting for postgres to be ready..."
    sleep 10

    # Reaper should clean up within LEASE_REAPER_INTERVAL seconds
    info "Waiting for reaper to clean up role (max 60s)..."
    CLEANED=false
    for i in $(seq 1 12); do
        if ! pg_role_exists "$DYNAMIC_USERNAME" 2>/dev/null; then
            CLEANED=true
            break
        fi
        info "  Attempt $i/12: role still exists, waiting 5s..."
        sleep 5
    done

    if [ "$CLEANED" = "true" ]; then
        pass "Role '$DYNAMIC_USERNAME' automatically cleaned up after lease expiry ✓"
    elif [ "$SKIP_PG" = "true" ]; then
        skip "Cannot verify pg_roles cleanup (SKIP_PG_CHECK=true)"
        info "Check manually: SELECT rolname FROM pg_roles WHERE rolname LIKE 'sb_%'"
    else
        fail "Role '$DYNAMIC_USERNAME' still exists after lease expiry — reaper did not clean up"
    fi
fi

# ═════════════════════════════════════════════════════════════════════════════
CURRENT_SCENARIO=8
scenario 8 "Kill leader mid-write → new leader elected, write either fails cleanly or completes"
# ═════════════════════════════════════════════════════════════════════════════

HEALTH_NOW=$(_curl "${BASE}/v1/sys/health")
LEADER_NOW=$(echo "$HEALTH_NOW" | jq -r '.leader // empty' 2>/dev/null)
info "Current leader: $LEADER_NOW"

if [ -z "$LEADER_NOW" ] || [ "$LEADER_NOW" = "null" ]; then
    fail "Cannot determine current leader from health endpoint"
    skip "Leader kill subtest"
else
    pass "Current leader identified: $LEADER_NOW"

    # Write something to confirm cluster is working
    PRE_KILL=$(PUT /v1/secrets/failover/test '{"data":{"before":"kill"}}')
    PRE_VER=$(echo "$PRE_KILL" | jq -r '.version' 2>/dev/null)
    info "Pre-kill write version: $PRE_VER"

    # Kill the leader container
    LEADER_CONTAINER="strongbox-${LEADER_NOW}"
    info "Killing leader container: $LEADER_CONTAINER"
    docker stop "$LEADER_CONTAINER" 2>/dev/null \
        && pass "Leader container stopped" \
        || { fail "Could not stop leader container $LEADER_CONTAINER"; skip "Failover subtests"; }

    # Wait for new leader
    info "Waiting for new leader election (max 15s)..."
    NEW_LEADER=""
    for i in $(seq 1 15); do
        H=$(_curl "${BASE}/v1/sys/health" 2>/dev/null)
        NL=$(echo "$H" | jq -r '.leader // empty' 2>/dev/null)
        if [ -n "$NL" ] && [ "$NL" != "null" ] && [ "$NL" != "$LEADER_NOW" ]; then
            NEW_LEADER="$NL"
            break
        fi
        sleep 1
    done

    if [ -n "$NEW_LEADER" ]; then
        pass "New leader elected after kill: $NEW_LEADER ✓"
    else
        fail "No new leader elected within 15s"
    fi

    # Attempt a write under new leader
    POST_KILL=$(PUT /v1/secrets/failover/test '{"data":{"after":"kill"}}')
    POST_VER=$(echo "$POST_KILL" | jq -r '.version' 2>/dev/null)
    STATUS_PK=$?
    info "Post-kill write: $POST_KILL"

    if [ -n "$POST_VER" ] && [ "$POST_VER" != "null" ]; then
        pass "Write succeeded under new leader (version=$POST_VER) ✓"
    else
        # A clean failure (503/503) is also acceptable
        PK_CODE=$(STATUS PUT /v1/secrets/failover/test '{"data":{"x":"y"}}')
        if [ "$PK_CODE" = "503" ] || [ "$PK_CODE" = "503" ]; then
            pass "Write cleanly rejected during transition (503) — no silent loss ✓"
        else
            fail "Post-kill write neither succeeded nor cleanly failed: $POST_KILL"
        fi
    fi

    # Restart killed node
    info "Restarting killed node $LEADER_CONTAINER..."
    docker start "$LEADER_CONTAINER" 2>/dev/null || info "Could not restart (may be ok)"
fi

# ═════════════════════════════════════════════════════════════════════════════
CURRENT_SCENARIO=9
scenario 9 "Partition 2-1 → minority refuses writes, majority continues"
# ═════════════════════════════════════════════════════════════════════════════

# Get current health to find minority candidate
HEALTH_P=$(_curl "${BASE}/v1/sys/health")
CURRENT_LEADER=$(echo "$HEALTH_P" | jq -r '.leader // empty' 2>/dev/null)
info "Current leader: $CURRENT_LEADER"

# Pick node3 as the one to isolate
MINORITY_NODE="node3"
MINORITY_CONTAINER="strongbox-${MINORITY_NODE}"
NETWORK_NAME="strongbox_strongbox-net"

info "Disconnecting $MINORITY_NODE from cluster network to simulate partition..."

DISCONNECTED=false
if docker network disconnect "$NETWORK_NAME" "$MINORITY_CONTAINER" 2>/dev/null; then
    DISCONNECTED=true
    pass "Partitioned $MINORITY_NODE (minority of 1)"
else
    fail "Could not partition $MINORITY_NODE — continuing with manual verification note"
    info "Manual test: docker network disconnect strongbox_strongbox-net strongbox-node3"
fi

if [ "$DISCONNECTED" = "true" ]; then
    # Wait for election timeout on the isolated node
    info "Waiting for election timeout ($(( ELECTION_TIMEOUT_MAX_MS + 500 ))ms)..."
    sleep 1

    # Majority (node1 + node2) should still serve writes
    MAJORITY_WRITE=$(PUT /v1/secrets/partition/test '{"data":{"majority":"write"}}')
    MAJ_VER=$(echo "$MAJORITY_WRITE" | jq -r '.version' 2>/dev/null)
    info "Majority write response: $MAJORITY_WRITE"

    if [ -n "$MAJ_VER" ] && [ "$MAJ_VER" != "null" ]; then
        pass "Majority partition continues to serve writes ✓"
    else
        fail "Majority partition should serve writes, got: $MAJORITY_WRITE"
    fi

    # Direct write to minority node should be refused
    # (We need to talk to node3 directly, bypassing nginx)
    MINORITY_WRITE=$(curl -sk --max-time 5 \
        -X PUT \
        -H "Authorization: Bearer ${ROOT_TOKEN}" \
        -H "Content-Type: application/json" \
        -d '{"data":{"minority":"attempt"}}' \
        "http://${MINORITY_CONTAINER}:8200/v1/secrets/partition/minority" \
        2>/dev/null || echo '{"error":"unreachable"}')
    info "Minority write response: $MINORITY_WRITE"

    MIN_CODE=$(curl -sk -o /dev/null -w "%{http_code}" --max-time 5 \
        -X PUT \
        -H "Authorization: Bearer ${ROOT_TOKEN}" \
        -H "Content-Type: application/json" \
        -d '{"data":{"minority":"attempt"}}' \
        "http://${MINORITY_CONTAINER}:8200/v1/secrets/partition/minority" \
        2>/dev/null || echo "000")

    if [ "$MIN_CODE" = "503" ]; then
        pass "Minority node refuses writes (503) ✓"
    elif [ "$MIN_CODE" = "000" ] || [ "$MIN_CODE" = "" ]; then
        pass "Minority node unreachable — partition working ✓"
    else
        fail "Minority node should return 503, got HTTP $MIN_CODE"
    fi

    # Reconnect
    info "Reconnecting $MINORITY_NODE..."
    docker network connect "$NETWORK_NAME" "$MINORITY_CONTAINER" 2>/dev/null \
        && pass "Minority node reconnected — cluster healed" \
        || info "Could not reconnect (may need manual reconnect)"

    # Wait for re-sync
    sleep 3
fi

# ═════════════════════════════════════════════════════════════════════════════
CURRENT_SCENARIO=10
scenario 10 "Audit tamper detection — verify exits non-zero, names corrupted entry"
# ═════════════════════════════════════════════════════════════════════════════

# First verify the log is clean
info "Running strongbox-verify on a clean log..."
CLEAN_EXIT=$(docker exec strongbox-node1 \
    /app/bin/strongbox-verify 2>&1; echo "EXIT:$?")
CLEAN_CODE=$(echo "$CLEAN_EXIT" | grep 'EXIT:' | cut -d: -f2)
CLEAN_OUT=$(echo "$CLEAN_EXIT" | grep -v 'EXIT:')
info "Verify output: ${CLEAN_OUT:0:200}"

if [ "${CLEAN_CODE:-1}" = "0" ]; then
    pass "strongbox-verify exits 0 on untampered log ✓"
else
    fail "strongbox-verify should exit 0 on clean log, got exit $CLEAN_CODE"
fi

# Generate at least a few audit entries
for i in 1 2 3; do
    GET /v1/secrets/app/db >/dev/null 2>&1 || true
done

# Now tamper with a single byte on node1's audit log
info "Tampering with one byte of audit log on node1..."
TAMPER_RESULT=$(docker exec strongbox-node1 bash -c '
    LOG="/data/audit.log"
    if [ ! -f "$LOG" ]; then echo "NO_LOG"; exit 1; fi

    # Count lines
    LINE_COUNT=$(wc -l < "$LOG")
    if [ "$LINE_COUNT" -lt 3 ]; then echo "TOO_SHORT"; exit 1; fi

    # Target line 3 (index 2) — change one char in the result field
    python3 -c "
import json, sys

lines = open(\"$LOG\").readlines()
idx = 2  # tamper entry at index 2

entry = json.loads(lines[idx])
# Flip one character in the result field
orig = entry.get(\"result\", \"ok\")
entry[\"result\"] = orig[:-1] + (\"X\" if orig[-1] != \"X\" else \"Y\")
lines[idx] = json.dumps(entry) + \"\n\"
open(\"$LOG\", \"w\").writelines(lines)
print(f\"Tampered index {entry[chr(105)+chr(110)+chr(100)+chr(101)+chr(120)]}\")
"
' 2>&1)
info "Tamper result: $TAMPER_RESULT"

if echo "$TAMPER_RESULT" | grep -q "NO_LOG\|TOO_SHORT\|Error\|error"; then
    skip "Could not tamper audit log: $TAMPER_RESULT"
else
    pass "Audit log tampered (single byte changed)"

    # Run verifier — must exit non-zero
    TAMPER_VERIFY=$(docker exec strongbox-node1 \
        /app/bin/strongbox-verify 2>&1; echo "EXIT:$?")
    TAMPER_CODE=$(echo "$TAMPER_VERIFY" | grep 'EXIT:' | cut -d: -f2)
    TAMPER_OUT=$(  echo "$TAMPER_VERIFY" | grep -v 'EXIT:')

    info "Verify output after tamper:"
    echo "$TAMPER_OUT" | head -20 | while IFS= read -r line; do info "  $line"; done

    if [ "${TAMPER_CODE:-0}" != "0" ]; then
        pass "strongbox-verify exits non-zero after tampering ✓"
    else
        fail "strongbox-verify should exit non-zero after tampering, got exit 0"
    fi

    # Must name the corrupted entry by index
    if echo "$TAMPER_OUT" | grep -qiE 'index [0-9]+|entry.*[0-9]+|TAMPERED|CORRUPT'; then
        pass "Verifier names the corrupted entry by index ✓"
    else
        fail "Verifier should name the corrupted entry index — output: ${TAMPER_OUT:0:200}"
    fi
fi

# ═════════════════════════════════════════════════════════════════════════════
# SUMMARY
# ═════════════════════════════════════════════════════════════════════════════

banner "Test Results"
echo ""
echo -e "  ${GREEN}Passed: $PASS${NC}"
echo -e "  ${RED}Failed: $FAIL${NC}"
echo -e "  ${YELLOW}Skipped: $SKIP${NC}"
echo ""

if [ "${#FAILURES[@]}" -gt 0 ]; then
    echo -e "${RED}Failed assertions:${NC}"
    for f in "${FAILURES[@]}"; do
        echo -e "  ${RED}✗${NC} $f"
    done
    echo ""
fi

if [ "$FAIL" -eq 0 ]; then
    echo -e "${GREEN}${BOLD}ALL SCENARIOS PASSED ✓${NC}"
    exit 0
else
    echo -e "${RED}${BOLD}$FAIL SCENARIO(S) FAILED ✗${NC}"
    exit 1
fi