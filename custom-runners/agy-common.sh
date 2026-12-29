#!/bin/bash
# Shared helper to run Google Antigravity CLI (agy) with strict timeout,
# fatal-error hang detection, and clean process-group cleanup.

AGY_BIN="/home/cmswh/.gemini/bin/agy"

# Populated by run_agy_with_guard:
AGY_OUTPUT=""
AGY_ERROR_REASON=""

run_agy_with_guard() {
    local prompt="$1"
    local max_sec="${AGY_MAX_SEC:-9000}"           # 2.5 hour hard cap
    local print_timeout="${AGY_PRINT_TIMEOUT:-140m}" # agy internal print timeout
    local idle_sec="${AGY_IDLE_SEC:-1200}"         # 20 min without LLM turn/output activity
    local work_dir="${2:-/home/cmswh}"

    AGY_OUTPUT=""
    AGY_ERROR_REASON=""

    if [ ! -x "$AGY_BIN" ]; then
        AGY_ERROR_REASON="Antigravity CLI not found or not executable at $AGY_BIN"
        return 1
    fi

    local tag="paperclip-agy-${$}-$(date +%s)"
    local out_file="/tmp/${tag}.out"
    local cli_log="/tmp/${tag}.log"
    : > "$out_file"
    : > "$cli_log"

    local start_ts
    start_ts=$(date +%s)
    local last_activity_ts="$start_ts"
    local last_stream_count=0
    local last_out_size=0

    # Launch agy in its own session/process group via setsid so we can kill all descendants cleanly.
    local use_setsid=false
    if command -v setsid >/dev/null 2>&1; then
        use_setsid=true
    fi

    if [ "$use_setsid" = "true" ]; then
        setsid bash -c 'cd "$1" 2>/dev/null || true; shift; exec "$@"' _ \
            "$work_dir" "$AGY_BIN" \
            -p "$prompt" \
            --print-timeout "$print_timeout" \
            --log-file "$cli_log" \
            --dangerously-skip-permissions \
            > "$out_file" 2>&1 &
    else
        (
            cd "$work_dir" 2>/dev/null || true
            exec "$AGY_BIN" \
                -p "$prompt" \
                --print-timeout "$print_timeout" \
                --log-file "$cli_log" \
                --dangerously-skip-permissions \
                > "$out_file" 2>&1
        ) &
    fi
    local agy_pid=$!

    local killed_reason=""
    while kill -0 "$agy_pid" 2>/dev/null; do
        sleep 5

        if ! kill -0 "$agy_pid" 2>/dev/null; then
            break
        fi

        local now_ts
        now_ts=$(date +%s)
        local elapsed=$((now_ts - start_ts))

        # 1. Detect fatal executor error where agy -p sometimes hangs in background polling loops
        if grep -q "agent executor error:" "$cli_log" 2>/dev/null; then
            sleep 5
            if kill -0 "$agy_pid" 2>/dev/null; then
                local err_line
                err_line=$(grep "agent executor error:" "$cli_log" | tail -n 1 | sed 's/^.*agent executor error: //')
                killed_reason="Antigravity CLI hit fatal executor error and stalled: ${err_line:-unknown error}"
                break
            else
                break
            fi
        fi

        # 2. Check genuine activity (output file growth or new streamGenerateContent turns)
        local cur_out_size=0
        cur_out_size=$(stat -c %s "$out_file" 2>/dev/null || echo 0)
        cur_out_size="${cur_out_size//[^0-9]/}"
        cur_out_size="${cur_out_size:-0}"

        local cur_stream_count=0
        cur_stream_count=$(grep -c "streamGenerateContent" "$cli_log" 2>/dev/null || true)
        cur_stream_count="${cur_stream_count//[^0-9]/}"
        cur_stream_count="${cur_stream_count:-0}"

        if [ "$cur_out_size" -gt "$last_out_size" ] || [ "$cur_stream_count" -gt "$last_stream_count" ]; then
            last_activity_ts="$now_ts"
            last_out_size="$cur_out_size"
            last_stream_count="$cur_stream_count"
        fi

        local idle_elapsed=$((now_ts - last_activity_ts))

        # 3. Enforce max runtime cap
        if [ "$elapsed" -ge "$max_sec" ]; then
            killed_reason="Timed out after ${elapsed}s (hard limit ${max_sec}s reached)"
            break
        fi

        # 4. Enforce idle/no-response cap (ignores 6-min background model/token polling)
        if [ "$idle_elapsed" -ge "$idle_sec" ]; then
            local last_err
            last_err=$(grep -E "Run: attempt|UNAVAILABLE|RESOURCE_EXHAUSTED|E[0-9]{4} " "$cli_log" 2>/dev/null | tail -n 1 || true)
            killed_reason="No LLM response or output progress for ${idle_elapsed}s${last_err:+ (last log: $last_err)}"
            break
        fi
    done

    local rc=0
    if [ -n "$killed_reason" ]; then
        echo "[agy-guard] Stopping stalled agy (PID $agy_pid): $killed_reason" >&2
        if [ "$use_setsid" = "true" ]; then
            kill -TERM -- "-$agy_pid" 2>/dev/null || true
        fi
        pkill -TERM -P "$agy_pid" 2>/dev/null || true
        kill -TERM "$agy_pid" 2>/dev/null || true
        sleep 3
        if [ "$use_setsid" = "true" ]; then
            kill -KILL -- "-$agy_pid" 2>/dev/null || true
        fi
        pkill -KILL -P "$agy_pid" 2>/dev/null || true
        kill -KILL "$agy_pid" 2>/dev/null || true
        wait "$agy_pid" 2>/dev/null || true
        rc=124
    else
        wait "$agy_pid" || rc=$?
    fi

    AGY_OUTPUT=$(cat "$out_file" 2>/dev/null || true)

    # Check if CLI logged a fatal executor error even if it exited
    if grep -q "agent executor error:" "$cli_log" 2>/dev/null; then
        local err_line
        err_line=$(grep "agent executor error:" "$cli_log" | tail -n 1 | sed 's/^.*agent executor error: //')
        AGY_ERROR_REASON="${killed_reason:-Antigravity CLI executor error: $err_line}"
        rm -f "$out_file" "$cli_log"
        return 1
    fi

    if [ -n "$killed_reason" ]; then
        AGY_ERROR_REASON="$killed_reason"
        rm -f "$out_file" "$cli_log"
        return 124
    fi

    if [ "$rc" -ne 0 ]; then
        local tail_log
        tail_log=$(tail -n 5 "$cli_log" 2>/dev/null | tr '\n' ' ' || true)
        AGY_ERROR_REASON="Antigravity CLI exited with code $rc${tail_log:+ ($tail_log)}"
        rm -f "$out_file" "$cli_log"
        return "$rc"
    fi

    # Guard against empty output
    local trimmed
    trimmed=$(printf '%s' "$AGY_OUTPUT" | tr -d '[:space:]')
    if [ -z "$trimmed" ]; then
        AGY_ERROR_REASON="Antigravity CLI exited 0 but returned empty output"
        rm -f "$out_file" "$cli_log"
        return 1
    fi

    rm -f "$out_file" "$cli_log"
    return 0
}

