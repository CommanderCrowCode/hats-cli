#!/usr/bin/env bash
# kimi-cli Stop-hook: turn-end mesh-inbox-drain reminder.
#
# Fires after every kimi-cli agent turn (per kimi-cli's `Stop` hook
# event). Emits a short reminder to the LLM context (stdout, exit 0)
# nudging the agent to call `mcp__relay-mesh__fetch_messages` on its
# own agent_id to drain any new mesh inbox items.
#
# This is the MVP wake-parity layer (see docs/kimi-cli-wake-parity.md).
# It catches messages that arrived during the just-finished turn; it
# does NOT wake an idle session. Future enhancement: SessionStart-forked
# sidecar daemon for periodic poll-during-idle.
#
# Contract (per kimi-cli hooks doc):
#   Stdin:  JSON { session_id, cwd, hook_event_name, ... }
#   Stdout: appended to LLM context if exit 0
#   Exit:   0 = allow (stdout → context); 2 = block (stderr → LLM); else log
#
# Operator opt-out: rename or delete this script, or remove the
# [[hooks]] entry in the account's config.toml.

set -u

# Discard hook-event payload — we don't currently parse session_id from
# stdin (the LLM agent provides its own agent_id from context). Read
# and drop to avoid SIGPIPE upstream.
cat >/dev/null 2>&1 || true

cat <<'EOF'
[kimi-cli wake-parity reminder] Your mesh inbox may have new messages.
If you have a `mcp__relay-mesh__fetch_messages` tool available and you
haven't fetched within the last 2-3 turns, call it now with your own
agent_id to drain. If you have no agent_id (not registered on the
mesh) or just fetched, skip this — no fetch is needed every turn.
EOF

exit 0
