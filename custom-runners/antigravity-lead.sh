#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/agy-common.sh"

echo "[antigravity-lead] Starting Antigravity Lead (CEO) run..."
AGENT_ID="${PAPERCLIP_AGENT_ID:-399d208a-e900-4053-988e-de15e74756ce}"
RUN_ID="${PAPERCLIP_RUN_ID:-none}"
COMPANY_ID="${PAPERCLIP_COMPANY_ID:-0cb31fe2-b2ca-4df6-897e-ba04278032c7}"

echo "[antigravity-lead] Agent ID: $AGENT_ID"
echo "[antigravity-lead] Run ID: $RUN_ID"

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

TASK_ID=$(resolve_paperclip_task_id "$API_URL" "$AUTH_HEADER" "$COMPANY_ID" "$AGENT_ID" "true")

if [ -z "$TASK_ID" ]; then
    echo "[antigravity-lead] No active or pending task found for agent, exiting cleanly."
    exit 0
fi

echo "[antigravity-lead] Active Task ID: $TASK_ID"

# Fetch current task details
ISSUE_JSON=$(curl -s -H "$AUTH_HEADER" "$API_URL/issues/$TASK_ID" 2>/dev/null || echo "{}")
TASK_TITLE=$(echo "$ISSUE_JSON" | jq -r '.title // "Untitled Project"')
TASK_DESC=$(echo "$ISSUE_JSON" | jq -r '.description // ""')
TASK_STATUS=$(echo "$ISSUE_JSON" | jq -r '.status // "todo"')

echo "[antigravity-lead] Task: $TASK_TITLE (Status: $TASK_STATUS)"

# Fetch all comments on this issue for conversation context
COMMENTS_JSON=$(curl -s -H "$AUTH_HEADER" "$API_URL/issues/$TASK_ID/comments" 2>/dev/null || echo "[]")
COMMENTS_COUNT=$(echo "$COMMENTS_JSON" | jq 'length')

# Check if this task already has subtasks created
CHILDREN_JSON=$(curl -s -H "$AUTH_HEADER" "$API_URL/companies/$COMPANY_ID/issues?parentId=$TASK_ID" 2>/dev/null || echo "[]")
CHILD_COUNT=$(echo "$CHILDREN_JSON" | jq 'length')

ENGINEER_ID="${PAPERCLIP_ENGINEER_ID:-$(resolve_agent_id_by_name "$API_URL" "$AUTH_HEADER" "$COMPANY_ID" "engineer" "8abd677e-59ff-4da3-a94c-023f4f32db90")}"
REVIEWER_ID="${PAPERCLIP_REVIEWER_ID:-$(resolve_agent_id_by_name "$API_URL" "$AUTH_HEADER" "$COMPANY_ID" "reviewer|qa" "3222f8cd-2507-4386-a74a-98dc8ff69b24")}"
PLANNER_ID="${PAPERCLIP_PLANNER_ID:-$(resolve_agent_id_by_name "$API_URL" "$AUTH_HEADER" "$COMPANY_ID" "plan|architect" "d746457a-4a0c-4e29-ac26-30c198b52e80")}"

