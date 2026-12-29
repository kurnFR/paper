#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/agy-common.sh"

echo "[antigravity-reviewer] Starting Antigravity Reviewer run..."
AGENT_ID="${PAPERCLIP_AGENT_ID:-3222f8cd-2507-4386-a74a-98dc8ff69b24}"
RUN_ID="${PAPERCLIP_RUN_ID:-none}"
COMPANY_ID="${PAPERCLIP_COMPANY_ID:-0cb31fe2-b2ca-4df6-897e-ba04278032c7}"

echo "[antigravity-reviewer] Agent ID: $AGENT_ID"
echo "[antigravity-reviewer] Run ID: $RUN_ID"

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

ENGINEER_ID="${PAPERCLIP_ENGINEER_ID:-$(resolve_agent_id_by_name "$API_URL" "$AUTH_HEADER" "$COMPANY_ID" "engineer" "8abd677e-59ff-4da3-a94c-023f4f32db90")}"

TASK_ID=$(resolve_paperclip_task_id "$API_URL" "$AUTH_HEADER" "$COMPANY_ID" "$AGENT_ID" "false")

if [ -z "$TASK_ID" ]; then
    echo "[antigravity-reviewer] No active or pending task found for agent, exiting cleanly."
    exit 0
fi

echo "[antigravity-reviewer] Active Task ID: $TASK_ID"

# Fetch task info from Paperclip
ISSUE_JSON=$(curl -s -H "$AUTH_HEADER" "$API_URL/issues/$TASK_ID" 2>/dev/null || echo "{}")
TASK_TITLE=$(echo "$ISSUE_JSON" | jq -r '.title // "QA Review Task"')
TASK_DESC=$(echo "$ISSUE_JSON" | jq -r '.description // "No description provided."')
PARENT_ID=$(echo "$ISSUE_JSON" | jq -r '.parentId // empty')

echo "[antigravity-reviewer] Task Title: $TASK_TITLE"
echo "[antigravity-reviewer] Parent Task ID: $PARENT_ID"

# Mark task as in_progress
curl -s -X PATCH \
  -H "$AUTH_HEADER" \
  -H "$RUN_HEADER" \
  -H "Content-Type: application/json" \
  -d '{"status": "in_progress"}' \
  "$API_URL/issues/$TASK_ID" >/dev/null 2>&1 || true

# Gather parent context & sibling execution report so reviewer doesn't search blindly
EXTRA_CONTEXT=""
if [ -n "$PARENT_ID" ]; then
    PARENT_JSON=$(curl -s -H "$AUTH_HEADER" "$API_URL/issues/$PARENT_ID" 2>/dev/null || echo "{}")
    PARENT_DESC=$(echo "$PARENT_JSON" | jq -r '.description // empty')
    if [ -n "$PARENT_DESC" ]; then
        EXTRA_CONTEXT="${EXTRA_CONTEXT}
Original Request Description:
${PARENT_DESC}
"
    fi

    SIBLINGS_JSON=$(curl -s -H "$AUTH_HEADER" "$API_URL/companies/$COMPANY_ID/issues?parentId=$PARENT_ID" 2>/dev/null || echo "[]")
    DEV_SUBTASK_ID=$(echo "$SIBLINGS_JSON" | jq -r --arg self "$TASK_ID" '[.[] | select(.id != $self and .status == "done")][-1].id // empty')
    if [ -n "$DEV_SUBTASK_ID" ]; then
        DEV_COMMENTS=$(curl -s -H "$AUTH_HEADER" "$API_URL/issues/$DEV_SUBTASK_ID/comments" 2>/dev/null || echo "[]")
        LAST_DEV_REPORT=$(echo "$DEV_COMMENTS" | jq -r '.[-1].body // empty' | head -c 4000)
        if [ -n "$LAST_DEV_REPORT" ]; then
            EXTRA_CONTEXT="${EXTRA_CONTEXT}
Latest Engineer Execution Report:
${LAST_DEV_REPORT}
"
        fi
    fi
fi

echo "[antigravity-reviewer] Running Antigravity CLI (agy) with timeout/error guard..."
PROMPT="You are Antigravity Reviewer, the QA, Security, and Architecture Reviewer for Paperclip.
Your task title: $TASK_TITLE
Task instructions:
$TASK_DESC
$EXTRA_CONTEXT

Please inspect the deliverables created for this project:
1. Examine the exact code files, test suites, or execution outputs mentioned above (stay focused on the target project; do not scan unrelated directories).
2. Check for syntax correctness, runtime errors, edge cases, bugs, or quality flaws.
3. If you find bugs or failing tests, clearly document:
   - The specific bug or error
   - Steps to reproduce
   - Proposed fix for the engineer
4. End your review with EXACTLY ONE of the following verdict lines:
   VERDICT: APPROVED
   or
   VERDICT: REJECTED - <one-line summary of bug>"

TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S %Z')

