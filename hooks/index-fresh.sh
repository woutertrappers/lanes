#!/usr/bin/env bash
# Plugin PreToolUse hook on GitNexus tools: refresh a stale index first, so
# impact, context or detect-changes answer about the code as it is now. Quick
# when the index is current. Silent outside repos that use lanes (.lanes.conf),
# and skipped when the repo runs it from its own .claude/settings.json.
cat >/dev/null                       # the tool call; the session's folder is the checkout
top="$(git rev-parse --show-toplevel 2>/dev/null)" || exit 0
[ -f "$top/.lanes.conf" ] || exit 0
grep -qs 'lanes index --if-stale' "$top/.claude/settings.json" && exit 0
"$(dirname "${BASH_SOURCE[0]}")/../bin/lanes" index --if-stale 2>/dev/null || true
exit 0
