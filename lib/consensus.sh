#!/usr/bin/env bash
# lib/consensus.sh — Raft-like leader election
#
# Protocol summary:
#   - Every node starts as FOLLOWER with a randomised election timeout (150–300ms)
#   - If no heartbeat arrives before timeout: become CANDIDATE, increment term,
#     vote for self, broadcast RequestVote to all peers
#   - Peer grants vote if: incoming term >= its term AND it hasn't voted this term
#   - Candidate receiving majority votes → becomes LEADER
#   - Leader sends heartbeats every 50ms to reset all followers' timers
#   - Any node receiving a message with higher term steps down to FOLLOWER
#   - Minority partition: leader checks peer reachability before accepting writes;
#     if it cannot reach majority it refuses writes (returns 503)

CURRENT_TERM=0
VOTED_FOR=""
ROLE="follower"
LEADER_ID=""
LEADER_HOST=""
VOTES_RECEIVED=0
LAST_HEARTBEAT=0
HEARTBEAT_PID=""
WATCHER_PID=""

NODE_ID="${NODE_ID:-node1}"
PORT="${PORT:-8200}"
PEERS="${PEERS:-}"

ELECTION_TIMEOUT_MIN="${ELECTION_TIMEOUT_MIN_MS:-150}"
ELECTION_TIMEOUT_MAX="${ELECTION_TIMEOUT_MAX_MS:-300}"
HEARTBEAT_INTERVAL="${HEARTBEAT_INTERVAL_MS:-50}"

# ── Peer helpers ──────────────────────────────────────────────────────────────
consensus_get_peers() {
    echo "${PEERS}" | tr ',' '\n' | grep -v "^$"
}

consensus_peer_count() {
    local count
    count=$(consensus_get_peers | grep -c . 2>/dev/null || echo 0)
    echo "$count"
}

consensus_majority() {
    local peers total
    peers=$(consensus_peer_count)
    total=$(( peers + 1 ))
    echo $(( total / 2 + 1 ))
}

# ── RPC helper ────────────────────────────────────────────────────────────────
consensus_rpc() {
    local host="$1" endpoint="$2" body="$3"
    curl -sf \
        --max-time 0.15 \
        --connect-timeout 0.1 \
        -X POST \
        -H "Content-Type: application/json" \
        -d "$body" \
        "http://${host}${endpoint}" 2>/dev/null
}

# ── Step down to follower if we see a higher term ─────────────────────────────
consensus_update_term() {
    local new_term="$1"
    if (( new_term > CURRENT_TERM )); then
        log_info "CONSENSUS: Stepping down — saw term $new_term > $CURRENT_TERM"
        CURRENT_TERM=$new_term
        VOTED_FOR=""
        ROLE="follower"
        LEADER_ID=""
        # Stop heartbeat loop if we were leader
        if [ -n "$HEARTBEAT_PID" ]; then
            kill "$HEARTBEAT_PID" 2>/dev/null || true
            HEARTBEAT_PID=""
        fi
    fi
}

# ── Randomised election timeout ───────────────────────────────────────────────
consensus_election_timeout_ms() {
    local range=$(( ELECTION_TIMEOUT_MAX - ELECTION_TIMEOUT_MIN ))
    echo $(( ELECTION_TIMEOUT_MIN + RANDOM % range ))
}

consensus_heartbeat_expired() {
    local now timeout_ms elapsed_ms
    now=$(date +%s%3N 2>/dev/null || echo $(( $(date +%s) * 1000 )))
    timeout_ms=$(consensus_election_timeout_ms)
    elapsed_ms=$(( now - LAST_HEARTBEAT ))
    (( elapsed_ms > timeout_ms ))
}

# ── Handle incoming vote request (POST /internal/vote) ───────────────────────
consensus_handle_vote_request() {
    local body="$1"
    local candidate_id term

    candidate_id=$(echo "$body" | jq -r '.candidate_id')
    term=$(echo "$body"        | jq -r '.term')

    consensus_update_term "$term"

    local vote_granted=false

    if (( term >= CURRENT_TERM )) && \
       { [ -z "$VOTED_FOR" ] || [ "$VOTED_FOR" = "$candidate_id" ]; }; then
        VOTED_FOR="$candidate_id"
        CURRENT_TERM=$term
        vote_granted=true
        LAST_HEARTBEAT=$(date +%s%3N 2>/dev/null || echo $(( $(date +%s) * 1000 )))
        log_info "CONSENSUS: Voted for $candidate_id in term $term"
    fi

    printf '{"vote_granted":%s,"term":%d}' "$vote_granted" "$CURRENT_TERM"
}

# ── Handle incoming heartbeat (POST /internal/heartbeat) ─────────────────────
consensus_handle_heartbeat() {
    local body="$1"
    local leader_id term leader_host

    leader_id=$(echo "$body"   | jq -r '.leader_id')
    term=$(echo "$body"        | jq -r '.term')
    leader_host=$(echo "$body" | jq -r '.leader_host')

    if (( term >= CURRENT_TERM )); then
        consensus_update_term "$term"
        CURRENT_TERM=$term
        ROLE="follower"
        LEADER_ID="$leader_id"
        LEADER_HOST="$leader_host"
        LAST_HEARTBEAT=$(date +%s%3N 2>/dev/null || echo $(( $(date +%s) * 1000 )))
    fi

    printf '{"ok":true,"term":%d}' "$CURRENT_TERM"
}

