#!/bin/sh
# Checks Resources/claude-plugin without the app: hooks.json routes every
# event through run.sh, and run.sh calls the same commands the old claude
# wrapper injected, or nothing when the session is not term-mesh's to report.
#
# Usage: sh tests_v2/test_claude_plugin_hook_runner.sh
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/Resources/claude-plugin"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Bundle layout, under a path with a space like "term-mesh DEV.app".
RES="$TMP/term mesh.app/Contents/Resources"
mkdir -p "$RES/scripts" "$TMP/bin"
cp -R "$SRC" "$RES/claude-plugin"
RUN="$RES/claude-plugin/hooks/run.sh"
LOG="$TMP/calls.log"

for name in term-mesh tm-agent; do
    cat > "$TMP/bin/$name" <<STUB
#!/bin/sh
printf '%s %s stdin=%s\n' "$name" "\$*" "\$(cat)" >> "$LOG"
STUB
    chmod +x "$TMP/bin/$name"
done
cat > "$RES/scripts/leader-turn-hook.sh" <<STUB
#!/bin/sh
printf 'leader-turn-hook %s stdin=%s\n' "\$*" "\$(cat)" >> "$LOG"
STUB
chmod +x "$RES/scripts/leader-turn-hook.sh"

fail() { echo "FAIL: $*" >&2; exit 1; }

# run_hook <event> [VAR=value ...]: run.sh in a pane environment.
run_hook() {
    event="$1"; shift
    : > "$LOG"
    echo '{"session_id":"s-1"}' | env -i PATH="$TMP/bin:/usr/bin:/bin" \
        TERMMESH_SURFACE_ID=surface-1 "$@" "$RUN" "$event" \
        || fail "$event exited $?"
}

expect_call() {
    event="$1"; want="$2"; shift 2
    run_hook "$event" "$@"
    got="$(cat "$LOG")"
    [ "$got" = "$want stdin={\"session_id\":\"s-1\"}" ] \
        || fail "$event $*: expected '$want', got '$got'"
}

expect_silent() {
    event="$1"; shift
    run_hook "$event" "$@"
    [ ! -s "$LOG" ] || fail "$event $*: expected no call, got '$(cat "$LOG")'"
}

# session-start forgets the team notice, then reports the session.
run_hook session-start
want='tm-agent claude-team-notice --forget stdin={"session_id":"s-1"}
term-mesh claude-hook session-start --workspace-name-hint stdin={"session_id":"s-1"}'
[ "$(cat "$LOG")" = "$want" ] || fail "session-start: expected '$want', got '$(cat "$LOG")'"
expect_silent session-start TERMMESH_TEAM_AGENT=1
expect_silent session-start CLAUDE_CODE_ENTRYPOINT=sdk-cli
expect_silent session-start TERMMESH_CLAUDE_HOOKS_DISABLED=1
expect_call stop               "term-mesh claude-hook stop"
expect_call notification       "term-mesh claude-hook notification"
expect_call question-capture   "tm-agent claude-question capture"
expect_call question-answered  "tm-agent claude-question answered"
expect_call question-cancelled "tm-agent claude-question cancelled"
# turn-start hands the same payload to the team notice and the leader hook.
run_hook turn-start
want='tm-agent claude-team-notice stdin={"session_id":"s-1"}
leader-turn-hook --start stdin={"session_id":"s-1"}'
[ "$(cat "$LOG")" = "$want" ] || fail "turn-start: expected '$want', got '$(cat "$LOG")'"
expect_silent turn-start TERMMESH_CLAUDE_HOOKS_DISABLED=1
expect_silent turn-start TERMMESH_TEAM_AGENT=1
expect_call turn-end           "leader-turn-hook --end"