resolve_paperclip_task_id() {
    local api_url="$1"
    local auth_header="$2"
    local company_id="$3"
    local agent_id="$4"
    local include_blocked="${5:-false}"

    local task_id="${PAPERCLIP_TASK_ID:-}"
    if [ -z "$task_id" ] || [ "$task_id" = "null" ]; then
        task_id="${PAPERCLIP_ISSUE_ID:-}"
    fi
    if { [ -z "$task_id" ] || [ "$task_id" = "null" ]; } && [ -n "${PAPERCLIP_RUN_ID:-}" ] && [ "${PAPERCLIP_RUN_ID}" != "none" ]; then
        task_id=$(curl -s -H "$auth_header" "$api_url/heartbeat-runs/$PAPERCLIP_RUN_ID" 2>/dev/null | jq -r '.contextSnapshot.issueId // .contextSnapshot.taskId // empty' || true)
    fi
    if [ -z "$task_id" ] || [ "$task_id" = "null" ]; then
        local run_id="${PAPERCLIP_RUN_ID:-}"
        if [ "$include_blocked" = "true" ]; then
            task_id=$(curl -s -H "$auth_header" "$api_url/companies/$company_id/issues?assigneeAgentId=$agent_id" 2>/dev/null | jq -r --arg run "$run_id" '[.[] | select((.status == "in_progress" and (.checkoutRunId == null or .checkoutRunId == $run)) or .status == "todo" or .status == "blocked")][0].id // empty' || true)
        else
            task_id=$(curl -s -H "$auth_header" "$api_url/companies/$company_id/issues?assigneeAgentId=$agent_id" 2>/dev/null | jq -r --arg run "$run_id" '[.[] | select((.status == "in_progress" and (.checkoutRunId == null or .checkoutRunId == $run)) or .status == "todo")][0].id // empty' || true)
        fi
    fi
    printf '%s' "$task_id"
}

resolve_agent_id_by_name() {
    local api_url="$1"
    local auth_header="$2"
    local company_id="$3"
    local match_pattern="$4"
    local fallback_id="${5:-}"

    local found=""
    found=$(curl -s -H "$auth_header" "$api_url/companies/$company_id/agents" 2>/dev/null | \
        jq -r --arg pat "$match_pattern" \
        'if type == "array" then ([.[] | select((.name // "") | test($pat; "i"))][0].id // empty) else empty end' 2>/dev/null || true)

    if [ -n "$found" ] && [ "$found" != "null" ]; then
        printf '%s' "$found"
    else
        printf '%s' "$fallback_id"
    fi
}

paperclip_post_comment() {
    local api_url="$1"
    local auth_header="$2"
    local run_header="$3"
    local issue_id="$4"
    local body="$5"

    local payload
    payload=$(jq -n --arg b "$body" '{body: $b}')
    curl -s -X POST \
      -H "$auth_header" \
      -H "$run_header" \
      -H "Content-Type: application/json" \
      -d "$payload" \
      "$api_url/issues/$issue_id/comments"
}
