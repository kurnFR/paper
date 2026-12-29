# Custom Antigravity Runners

Version-controlled copies of the local runner scripts in `~/.paperclip/runners/`.

- `agy-common.sh` — shared `agy -p` guard (`setsid` process-group cleanup, idle/max timeout, fatal executor error detection), `resolve_paperclip_task_id`, `resolve_agent_id_by_name`, and `paperclip_post_comment`.
- `antigravity-lead.sh` — CEO/Lead orchestrator (scoping, clarification, delegation plan, subtask monitoring).
- `antigravity-engineer.sh` — implementation runner.
- `antigravity-reviewer.sh` — QA/review runner with explicit `VERDICT:` parsing and bugfix task creation.
- `antigravity-planner.sh` — architecture/improvement proposal runner (creates `backlog` proposals awaiting human approval).

## Environment overrides

All agent/company IDs can be overridden without editing the scripts:

- `PAPERCLIP_API_URL` (default: `http://127.0.0.1:3100`)
- `PAPERCLIP_COMPANY_ID`
- `PAPERCLIP_AGENT_ID`
- `PAPERCLIP_ENGINEER_ID`
- `PAPERCLIP_REVIEWER_ID`
- `PAPERCLIP_PLANNER_ID`

When `PAPERCLIP_ENGINEER_ID` / `PAPERCLIP_REVIEWER_ID` / `PAPERCLIP_PLANNER_ID` are unset, the scripts query `/api/companies/$COMPANY_ID/agents` by name before falling back to the legacy UUIDs.