# A failing or missing team notice does not stop the session report or the
# leader hook, and turn-start still returns the leader hook's own status.
cp "$TMP/bin/tm-agent" "$TMP/tm-agent.ok"
printf '#!/bin/sh\ncat >/dev/null\nprintf "tm-agent failed %%s\\n" "$*" >> "%s"\nexit 1\n' "$LOG" > "$TMP/bin/tm-agent"
run_hook session-start
grep -q '^term-mesh claude-hook session-start' "$LOG" || fail "a failing notice stopped session-start: '$(cat "$LOG")'"
run_hook turn-start
grep -q '^leader-turn-hook --start' "$LOG" || fail "a failing notice stopped turn-start: '$(cat "$LOG")'"
rm "$TMP/bin/tm-agent"
run_hook turn-start
grep -q '^leader-turn-hook --start' "$LOG" || fail "a missing tm-agent stopped turn-start: '$(cat "$LOG")'"
mv "$TMP/tm-agent.ok" "$TMP/bin/tm-agent"
cp "$RES/scripts/leader-turn-hook.sh" "$TMP/leader.ok"
printf '#!/bin/sh\ncat >/dev/null\nexit 3\n' > "$RES/scripts/leader-turn-hook.sh"
status=0
echo '{"session_id":"s-1"}' | env -i PATH="$TMP/bin:/usr/bin:/bin" TERMMESH_SURFACE_ID=surface-1 \
    "$RUN" turn-start || status=$?
[ "$status" = 3 ] || fail "turn-start exited $status, not the leader hook's 3"
mv "$TMP/leader.ok" "$RES/scripts/leader-turn-hook.sh"

# CMUX_SURFACE_ID alone identifies a pane too.
: > "$LOG"
echo '{}' | env -i PATH="$TMP/bin:/usr/bin:/bin" CMUX_SURFACE_ID=s "$RUN" stop
grep -q '^term-mesh claude-hook stop' "$LOG" || fail "CMUX_SURFACE_ID was not accepted"

expect_call stop "term-mesh claude-hook stop" CLAUDE_CODE_ENTRYPOINT=cli
expect_silent stop CLAUDE_CODE_ENTRYPOINT=sdk-cli
expect_silent stop TERMMESH_CLAUDE_HOOKS_DISABLED=1
expect_silent stop CMUX_CLAUDE_HOOKS_DISABLED=1
expect_silent stop TERMMESH_TEAM_AGENT=1
expect_silent unknown-event

# Outside a pane.
: > "$LOG"
echo '{}' | env -i PATH="$TMP/bin:/usr/bin:/bin" "$RUN" stop
[ ! -s "$LOG" ] || fail "ran outside a term-mesh pane"

# Without leader-turn-hook.sh the turn events still succeed; turn-start
# keeps the team notice.
rm "$RES/scripts/leader-turn-hook.sh"
expect_call turn-start "tm-agent claude-team-notice"
expect_silent turn-end

# The plugin carries the team skill.
grep -q '^name: workspace-team$' "$SRC/skills/workspace-team/SKILL.md" \
    || fail "skills/workspace-team/SKILL.md has no name: workspace-team"

/usr/bin/python3 - "$SRC" <<'EOF' || fail "hooks.json does not match the wrapper's hooks"
import json, os, sys
root = sys.argv[1]
manifest = json.load(open(os.path.join(root, ".claude-plugin", "plugin.json")))
assert manifest["name"] == "term-mesh", manifest
hooks = json.load(open(os.path.join(root, "hooks", "hooks.json")))["hooks"]
cmd = '"${CLAUDE_PLUGIN_ROOT}/hooks/run.sh" '
want = {
    "SessionStart": ("", [("session-start", 10)]),
    "UserPromptSubmit": ("", [("turn-start", 10)]),
    "Stop": ("", [("stop", 10), ("turn-end", 10)]),
    "Notification": ("", [("notification", 10)]),
    "PreToolUse": ("AskUserQuestion", [("question-capture", 2)]),
    "PostToolUse": ("AskUserQuestion", [("question-answered", 2)]),
    "PostToolUseFailure": ("AskUserQuestion", [("question-cancelled", 2)]),
}
assert set(hooks) == set(want), sorted(hooks)
for event, (matcher, entries) in want.items():
    [group] = hooks[event]
    assert group["matcher"] == matcher, (event, group)
    got = [(h["command"], h["timeout"]) for h in group["hooks"]]
    assert got == [(cmd + e, t) for e, t in entries], (event, got)
    assert all(h["type"] == "command" for h in group["hooks"])
EOF

[ -x "$SRC/hooks/run.sh" ] || fail "run.sh is not executable"
echo PASS