# ── Start an election ─────────────────────────────────────────────────────────
consensus_start_election() {
    [ "$ROLE" = "leader" ] && return   # Already leader

    ROLE="candidate"
    (( CURRENT_TERM++ ))
    VOTED_FOR="$NODE_ID"
    VOTES_RECEIVED=1
    LEADER_ID=""

    local majority
    majority=$(consensus_majority)

    log_info "CONSENSUS: Starting election term=$CURRENT_TERM (need $majority votes)"

    # Request votes from all peers
    while IFS= read -r peer; do
        [ -z "$peer" ] && continue

        local body
        body=$(printf '{"candidate_id":"%s","term":%d}' "$NODE_ID" "$CURRENT_TERM")
        local response
        response=$(consensus_rpc "$peer" "/internal/vote" "$body")

        if [ -n "$response" ]; then
            local peer_term vote_granted
            peer_term=$(echo "$response"    | jq -r '.term'         2>/dev/null || echo 0)
            vote_granted=$(echo "$response" | jq -r '.vote_granted' 2>/dev/null || echo false)

            # Step down if peer has higher term
            if (( peer_term > CURRENT_TERM )); then
                consensus_update_term "$peer_term"
                log_info "CONSENSUS: Stepped down — peer has higher term $peer_term"
                return
            fi

            if [ "$vote_granted" = "true" ]; then
                (( VOTES_RECEIVED++ ))
                log_info "CONSENSUS: Vote from $peer ($VOTES_RECEIVED/$majority)"
            fi
        fi

        # Early win
        if (( VOTES_RECEIVED >= majority )); then
            consensus_become_leader
            return
        fi
    done < <(consensus_get_peers)

    if (( VOTES_RECEIVED >= majority )); then
        consensus_become_leader
    else
        log_info "CONSENSUS: Election failed ($VOTES_RECEIVED/$majority votes)"
        ROLE="follower"
    fi
}

# ── Become leader ─────────────────────────────────────────────────────────────
consensus_become_leader() {
    ROLE="leader"
    LEADER_ID="$NODE_ID"
    LEADER_HOST="${NODE_ID}:${PORT}"
    log_info "CONSENSUS: *** I AM LEADER *** term=$CURRENT_TERM"

    # Start heartbeat loop in background subshell
    (
        while true; do
            # Check we're still leader (read from parent scope via file)
            [ "$ROLE" = "leader" ] || break

            while IFS= read -r peer; do
                [ -z "$peer" ] && continue
                local hb_body
                hb_body=$(printf '{"leader_id":"%s","term":%d,"leader_host":"%s:%s"}' \
                    "$NODE_ID" "$CURRENT_TERM" "$NODE_ID" "$PORT")
                consensus_rpc "$peer" "/internal/heartbeat" "$hb_body" >/dev/null 2>&1 &
            done < <(consensus_get_peers)

            # Sleep heartbeat_interval ms
            sleep "0.$(printf '%03d' $HEARTBEAT_INTERVAL)"
        done
    ) &
    HEARTBEAT_PID=$!
}

# ── Election watcher (background loop) ────────────────────────────────────────
consensus_election_watcher() {
    # Random startup stagger to reduce split votes on simultaneous boot
    local stagger=$(( RANDOM % 200 ))
    sleep "0.$(printf '%03d' $stagger)"

    LAST_HEARTBEAT=$(date +%s%3N 2>/dev/null || echo $(( $(date +%s) * 1000 )))

    while true; do
        sleep "0.$(printf '%03d' $HEARTBEAT_INTERVAL)"

        # Leaders don't run elections
        [ "$ROLE" = "leader" ] && continue

        if consensus_heartbeat_expired; then
            consensus_start_election
        fi
    done
}

# ── Minority partition write guard ────────────────────────────────────────────
# Returns 0 if this node can safely accept writes (majority reachable)
consensus_can_write() {
    # Must be leader
    [ "$ROLE" = "leader" ] || return 1

    local reachable=1  # Count self
    while IFS= read -r peer; do
        [ -z "$peer" ] && continue
        if curl -sf --max-time 0.1 "http://${peer}/v1/sys/health" >/dev/null 2>&1; then
            (( reachable++ ))
        fi
    done < <(consensus_get_peers)

    local majority
    majority=$(consensus_majority)
    (( reachable >= majority ))
}

# ── Public API ────────────────────────────────────────────────────────────────
consensus_is_leader() {
    [ "$ROLE" = "leader" ]
}

consensus_get_leader_host() {
    echo "$LEADER_HOST"
}

consensus_get_health() {
    local sealed="${1:-true}"
    printf '{"sealed":%s,"leader":"%s","term":%d,"node_id":"%s","role":"%s"}' \
        "$sealed" "${LEADER_ID:-}" "$CURRENT_TERM" "$NODE_ID" "$ROLE"
}

# ── Start consensus engine ────────────────────────────────────────────────────
consensus_init() {
    log_info "CONSENSUS: Initialising node=$NODE_ID peers=$PEERS"
    LAST_HEARTBEAT=$(date +%s%3N 2>/dev/null || echo $(( $(date +%s) * 1000 )))

    consensus_election_watcher &
    WATCHER_PID=$!
    log_info "CONSENSUS: Election watcher PID=$WATCHER_PID"
}