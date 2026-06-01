#!/usr/bin/env bash
# lib/http.sh — HTTP server using socat, request parser and router

# ── Start HTTP server ─────────────────────────────────────────────────────────
# Usage: http_serve <port> <dispatcher_function>
http_serve() {
    local port="$1"
    local dispatcher="$2"

    log_info "HTTP: Listening on :$port"

    # socat accepts each connection and calls this process with a pipe
    while true; do
        socat TCP-LISTEN:"${port}",reuseaddr,fork \
            SYSTEM:"
                # Read HTTP request
                read -r request_line
                request_line=\$(echo \"\$request_line\" | tr -d '\r')

                # Parse method and path
                method=\$(echo \"\$request_line\" | awk '{print \$1}')
                full_path=\$(echo \"\$request_line\" | awk '{print \$2}')

                # Read headers
                auth_header=\"\"
                content_length=0
                while IFS= read -r header; do
                    header=\$(echo \"\$header\" | tr -d '\r')
                    [ -z \"\$header\" ] && break
                    case \"\$header\" in
                        Authorization:*|authorization:*)
                            auth_header=\$(echo \"\$header\" | sed 's/^[Aa]uthorization: Bearer //')
                            ;;
                        Content-Length:*|content-length:*)
                            content_length=\$(echo \"\$header\" | awk -F': ' '{print \$2}')
                            ;;
                    esac
                done

                # Read body
                body=\"\"
                if [ \"\$content_length\" -gt 0 ] 2>/dev/null; then
                    body=\$(dd bs=1 count=\"\$content_length\" 2>/dev/null)
                fi

                # Dispatch
                source /app/lib/crypto.sh
                source /app/lib/storage.sh
                source /app/lib/auth.sh
                source /app/lib/audit.sh
                source /app/lib/lease.sh
                source /app/lib/dynamic.sh
                source /app/lib/consensus.sh

                ${dispatcher} \"\$method\" \"\$full_path\" \"\$auth_header\" \"\$body\"
            " 2>/dev/null &
        wait $! 2>/dev/null || true
    done
}

# ── Simpler socat-based server (recommended) ──────────────────────────────────
# Uses a worker script for each connection for proper variable isolation
http_serve_v2() {
    local port="$1"

    log_info "HTTP: Serving on :$port"

    socat TCP-LISTEN:"${port}",reuseaddr,fork \
        EXEC:"/app/bin/strongbox-worker" 2>/dev/null &

    HTTP_SERVER_PID=$!
    log_info "HTTP: Server PID=$HTTP_SERVER_PID"

    # Wait — this blocks until server dies
    wait $HTTP_SERVER_PID
}

# ── Parse raw HTTP request from stdin ─────────────────────────────────────────
# Sets: HTTP_METHOD, HTTP_PATH, HTTP_TOKEN, HTTP_BODY
http_parse_request() {
    # Read request line
    read -r HTTP_REQUEST_LINE
    HTTP_REQUEST_LINE=$(echo "$HTTP_REQUEST_LINE" | tr -d '\r\n')

    HTTP_METHOD=$(echo "$HTTP_REQUEST_LINE" | awk '{print $1}')
    HTTP_PATH=$(echo "$HTTP_REQUEST_LINE"   | awk '{print $2}')

    # Read all headers
    HTTP_TOKEN=""
    local content_length=0

    while IFS= read -r header; do
        header=$(echo "$header" | tr -d '\r\n')
        [ -z "$header" ] && break

        case "$header" in
            [Aa]uthorization:*)
                HTTP_TOKEN=$(echo "$header" | sed 's/^[Aa]uthorization:[[:space:]]*[Bb]earer[[:space:]]*//')
                ;;
            [Cc]ontent-[Ll]ength:*)
                content_length=$(echo "$header" | awk -F':[[:space:]]*' '{print $2}')
                ;;
        esac
    done

    # Read body
    HTTP_BODY=""
    if [ "${content_length:-0}" -gt 0 ] 2>/dev/null; then
        HTTP_BODY=$(head -c "$content_length")
    fi
}

# ── Response helpers ──────────────────────────────────────────────────────────
http_respond() {
    local status="$1"
    local body="${2:-}"
    local content_type="${3:-application/json}"

    local length=${#body}

    printf 'HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nX-Node-ID: %s\r\n\r\n%s' \
        "$status" "$content_type" "$length" "${NODE_ID:-node}" "$body"
}

http_200() { http_respond "200 OK" "$1"; }
http_201() { http_respond "201 Created" "$1"; }
http_204() { printf 'HTTP/1.1 204 No Content\r\nX-Node-ID: %s\r\n\r\n' "${NODE_ID:-node}"; }
http_307() {
    local location="$1"
    printf 'HTTP/1.1 307 Temporary Redirect\r\nLocation: %s\r\nX-Node-ID: %s\r\n\r\n' \
        "$location" "${NODE_ID:-node}"
}
http_400() { http_respond "400 Bad Request" "${1:-{\"error\":\"bad request\"}}"; }
http_401() { http_respond "401 Unauthorized" "${1:-{\"error\":\"unauthorized\"}}"; }
http_403() { http_respond "403 Forbidden" "${1:-{\"error\":\"forbidden\"}}"; }
http_404() { http_respond "404 Not Found" '{"error":"not found"}'; }
http_503() { http_respond "503 Service Unavailable" "${1:-{\"error\":\"service unavailable\"}}"; }
http_500() { http_respond "500 Internal Server Error" "${1:-{\"error\":\"internal error\"}}"; }