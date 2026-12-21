#!/bin/sh
# Claude Code hook entry for the term-mesh plugin.
#
# The app puts this plugin on CLAUDE_CODE_PLUGIN_DIRS for every pane, and
# every claude started under that pane inherits it, so the conditions that
# decide whether term-mesh should hear from a session live here.

event="${1:-}"

# Not in a term-mesh pane.
[ -n "${TERMMESH_SURFACE_ID:-}${CMUX_SURFACE_ID:-}" ] || exit 0
# Settings > Claude Code Integration is off, or one run opted out.
[ "${TERMMESH_CLAUDE_HOOKS_DISABLED:-}" = "1" ] && exit 0
[ "${CMUX_CLAUDE_HOOKS_DISABLED:-}" = "1" ] && exit 0
# Team claude gets its own hooks through --settings; running these too would
# record every leader turn twice.
[ "${TERMMESH_TEAM_AGENT:-}" = "1" ] && exit 0
# Headless runs (claude -p, piped stdin) report "sdk-cli". The variable is
# undocumented, so its absence keeps the hooks on rather than silencing them.
if [ -n "${CLAUDE_CODE_ENTRYPOINT:-}" ] && [ "$CLAUDE_CODE_ENTRYPOINT" != "cli" ]; then
    exit 0
fi

# The app names its own CLI. A PATH lookup can reach another installed build
# that talks to a different socket, and a shell started with -c — the one a
# restore reopens a Claude session in — never moves the app's bin to the front.
term_mesh="term-mesh"
if [ -n "${TERMMESH_APP_BIN:-}" ] && [ -x "$TERMMESH_APP_BIN/term-mesh" ]; then
    term_mesh="$TERMMESH_APP_BIN/term-mesh"
fi

case "$event" in
    session-start)
        payload="$(cat)"
        # A compacted, cleared or resumed session may have lost the team
        # notice; the next prompt repeats it.
        printf '%s' "$payload" | tm-agent claude-team-notice --forget 2>/dev/null
        printf '%s' "$payload" | "$term_mesh" claude-hook session-start --workspace-name-hint
        exit $? ;;
    stop|notification|session-end)
        exec "$term_mesh" claude-hook "$event" ;;
    question-capture|question-answered|question-cancelled)
        exec tm-agent claude-question "${event#question-}" ;;
    turn-start)
        # Both readers need the same prompt payload, and stdin can be read once.
        payload="$(cat)"
        # Tells the session when its workspace's team switch changed. Silent
        # when nothing changed or anything fails.
        printf '%s' "$payload" | tm-agent claude-team-notice 2>/dev/null
        hook="$(cd "$(dirname "$0")/../../scripts" 2>/dev/null && pwd)/leader-turn-hook.sh"
        [ -x "$hook" ] || exit 0
        printf '%s' "$payload" | "$hook" --start
        exit $? ;;
    turn-end)
        hook="$(cd "$(dirname "$0")/../../scripts" 2>/dev/null && pwd)/leader-turn-hook.sh"
        [ -x "$hook" ] || exit 0
        exec "$hook" --end ;;
esac
exit 0
