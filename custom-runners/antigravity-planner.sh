#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/agy-common.sh"

echo "[antigravity-planner] Starting Antigravity Plan Improvement run..."
AGENT_ID="${PAPERCLIP_AGENT_ID:-d746457a-4a0c-4e29-ac26-30c198b52e80}"
RUN_ID="${PAPERCLIP_RUN_ID:-none}"
COMPANY_ID="${PAPERCLIP_COMPANY_ID:-0cb31fe2-b2ca-4df6-897e-ba04278032c7}"

echo "[antigravity-planner] Agent ID: $AGENT_ID"
echo "[antigravity-planner] Run ID: $RUN_ID"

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
    echo "[antigravity-planner] No active planning task found for agent, exiting cleanly."
    exit 0
fi

echo "[antigravity-planner] Active Task ID: $TASK_ID"

# Mark task as in_progress
curl -s -X PATCH \
  -H "$AUTH_HEADER" \
  -H "$RUN_HEADER" \
  -H "Content-Type: application/json" \
  -d '{"status": "in_progress"}' \
  "$API_URL/issues/$TASK_ID" >/dev/null 2>&1 || true

# Fetch task info from Paperclip
ISSUE_JSON=$(curl -s -H "$AUTH_HEADER" "$API_URL/issues/$TASK_ID" 2>/dev/null || echo "{}")
TASK_TITLE=$(echo "$ISSUE_JSON" | jq -r '.title // "System Improvement Planning"')
TASK_DESC=$(echo "$ISSUE_JSON" | jq -r '.description // "Analyze codebase and design improvement proposals."')

echo "[antigravity-planner] Task Title: $TASK_TITLE"
echo "[antigravity-planner] Running Antigravity CLI (agy) with timeout/error guard..."

PROMPT="You are Antigravity Plan Improvement, the Chief Architect and Improvement Planner for Paperclip.
Your task title: $TASK_TITLE
Task instructions:
$TASK_DESC

Please inspect the existing codebase or topic and formulate a high-value improvement proposal.
Structure your proposal with:
1. Executive Summary & Objective
2. Current State Analysis & Pain Points
3. Proposed Architectural / Code Changes (with file paths or components)
4. Benefits (Performance, Reliability, Security, or Maintainability)
5. Execution Steps for the Engineering Team

Keep it clear, actionable, and professional."

TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S %Z')

if ! run_agy_with_guard "$PROMPT"; then
    echo "[antigravity-planner] Planning failed or timed out: $AGY_ERROR_REASON"
    FAIL_BODY=$(cat <<EOF
## ❌ Antigravity Plan Improvement — Run Interrupted / Timed Out

**Timestamp:** $TIMESTAMP  
**Task:** $TASK_TITLE  
**Reason:** $AGY_ERROR_REASON

---
⚠️ **Action Required:** Planning did **not** complete and was moved to **blocked**. Move back to **todo** to retry.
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

    echo "[antigravity-planner] Handled failure cleanly without hanging."
    exit 0
fi

PLAN_OUTPUT="$AGY_OUTPUT"

# Create the Proposal Issue in Paperclip with status = "backlog" (Awaiting Human Approval)
PROPOSAL_TITLE="[PROPOSAL] Improvement Plan: $TASK_TITLE"
PROPOSAL_DESC="## Improvement Proposal (Awaiting Human Approval)

**Originating Request:** $TASK_TITLE  
**Author:** Antigravity Plan Improvement  
**Created:** $TIMESTAMP  

---

$PLAN_OUTPUT
"

PROPOSAL_PAYLOAD=$(jq -n \
  --arg title "$PROPOSAL_TITLE" \
  --arg desc "$PROPOSAL_DESC" \
  '{title: $title, description: $desc, status: "backlog", priority: "medium"}')

PROPOSAL_RES=$(curl -s -X POST \
  -H "$AUTH_HEADER" \
  -H "$RUN_HEADER" \
  -H "Content-Type: application/json" \
  -d "$PROPOSAL_PAYLOAD" \
  "$API_URL/companies/$COMPANY_ID/issues")

PROPOSAL_ID=$(echo "$PROPOSAL_RES" | jq -r '.id // empty')
PROPOSAL_IDENTIFIER=$(echo "$PROPOSAL_RES" | jq -r '.identifier // "New Proposal"')

echo "[antigravity-planner] Created Backlog Proposal: $PROPOSAL_IDENTIFIER ($PROPOSAL_ID)"

# Post comment on the newly created proposal explaining the approval gate
if [ -n "$PROPOSAL_ID" ]; then
    APPROVAL_BODY=$(cat <<EOF
## 📋 Human Approval Gate Required

This proposal was formulated by **Antigravity Plan Improvement** and placed in **Backlog**.

### 🔒 Safety & Governance:
- **No agent will execute this plan automatically** while it sits in \`backlog\`.
- You maintain full control over whether and when this work is performed.

### 👉 How to Approve for Execution:
1. Review the proposed architecture and changes above.
2. If approved, change the status from **Backlog** to **Todo**, or assign this issue to **Antigravity Lead**.
3. **Antigravity Lead** will automatically wake up, delegate execution to **Antigravity Engineer**, and schedule verification with **Antigravity Reviewer**.
EOF
)
    APPROVAL_PAYLOAD=$(jq -n --arg b "$APPROVAL_BODY" '{"body": $b}')
    curl -s -X POST \
      -H "$AUTH_HEADER" \
      -H "$RUN_HEADER" \
      -H "Content-Type: application/json" \
      -d "$APPROVAL_PAYLOAD" \
      "$API_URL/issues/$PROPOSAL_ID/comments"
fi

# Post summary comment on the original planning task and mark it done
SUMMARY_BODY=$(cat <<EOF
## ✅ Improvement Plan Formulated

**Plan Identifier:** **$PROPOSAL_IDENTIFIER**  
**Status:** Placed in **Backlog** (Awaiting Your Approval)  

### Summary of Proposal:
$PLAN_OUTPUT

---
✓ The proposal is ready for your review on the Paperclip board. It will only be executed upon your approval.
EOF
)
SUMMARY_PAYLOAD=$(jq -n --arg b "$SUMMARY_BODY" '{"body": $b}')
curl -s -X POST \
  -H "$AUTH_HEADER" \
  -H "$RUN_HEADER" \
  -H "Content-Type: application/json" \
  -d "$SUMMARY_PAYLOAD" \
  "$API_URL/issues/$TASK_ID/comments"

echo "[antigravity-planner] Marking planning task as done..."
curl -s -X PATCH \
  -H "$AUTH_HEADER" \
  -H "$RUN_HEADER" \
  -H "Content-Type: application/json" \
  -d '{"status": "done"}' \
  "$API_URL/issues/$TASK_ID"

echo "[antigravity-planner] Turn completed successfully."
exit 0
