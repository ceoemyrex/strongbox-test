#!/usr/bin/env bash
# scripts/gen-env.sh — Generate a production-ready .env with real random secrets
# Usage: bash scripts/gen-env.sh
# Run this ONCE on the VPS before docker compose up

set -euo pipefail

ENV_FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.env"

if [ -f "$ENV_FILE" ]; then
    echo "⚠  .env already exists. Delete it first if you want to regenerate."
    echo "   rm $ENV_FILE"
    exit 1
fi

PG_PASSWORD=$(openssl rand -hex 16)
AUDIT_HMAC_SECRET=$(openssl rand -hex 32)

cat > "$ENV_FILE" << EOF
# StrongBox — Generated $(date -u +%FT%TZ)
# KEEP THIS FILE SAFE. NEVER COMMIT TO GIT.

PG_PASSWORD=${PG_PASSWORD}
AUDIT_HMAC_SECRET=${AUDIT_HMAC_SECRET}

ELECTION_TIMEOUT_MIN_MS=150
ELECTION_TIMEOUT_MAX_MS=300
HEARTBEAT_INTERVAL_MS=50

LEASE_DEFAULT_TTL=3600
LEASE_MAX_TTL=86400
LEASE_REAPER_INTERVAL=5

DYNAMIC_LEASE_TTL=3600
DYNAMIC_MAX_TTL=14400

AUTH_TOKEN_TTL=86400
DATA_DIR=/data
EOF

chmod 600 "$ENV_FILE"

echo "✓ .env generated at $ENV_FILE"
echo ""
echo "  PG_PASSWORD       = $PG_PASSWORD"
echo "  AUDIT_HMAC_SECRET = ${AUDIT_HMAC_SECRET:0:8}... (truncated)"
echo ""
echo "  Back up AUDIT_HMAC_SECRET — losing it means you cannot verify audit logs."