# CASE 1: Subtasks already exist — monitor and finalize
if [ "$CHILD_COUNT" -gt 0 ]; then
    echo "[antigravity-lead] Subtasks exist ($CHILD_COUNT). Checking completion status..."
    ALL_DONE=true
    PENDING_IDS=()
    BLOCKED_CHILDREN=0
    PENDING_TASKS=""
    for row in $(echo "$CHILDREN_JSON" | jq -r '.[] | @base64'); do
        _jq() {
            echo "${row}" | base64 --decode | jq -r "${1}"
        }
        C_ID=$(_jq '.id')
        C_STATUS=$(_jq '.status')
        C_IDENTIFIER=$(_jq '.identifier')
        C_TITLE=$(_jq '.title')
        if [ "$C_STATUS" != "done" ]; then
            ALL_DONE=false
            PENDING_IDS+=("$C_ID")
            if [ "$C_STATUS" = "blocked" ]; then
                BLOCKED_CHILDREN=$((BLOCKED_CHILDREN + 1))
            fi
            PENDING_TASKS="${PENDING_TASKS}\n- $C_IDENTIFIER: $C_TITLE ($C_STATUS)"
            echo "[antigravity-lead] Subtask $C_IDENTIFIER is still $C_STATUS"
        fi
    done

    if [ "$ALL_DONE" = "true" ]; then
        echo "[antigravity-lead] All subtasks completed! Finalizing project..."
        FINAL_BODY=$(cat <<EOF
## ✅ Project Completed Successfully

All delegated subtasks have been finished and verified by the team:
$(echo "$CHILDREN_JSON" | jq -r '.[] | "- **" + .identifier + ":** " + .title + " (status: " + .status + ")"')

Project **$TASK_TITLE** is now marked **done**.
EOF
)
        paperclip_post_comment "$API_URL" "$AUTH_HEADER" "$RUN_HEADER" "$TASK_ID" "$FINAL_BODY" >/dev/null || true

        curl -s -X PATCH \
          -H "$AUTH_HEADER" \
          -H "$RUN_HEADER" \
          -H "Content-Type: application/json" \
          -d '{"status": "done"}' \
          "$API_URL/issues/$TASK_ID" >/dev/null || true
    else
        echo "[antigravity-lead] Waiting on ${#PENDING_IDS[@]} unfinished subtask(s) ($BLOCKED_CHILDREN blocked)."
        if [ "$BLOCKED_CHILDREN" -gt 0 ]; then
            WAIT_OWNER="board"
            WAIT_ACTION="$BLOCKED_CHILDREN child subtask(s) are blocked and need review"
        else
            WAIT_OWNER="agent"
            WAIT_ACTION="Waiting on ${#PENDING_IDS[@]} active child subtask(s) to finish"
        fi
        PENDING_JSON=$(printf '%s\n' "${PENDING_IDS[@]}" | jq -R . | jq -s .)
        WAIT_PAYLOAD=$(jq -n \
          --arg owner "$WAIT_OWNER" \
          --arg action "$WAIT_ACTION" \
          --argjson blockers "$PENDING_JSON" \
          '{status: "blocked", blockedByIssueIds: $blockers, unblockDescriptor: {owner: $owner, action: $action}}')
        curl -s -X PATCH \
          -H "$AUTH_HEADER" \
          -H "$RUN_HEADER" \
          -H "Content-Type: application/json" \
          -d "$WAIT_PAYLOAD" \
          "$API_URL/issues/$TASK_ID" >/dev/null || true
    fi

    echo "[antigravity-lead] Finished monitoring turn."
    exit 0
fi

# CASE 2: No subtasks yet — Analyze, Clarify if needed, or Plan & Delegate
echo "[antigravity-lead] Scoping project and formulating orchestration plan..."

# Build formatted discussion history from comments
COMMENTS_FORMATTED=""
LAST_COMMENT_AUTHOR=""
LAST_COMMENT_BODY=""
if [ "$COMMENTS_COUNT" -gt 0 ]; then
    COMMENTS_FORMATTED=$(echo "$COMMENTS_JSON" | jq -r '.[] | "[" + (.authorType // "unknown") + "]: " + (.body // "") + "\n---"')
    LAST_COMMENT_AUTHOR=$(echo "$COMMENTS_JSON" | jq -r '.[-1].authorType // ""')
    LAST_COMMENT_BODY=$(echo "$COMMENTS_JSON" | jq -r '.[-1].body // ""')
fi

# Check if we already asked clarification and user has not replied yet
if [ "$TASK_STATUS" = "blocked" ] && [ "$LAST_COMMENT_AUTHOR" != "user" ] && echo "$LAST_COMMENT_BODY" | grep -qi "Clarification Needed"; then
    echo "[antigravity-lead] Clarification requested earlier and user has not replied yet. Still waiting."
    exit 0
fi

# Mark task in_progress while planning
if [ "$TASK_STATUS" != "in_progress" ]; then
    curl -s -X PATCH \
      -H "$AUTH_HEADER" \
      -H "$RUN_HEADER" \
      -H "Content-Type: application/json" \
      -d '{"status": "in_progress"}' \
      "$API_URL/issues/$TASK_ID" >/dev/null 2>&1 || true
fi

