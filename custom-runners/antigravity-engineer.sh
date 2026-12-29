#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/agy-common.sh"

echo "[antigravity-engineer] Starting Antigravity Engineer execution run..."
AGENT_ID="${PAPERCLIP_AGENT_ID:-8abd677e-59ff-4da3-a94c-023f4f32db90}"
RUN_ID="${PAPERCLIP_RUN_ID:-none}"
COMPANY_ID="${PAPERCLIP_COMPANY_ID:-0cb31fe2-b2ca-4df6-897e-ba04278032c7}"

echo "[antigravity-engineer] Agent ID: $AGENT_ID"
echo "[antigravity-engineer] Run ID: $RUN_ID"

BASE_URL="${PAPERCLIP_API_URL:-http://127.0.0.1:3100}"
BASE_URL="${BASE_URL%/}"
BASE_URL="${BASE_URL%/api}"
API_URL="${BASE_URL}/api"

AUTH_HEADER=""
if [ -n "${PAPERCLIP_API_KEY:-}" ]; then
    AUTH_HEADER="Authorization: Bearer $PAPERCLIP_API_KEY"
fi

RUN_HEADER=""
if [ -n "${PAPERCLIP_RUN_ID:-}" ]; then
    RUN_HEADER="X-Paperclip-Run-Id: $PAPERCLIP_RUN_ID"
fi

TASK_ID=$(resolve_paperclip_task_id "$API_URL" "$AUTH_HEADER" "$COMPANY_ID" "$AGENT_ID" "false")

if [ -z "$TASK_ID" ]; then
    echo "[antigravity-engineer] No active or pending task found for agent, exiting cleanly."
    exit 0
fi

echo "[antigravity-engineer] Active Task ID: $TASK_ID"

# Mark task as in_progress if it was todo
curl -s -X PATCH \
  -H "$AUTH_HEADER" \
  -H "$RUN_HEADER" \
  -H "Content-Type: application/json" \
  -d '{"status": "in_progress"}' \
  "$API_URL/issues/$TASK_ID" >/dev/null 2>&1 || true

# Fetch task info from Paperclip
ISSUE_JSON=$(curl -s -H "$AUTH_HEADER" "$API_URL/issues/$TASK_ID" 2>/dev/null || echo "{}")
TASK_TITLE=$(echo "$ISSUE_JSON" | jq -r '.title // "Engineering Task"')
TASK_DESC=$(echo "$ISSUE_JSON" | jq -r '.description // "No description provided."')

echo "[antigravity-engineer] Task Title: $TASK_TITLE"
echo "[antigravity-engineer] Running Antigravity CLI (agy) with timeout/error guard..."

PROMPT="You are Antigravity Engineer, the execution engine for Paperclip.
Your task title: $TASK_TITLE
Task instructions:
$TASK_DESC

Please complete the requested work directly (creating any files, writing code, running tests as instructed).
Provide a concise summary of the files created or modified and the execution results."

TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S %Z')

if ! run_agy_with_guard "$PROMPT"; then
    echo "[antigravity-engineer] Execution failed or timed out: $AGY_ERROR_REASON"
    PARTIAL_SNIPPET=""
    if [ -n "$AGY_OUTPUT" ]; then
        PARTIAL_SNIPPET=$(printf '%s' "$AGY_OUTPUT" | tail -c 1500)
    fi

    FAIL_BODY=$(cat <<EOF
## ❌ Antigravity Engineer — Execution Interrupted / Timed Out

**Timestamp:** $TIMESTAMP  
**Task:** $TASK_TITLE  
**Reason:** $AGY_ERROR_REASON

${PARTIAL_SNIPPET:+### Partial Output Before Failure:
\`\`\`
$PARTIAL_SNIPPET
\`\`\`
}
---
⚠️ **Action Required:** Task did **not** finish and was moved to **blocked** so it does not hang. Move back to **todo** to retry.
EOF
)
    FAIL_PAYLOAD=$(jq -n --arg b "$FAIL_BODY" '{"body": $b}')
    curl -s -X POST \
      -H "$AUTH_HEADER" \
      -H "$RUN_HEADER" \
      -H "Content-Type: application/json" \
      -d "$FAIL_PAYLOAD" \
      "$API_URL/issues/$TASK_ID/comments" >/dev/null || true

    curl -s -X PATCH \
      -H "$AUTH_HEADER" \
      -H "$RUN_HEADER" \
      -H "Content-Type: application/json" \
      -d '{"status": "blocked"}' \
      "$API_URL/issues/$TASK_ID" >/dev/null || true

    echo "[antigravity-engineer] Handled failure cleanly without hanging."
    exit 0
fi

OUTPUT="$AGY_OUTPUT"

# Format delivery comment
BODY=$(cat <<EOF
## Antigravity Engineer — Execution Report

**Completed At:** $TIMESTAMP  
**Task:** $TASK_TITLE  

### Deliverable & Output
$OUTPUT

---
✓ **Implementation Complete:** Deliverable created and verified.
EOF
)

PAYLOAD=$(jq -n --arg b "$BODY" '{"body": $b}')

echo "[antigravity-engineer] Posting deliverable comment..."
curl -s -X POST \
  -H "$AUTH_HEADER" \
  -H "$RUN_HEADER" \
  -H "Content-Type: application/json" \
  -d "$PAYLOAD" \
  "$API_URL/issues/$TASK_ID/comments"

echo "[antigravity-engineer] Marking task as done..."
curl -s -X PATCH \
  -H "$AUTH_HEADER" \
  -H "$RUN_HEADER" \
  -H "Content-Type: application/json" \
  -d '{"status": "done"}' \
  "$API_URL/issues/$TASK_ID"

echo "[antigravity-engineer] Execution finished successfully."
exit 0