if ! run_agy_with_guard "$PROMPT"; then
    echo "[antigravity-reviewer] Reviewer run failed or timed out: $AGY_ERROR_REASON"
    PARTIAL_SNIPPET=""
    if [ -n "$AGY_OUTPUT" ]; then
        PARTIAL_SNIPPET=$(printf '%s' "$AGY_OUTPUT" | tail -c 1500)
    fi

    FAIL_BODY=$(cat <<EOF
## ❌ Antigravity Reviewer — QA Run Interrupted / Timed Out

**Timestamp:** $TIMESTAMP  
**Task:** $TASK_TITLE  
**Reason:** $AGY_ERROR_REASON

${PARTIAL_SNIPPET:+### Partial Output Before Failure:
\`\`\`
$PARTIAL_SNIPPET
\`\`\`
}
---
⚠️ **Action Required:** This review did **not** complete and was **not** approved. Task moved to **blocked** so it does not hang. Move back to **todo** to retry.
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

    echo "[antigravity-reviewer] Handled failure cleanly without hanging."
    exit 0
fi

REVIEW_OUTPUT="$AGY_OUTPUT"

# Check verdict explicitly first so prose like "no bug found" with VERDICT: APPROVED does not false-positive
IS_REJECTED=false
if echo "$REVIEW_OUTPUT" | grep -qiE "VERDICT:[[:space:]]*REJECTED"; then
    IS_REJECTED=true
elif echo "$REVIEW_OUTPUT" | grep -qiE "VERDICT:[[:space:]]*APPROVED"; then
    IS_REJECTED=false
elif echo "$REVIEW_OUTPUT" | grep -qiE "^[[:space:]]*(BUG[[:space:]]+FOUND|TESTS?[[:space:]]+FAILED)"; then
    IS_REJECTED=true
fi

if [ "$IS_REJECTED" = "true" ]; then
    echo "[antigravity-reviewer] Findings detected: REJECTED / BUGS FOUND."
    
    BODY=$(cat <<EOF
## ⚠️ Antigravity Reviewer — QA Audit: BUGS FOUND

**Review Timestamp:** $TIMESTAMP  
**Task:** $TASK_TITLE  
**Verdict:** **REJECTED (Needs Fix)**

### Review Findings & Identified Bugs:
$REVIEW_OUTPUT

---
🚨 **Action Taken:** Creating a Bugfix task for Antigravity Engineer. This QA task will remain pending until resolved.
EOF
)
    PAYLOAD=$(jq -n --arg b "$BODY" '{"body": $b}')
    curl -s -X POST \
      -H "$AUTH_HEADER" \
      -H "$RUN_HEADER" \
      -H "Content-Type: application/json" \
      -d "$PAYLOAD" \
      "$API_URL/issues/$TASK_ID/comments"

    # Create Bugfix subtask for Antigravity Engineer
    EFFECTIVE_PARENT="${PARENT_ID:-$TASK_ID}"
    BUG_PAYLOAD=$(jq -n \
      --arg title "Bugfix: $TASK_TITLE" \
      --arg desc "Antigravity Reviewer found issues during QA review:\n\n$REVIEW_OUTPUT\n\nPlease fix the bug and verify correctness." \
      --arg parent "$EFFECTIVE_PARENT" \
      --arg assignee "$ENGINEER_ID" \
      '{title: $title, description: $desc, parentId: $parent, assigneeAgentId: $assignee, status: "todo", priority: "high"}')
      
    BUG_RES=$(curl -s -X POST \
      -H "$AUTH_HEADER" \
      -H "$RUN_HEADER" \
      -H "Content-Type: application/json" \
      -d "$BUG_PAYLOAD" \
      "$API_URL/companies/$COMPANY_ID/issues")
      
    BUG_ID=$(echo "$BUG_RES" | jq -r '.id // empty')
    BUG_IDENTIFIER=$(echo "$BUG_RES" | jq -r '.identifier // "Bugfix Task"')
    echo "[antigravity-reviewer] Created bugfix task: $BUG_IDENTIFIER ($BUG_ID) assigned to Engineer"

    # Block current QA task until Bugfix task is completed
    if [ -n "$BUG_ID" ]; then
        BLOCK_PAYLOAD=$(jq -n --arg bid "$BUG_ID" '{blockedByIssueIds: [$bid], status: "todo"}')
        curl -s -X PATCH \
          -H "$AUTH_HEADER" \
          -H "$RUN_HEADER" \
          -H "Content-Type: application/json" \
          -d "$BLOCK_PAYLOAD" \
          "$API_URL/issues/$TASK_ID" >/dev/null 2>&1 || true
    fi

else
    echo "[antigravity-reviewer] Review verdict: APPROVED."
    
    BODY=$(cat <<EOF
## ✅ Antigravity Reviewer — QA Audit: APPROVED

**Review Timestamp:** $TIMESTAMP  
**Task:** $TASK_TITLE  
**Verdict:** **APPROVED (PASS)**

### Review Findings & Output:
$REVIEW_OUTPUT

---
✓ **QA Sign-Off:** Implementation passes verification, syntax checks, and quality standards.
EOF
)
    PAYLOAD=$(jq -n --arg b "$BODY" '{"body": $b}')
    curl -s -X POST \
      -H "$AUTH_HEADER" \
      -H "$RUN_HEADER" \
      -H "Content-Type: application/json" \
      -d "$PAYLOAD" \
      "$API_URL/issues/$TASK_ID/comments"

    # Mark QA task as done
    echo "[antigravity-reviewer] Marking review task as done..."
    curl -s -X PATCH \
      -H "$AUTH_HEADER" \
      -H "$RUN_HEADER" \
      -H "Content-Type: application/json" \
      -d '{"status": "done"}' \
      "$API_URL/issues/$TASK_ID"
fi

echo "[antigravity-reviewer] Finished turn."
exit 0