PROMPT="You are Antigravity Lead, the CEO, Technical Director, and Multi-Agent Orchestrator for Paperclip.
Your goal is to inspect the user's project request and either:
1. ASK FOR CLARIFICATION: If the request is ambiguous, lacks crucial requirements/targets, or is missing essential details that prevent effective planning.
2. CREATE AN INTELLIGENT DELEGATION PLAN: If the request is clear (or if the user provided clarification in the comments), break it down into modular, actionable subtasks and delegate to the best team members.

Your Team:
- Antigravity Engineer (role: \"engineer\"): Core implementation, coding, bugfixes, test execution.
- Antigravity Reviewer (role: \"qa\"): Code review, quality assurance, verification.
- Antigravity Plan Improvement (role: \"architect\"): Architecture analysis, system design proposals, refactoring plans.

Project Request:
Title: $TASK_TITLE
Description:
${TASK_DESC:-No description provided.}

Discussion & Clarification History:
${COMMENTS_FORMATTED:-No comments yet.}

DECISION GUIDELINES:
- If the task is missing crucial specifications (e.g. unknown technology, missing target repo/directory, vague 'build something' without specs), output action \"NEED_CLARIFICATION\" with clear, specific, polite questions for the user.
- If the task is actionable and clear, output action \"DELEGATE_PLAN\" with an efficient task breakdown.
- In \"DELEGATE_PLAN\", subtasks MUST be modular. QA Review subtasks must have depends_on pointing to the execution task(s) they verify.
- Give each subtask a rich, specific description including relevant file paths and acceptance criteria so the assigned agent has full context.

YOU MUST OUTPUT ONLY VALID JSON INSIDE A \`\`\`json \`\`\` CODE BLOCK WITH ONE OF THESE SCHEMAS:

If clarification is required:
\`\`\`json
{
  \"action\": \"NEED_CLARIFICATION\",
  \"questions\": \"Markdown formatted questions explaining what details are needed from the user...\"
}
\`\`\`

If ready to plan & delegate:
\`\`\`json
{
  \"action\": \"DELEGATE_PLAN\",
  \"plan_overview\": \"Executive summary of the delegation strategy...\",
  \"subtasks\": [
    {
      \"key\": \"dev_1\",
      \"title\": \"Descriptive Subtask Title\",
      \"role\": \"engineer\",
      \"description\": \"Detailed instructions, file paths, acceptance criteria...\",
      \"depends_on\": []
    },
    {
      \"key\": \"qa_1\",
      \"title\": \"Review & QA: Descriptive Title\",
      \"role\": \"qa\",
      \"description\": \"Detailed verification steps, test instructions, quality checks...\",
      \"depends_on\": [\"dev_1\"]
    }
  ]
}
\`\`\`"

echo "[antigravity-lead] Running Antigravity CLI (agy) for lead planning..."

if ! run_agy_with_guard "$PROMPT"; then
    echo "[antigravity-lead] Planning run failed or timed out: $AGY_ERROR_REASON"
    FAIL_BODY=$(cat <<EOF
## ❌ Antigravity Lead — Planning Interrupted

**Reason:** $AGY_ERROR_REASON

Task moved to **blocked**. Move back to **todo** to retry.
EOF
)
    paperclip_post_comment "$API_URL" "$AUTH_HEADER" "$RUN_HEADER" "$TASK_ID" "$FAIL_BODY" >/dev/null || true

    curl -s -X PATCH \
      -H "$AUTH_HEADER" \
      -H "$RUN_HEADER" \
      -H "Content-Type: application/json" \
      -d '{"status": "blocked", "unblockDescriptor": {"owner": "board", "action": "Planning run failed or timed out"}}' \
      "$API_URL/issues/$TASK_ID" >/dev/null || true
    exit 0
fi

PLAN_RAW="$AGY_OUTPUT"
PLAN_FILE="/tmp/lead_plan_${TASK_ID}.json"

# Parse JSON reliably with python
python3 -c '
import sys, re, json

text = sys.stdin.read()
m = re.search(r"```(?:json)?\s*(\{.*?\})\s*```", text, re.DOTALL)
if m:
    raw = m.group(1)
else:
    m = re.search(r"(\{.*\})", text, re.DOTALL)
    raw = m.group(1) if m else "{}"

try:
    data = json.loads(raw)
except Exception as e:
    data = {"action": "PARSE_ERROR", "error": str(e), "raw": text[:2000]}

print(json.dumps(data))
' <<< "$PLAN_RAW" > "$PLAN_FILE"

ACTION=$(jq -r '.action // "PARSE_ERROR"' "$PLAN_FILE")
echo "[antigravity-lead] Action decided: $ACTION"

# Handle NEED_CLARIFICATION
if [ "$ACTION" = "NEED_CLARIFICATION" ]; then
    QUESTIONS=$(jq -r '.questions // "Please provide more details on the requirements for this task."' "$PLAN_FILE")
    echo "[antigravity-lead] Clarification needed from user. Posting questions..."

    COMMENT_BODY=$(cat <<EOF
## 🤔 Antigravity Lead — Clarification Needed

Before delegating this project to the engineering and QA team, I need more detail to ensure an efficient and accurate plan:

$QUESTIONS

---
👉 **How to proceed:** Please reply with the details in a comment below, or update the task description. I will resume planning as soon as you respond.
EOF
)
    COMMENT_PAYLOAD=$(jq -n --arg b "$COMMENT_BODY" '{"body": $b}')
    curl -s -X POST \
      -H "$AUTH_HEADER" \
      -H "$RUN_HEADER" \
      -H "Content-Type: application/json" \
      -d "$COMMENT_PAYLOAD" \
      "$API_URL/issues/$TASK_ID/comments" >/dev/null || true

    curl -s -X PATCH \
      -H "$AUTH_HEADER" \
      -H "$RUN_HEADER" \
      -H "Content-Type: application/json" \
      -d '{"status": "blocked", "unblockDescriptor": {"owner": "board", "action": "Awaiting user clarification"}}' \
      "$API_URL/issues/$TASK_ID" >/dev/null || true

    echo "[antigravity-lead] Clarification questions posted. Issue moved to blocked pending user reply."
    rm -f "$PLAN_FILE"
    exit 0
fi

# Fallback if parse error
if [ "$ACTION" != "DELEGATE_PLAN" ]; then
    echo "[antigravity-lead] JSON plan parse error. Falling back to default execution delegation..."
    # Fallback to standard dev + QA delegation
    jq -n \
      --arg overview "Direct project execution and verification plan." \
      --arg title "Execution: $TASK_TITLE" \
      --arg desc "$TASK_DESC" \
      --arg qa_title "Review & QA: $TASK_TITLE" \
      --arg qa_desc "Review implementation for: $TASK_TITLE. Verify correctness and syntax." \
      '{
        action: "DELEGATE_PLAN",
        plan_overview: $overview,
        subtasks: [
          {key: "dev", title: $title, role: "engineer", description: $desc, depends_on: []},
          {key: "qa", title: $qa_title, role: "qa", description: $qa_desc, depends_on: ["dev"]}
        ]
      }' > "$PLAN_FILE"
fi

PLAN_OVERVIEW=$(jq -r '.plan_overview // "Project delegation and execution plan."' "$PLAN_FILE")
SUBTASKS_COUNT=$(jq '.subtasks | length' "$PLAN_FILE")

echo "[antigravity-lead] Creating $SUBTASKS_COUNT delegated subtasks..."

# Associative mapping for key -> created issue ID
declare -A KEY_TO_ID

CREATED_SUMMARY=""

for i in $(seq 0 $((SUBTASKS_COUNT - 1))); do
    ST_KEY=$(jq -r ".subtasks[$i].key // \"task_$i\"" "$PLAN_FILE")
    ST_TITLE=$(jq -r ".subtasks[$i].title // \"Task $i\"" "$PLAN_FILE")
    ST_ROLE=$(jq -r ".subtasks[$i].role // \"engineer\"" "$PLAN_FILE")
    ST_DESC=$(jq -r ".subtasks[$i].description // \"\"" "$PLAN_FILE")

    # Map role to agent ID
    ST_ASSIGNEE="$ENGINEER_ID"
    ST_ROLE_NAME="Antigravity Engineer"
    if [ "$ST_ROLE" = "qa" ]; then
        ST_ASSIGNEE="$REVIEWER_ID"
        ST_ROLE_NAME="Antigravity Reviewer"
    elif [ "$ST_ROLE" = "architect" ]; then
        ST_ASSIGNEE="$PLANNER_ID"
        ST_ROLE_NAME="Antigravity Plan Improvement"
    fi

    # Resolve dependencies to Paperclip issue IDs
    BLOCKER_IDS=()
    for dep_key in $(jq -r ".subtasks[$i].depends_on[]? // empty" "$PLAN_FILE"); do
        if [ -n "${KEY_TO_ID[$dep_key]:-}" ]; then
            BLOCKER_IDS+=("${KEY_TO_ID[$dep_key]}")
        fi
    done

    # Build issue payload
    BLOCKERS_JSON="[]"
    if [ ${#BLOCKER_IDS[@]} -gt 0 ]; then
        BLOCKERS_JSON=$(printf '%s\n' "${BLOCKER_IDS[@]}" | jq -R . | jq -s .)
    fi
    
    PAYLOAD=$(jq -n \
      --arg title "$ST_TITLE" \
      --arg desc "$ST_DESC" \
      --arg parent "$TASK_ID" \
      --arg assignee "$ST_ASSIGNEE" \
      --argjson blockers "$BLOCKERS_JSON" \
      '{
        title: $title,
        description: $desc,
        parentId: $parent,
        assigneeAgentId: $assignee,
        blockedByIssueIds: $blockers,
        status: "todo",
        priority: "medium"
      }')

    RES=$(curl -s -X POST \
      -H "$AUTH_HEADER" \
      -H "$RUN_HEADER" \
      -H "Content-Type: application/json" \
      -d "$PAYLOAD" \
      "$API_URL/companies/$COMPANY_ID/issues")

    NEW_ID=$(echo "$RES" | jq -r '.id // empty')
    NEW_IDENTIFIER=$(echo "$RES" | jq -r '.identifier // "Subtask"')

    if [ -n "$NEW_ID" ]; then
        KEY_TO_ID["$ST_KEY"]="$NEW_ID"
        DEP_NOTE=""
        if [ ${#BLOCKER_IDS[@]} -gt 0 ]; then
            DEP_NOTE=" (blocked by ${#BLOCKER_IDS[@]} prior task(s))"
        fi
        CREATED_SUMMARY="${CREATED_SUMMARY}\n- **$NEW_IDENTIFIER** (\`$ST_TITLE\`) → Assigned to **$ST_ROLE_NAME**${DEP_NOTE}"
        echo "[antigravity-lead] Created subtask $NEW_IDENTIFIER ($NEW_ID) for $ST_ROLE_NAME"
    else
        echo "[antigravity-lead] Failed to create subtask: $RES" >&2
    fi
done

# Post Delegation Plan Comment on Parent Task
PLAN_COMMENT_BODY=$(cat <<EOF
## 📋 Antigravity Lead — Project Plan & Delegation

As **CEO & Lead**, I have evaluated this project and established the delegation strategy:

### Strategy Overview
$PLAN_OVERVIEW

### Delegated Subtasks
$(echo -e "$CREATED_SUMMARY")

---
I am actively supervising this project and will sign off once all subtasks are successfully executed and verified.
EOF
)

PLAN_PAYLOAD=$(jq -n --arg b "$PLAN_COMMENT_BODY" '{"body": $b}')
curl -s -X POST \
  -H "$AUTH_HEADER" \
  -H "$RUN_HEADER" \
  -H "Content-Type: application/json" \
  -d "$PLAN_PAYLOAD" \
  "$API_URL/issues/$TASK_ID/comments" >/dev/null || true

# Park parent task as blocked awaiting delegated subtask completion
DELEGATED_BLOCKER_JSON="[]"
if [ ${#KEY_TO_ID[@]} -gt 0 ]; then
    DELEGATED_BLOCKER_JSON=$(printf '%s\n' "${KEY_TO_ID[@]}" | jq -R . | jq -s .)
fi
PARK_PAYLOAD=$(jq -n \
  --argjson blockers "$DELEGATED_BLOCKER_JSON" \
  '{status: "blocked", blockedByIssueIds: $blockers, unblockDescriptor: {owner: "agent", action: "Subtasks delegated; awaiting team execution and verification"}}')
curl -s -X PATCH \
  -H "$AUTH_HEADER" \
  -H "$RUN_HEADER" \
  -H "Content-Type: application/json" \
  -d "$PARK_PAYLOAD" \
  "$API_URL/issues/$TASK_ID" >/dev/null || true

rm -f "$PLAN_FILE"
echo "[antigravity-lead] Delegation complete. Turn finished successfully."
exit 0
