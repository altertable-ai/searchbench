#!/usr/bin/env bash
# Shared HTTP client for the hosted Altertable adapter.
#
# Same shape as ClickBench/altertable: Basic auth, POST /query, POST /upload.
# Catalog, schema, and table must already be names the API will accept; this
# file does not create a catalog.

: "${ALTERTABLE_API_URL:=https://api.altertable.ai}"
: "${ALTERTABLE_CATALOG:=searchbench}"
: "${ALTERTABLE_SCHEMA:=main}"
: "${ALTERTABLE_TABLE:=otel_logs}"
: "${ALTERTABLE_COMPUTE_SIZE:=L}"
: "${ALTERTABLE_INDEX_MEMORY_MB:=2048}"
: "${ALTERTABLE_BUILD_BATCH:=4}"
ALTERTABLE_API_URL="${ALTERTABLE_API_URL%/}"

AT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Touched by ./stop and removed by ./start. ./check fails while it exists so
# the driver's stop/start cycle between queries returns immediately. A remote
# warehouse has no local page cache to drop; the flag only keeps that cycle
# from blocking for 60s on a check that would otherwise still succeed.
AT_STOPPED="${AT_DIR}/.stopped"

# Set by at_sql: server query id and the POST's client round-trip seconds.
AT_QUERY_ID=""
AT_TIME_TOTAL=""

at_require_config() {
    if [[ -z "${ALTERTABLE_USERNAME:-}" || -z "${ALTERTABLE_PASSWORD:-}" ]]; then
        echo "ALTERTABLE_USERNAME and ALTERTABLE_PASSWORD must be set" >&2
        exit 1
    fi
    local name
    for name in ALTERTABLE_CATALOG ALTERTABLE_SCHEMA ALTERTABLE_TABLE; do
        if [[ ! "${!name}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
            echo "$name must be a simple identifier (got '${!name}')" >&2
            exit 1
        fi
    done
    if [[ -z "${AT_AUTH:-}" ]]; then
        AT_AUTH=$(printf '%s' "${ALTERTABLE_USERNAME}:${ALTERTABLE_PASSWORD}" | base64 | tr -d '\n')
    fi
    AT_TABLE_SQL="${ALTERTABLE_CATALOG}.${ALTERTABLE_SCHEMA}.${ALTERTABLE_TABLE}"
    AT_INDEX_SQL="${ALTERTABLE_CATALOG}.${ALTERTABLE_SCHEMA}.${ALTERTABLE_TABLE}_fts"
}

# Split a default-format /query body (JSONL) into data rows on stdout.
# Line 1 is metadata, line 2 is the column-name array, the rest are rows.
# A {"error": ...} object anywhere fails the call.
at_parse_response() {
    local file="$1" line_no=0 line
    AT_QUERY_ID=""
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        if [[ -z "$line" ]]; then
            continue
        fi
        line_no=$((line_no + 1))
        if [[ "$line" == "{"* ]]; then
            if jq -e 'type == "object" and (.error != null)' >/dev/null 2>&1 <<<"$line"; then
                echo "SQL error: $(jq -r '.error' <<<"$line")" >&2
                return 1
            fi
            if [[ "$line_no" -eq 1 ]]; then
                AT_QUERY_ID=$(jq -r '.query_id // empty' <<<"$line" 2>/dev/null || true)
            fi
            continue
        fi
        # Column names. Data rows are also JSON arrays, starting on line 3.
        if [[ "$line_no" -eq 2 && "$line" == "["* ]]; then
            continue
        fi
        printf '%s\n' "$line"
    done <"$file"
}

# Run one statement. Data rows (JSON arrays, one per line) on stdout.
# Stderr stays free of bare numbers so ./query can append the timing itself.
at_sql() {
    local sql="$1" body http_and_time http rc=0
    local -a curl_args
    at_require_config
    body=$(mktemp)
    curl_args=(
        -sS --connect-timeout 15
        -o "$body" -w '%{http_code} %{time_total}'
        -X POST "$ALTERTABLE_API_URL/query"
        -H "Authorization: Basic ${AT_AUTH}"
        -H 'Content-Type: application/json'
    )
    if [[ -n "${AT_CURL_MAX_TIME:-}" ]]; then
        curl_args+=(--max-time "$AT_CURL_MAX_TIME")
    fi
    http_and_time=$(curl "${curl_args[@]}" \
        --data-binary "$(jq -n \
            --arg statement "$sql" \
            --arg catalog "$ALTERTABLE_CATALOG" \
            --arg schema "$ALTERTABLE_SCHEMA" \
            --arg compute_size "$ALTERTABLE_COMPUTE_SIZE" \
            '{statement:$statement, catalog:$catalog, schema:$schema,
              compute_size:$compute_size, sanitize:false,
              requested_by:"searchbench"}')") || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        echo "query request failed (curl exit ${rc})" >&2
        cat "$body" >&2 || true
        rm -f "$body"
        return 1
    fi
    http="${http_and_time%% *}"
    AT_TIME_TOTAL="${http_and_time##* }"
    if [[ ! "$http" =~ ^2[0-9][0-9]$ ]]; then
        echo "query failed (HTTP ${http})" >&2
        cat "$body" >&2 || true
        rm -f "$body"
        return 1
    fi
    at_parse_response "$body" || rc=$?
    rm -f "$body"
    return "$rc"
}

# Server compute time in seconds, from GET /query/{id} .duration_ms.
# The log row is written asynchronously; retry briefly. Empty on failure.
at_duration_s() {
    local id="$1" raw dur
    [[ -n "$id" ]] || return 1
    at_require_config
    for _ in $(seq 1 15); do
        raw=$(curl -sS --connect-timeout 15 --max-time 30 \
            -H "Authorization: Basic ${AT_AUTH}" \
            "$ALTERTABLE_API_URL/query/${id}" 2>/dev/null || true)
        dur=$(jq -r 'if .duration_ms == null then empty else (.duration_ms / 1000 | tostring) end' <<<"$raw" 2>/dev/null || true)
        if [[ -n "$dur" && "$dur" != "null" ]]; then
            printf '%s' "$dur"
            return 0
        fi
        sleep 0.2
    done
    return 1
}
