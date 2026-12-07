#!/bin/sh
# Record leader turn boundaries without sending prompt content anywhere.
#
# This is the remote leader hook path. Local leaders receive it through the
# launch-scoped `--settings` that TeamOrchestrator passes, and other local
# claude sessions through the bundled Claude Code plugin; this script does not
# assume or require user-level hook installation.
#
# Usage: wire `--start` to Claude Code's UserPromptSubmit hook and `--end`
# to its Stop hook. Claude passes the UserPromptSubmit prompt as `.prompt`,
# but its Stop payload contains session/stop metadata (including
# `stop_hook_active` and `last_assistant_message`), not the submitted prompt.
# The two hook processes therefore correlate through one current-turn file per
# surface. Start replaces that file with the derived ID; end consumes it, or
# records `unknown` when no start preceded it. An unmet mandatory delegation
# floor asks the Stop hook to continue the turn once; that blocked Stop leaves
# the turn on the stack (plus a `.turn-block-<id>` marker) so the continuation
# can still state a route, and the final Stop closes it with `stop_blocked`.
#
# The ID is sha256(discriminator + ":" + prompt_sha256), truncated to 16
# hex characters. The preferred discriminator is Claude's session ID from the
# payload (`session_id`/`sessionId`, including supported nested shapes); the
# surface ID is the fallback. The prompt digest makes it turn-specific, while
# the side file lets Stop recover exactly the same ID without prompt content.
#
# Payloads are accepted either as the first remaining JSON argument or on
# stdin. Deliberately POSIX sh with no jq or bash dependency: a relay host is
# someone else's machine. python3 is used when available for safe JSON parsing
# and quoting; every operation is best-effort and this hook always exits zero.

set -u

MODE="${1:-}"
case "$MODE" in
    --start|--end) shift ;;
    *) exit 0 ;;
esac

# TERMMESH_TEAM is also present in worker panes. The request token is injected
# only into a leader pane, so it is the authoritative gate. Every other pane
# must pay no filesystem or parsing cost and must never observe a hook failure.
[ -n "${TERMMESH_LEADER_REQUEST_TOKEN:-}" ] || exit 0

# Payload delivery: stdin is preferred and is what Claude Code actually uses.
# An argv-delivered payload (Codex style, see agent-notify.sh) is accepted for
# compatibility but is copied out and cleared with `set --` immediately: until
# that happens the whole prompt sits in this process's argv, which any
# same-user process can read out of `ps`. Nothing between the copy and the
# clear may block, or the exposure window widens.
PAYLOAD=""
case "${1:-}" in
    \{*) PAYLOAD="$1"; set -- ;;
esac
if [ -z "$PAYLOAD" ] && [ ! -t 0 ]; then
    PAYLOAD="$(cat 2>/dev/null || true)"
fi

TEAM="${TERMMESH_TEAM:-}"
SURFACE_ID="${TERMMESH_SURFACE_ID:-unknown}"
TEAM_UUID="${TERMMESH_LEADER_TEAM_UUID:-}"
LEADER_SESSION_ID="${TERMMESH_LEADER_SESSION_ID:-}"
# Adoption rewrites this file while the leader process keeps its launch env.
# Prefer its current viewer session so turn and task evidence share a scope.
if [ -n "${TERMMESH_LEADER_PARTICIPATION_CONTROL_FILE:-}" ] \
    && [ -r "${TERMMESH_LEADER_PARTICIPATION_CONTROL_FILE:-}" ] \
    && command -v python3 >/dev/null 2>&1; then
    # A stray or another Project's control file must never redirect this turn's identity.
    # TERMMESH_LEADER_PROJECT_ID is a display ID (e.g. "team:<uuid>"), not the team
    # name control payloads use as project_id, so only TERMMESH_TEAM can match it.
    _turn_control_session="$(python3 - "$TERMMESH_LEADER_PARTICIPATION_CONTROL_FILE" "$TEAM" <<'TURN_HOOK_IDENTITY' 2>/dev/null || true
import json
import sys

try:
    with open(sys.argv[1], "r", encoding="utf-8") as handle:
        control = json.load(handle)
except Exception:
    control = None

value = None
if isinstance(control, dict):
    expected = sys.argv[2]
    project_id = control.get("project_id")
    if expected and project_id == expected:
        session_value = control.get("session_id")
        if isinstance(session_value, str) and session_value:
            value = session_value
if value is not None:
    print(value, end="")
TURN_HOOK_IDENTITY
)"
    [ -z "$_turn_control_session" ] || LEADER_SESSION_ID=$_turn_control_session
fi
LOG_DIR="${HOME:-}/.term-mesh/logs"
LOG_FILE="$LOG_DIR/turns.log"

# Surface IDs are UUIDs in term-mesh. Restrict the filename anyway so a bad
# inherited environment cannot escape the log directory.
STATE_KEY="$(printf '%s' "$SURFACE_ID" | tr -cd 'A-Za-z0-9._-' 2>/dev/null || true)"
[ -n "$STATE_KEY" ] || STATE_KEY=unknown
STATE_FILE="$LOG_DIR/.turn-current-$STATE_KEY"
# Per-surface, not per-turn: the id a Stop hook resolves does not always match
# the one Start wrote, and the floor only needs "did anything get dispatched
# since this pane's last prompt".
DISPATCH_BASELINE_FILE="$LOG_DIR/.turn-dispatch-$STATE_KEY"
STATE_LOCK="$STATE_FILE.lock"
STATE_LOCK_HELD=0

release_state_lock() {
    if [ "$STATE_LOCK_HELD" -eq 1 ]; then
        rm -rf "$STATE_LOCK" 2>/dev/null || true
        STATE_LOCK_HELD=0
    fi
}

acquire_state_lock() {
    _lock_attempt=0
    while [ "$_lock_attempt" -lt 100 ]; do
        if mkdir "$STATE_LOCK" 2>/dev/null; then
            printf '%s\n' "$$" > "$STATE_LOCK/pid" 2>/dev/null || true
            STATE_LOCK_HELD=1
            return 0
        fi
        _lock_pid="$(cat "$STATE_LOCK/pid" 2>/dev/null || true)"
        if [ -n "$_lock_pid" ] && ! kill -0 "$_lock_pid" 2>/dev/null; then
            rm -rf "$STATE_LOCK" 2>/dev/null || true
            continue
        fi
        _lock_attempt=$((_lock_attempt + 1))
        sleep 0.01
    done
    return 1
}

trap release_state_lock EXIT HUP INT TERM

mkdir -p "$LOG_DIR" 2>/dev/null || exit 0
# The sink holds prompt digests and byte counts, never content, but a digest
# plus a short length is still guessable — so keep it owner-only rather than
# inheriting umask. TeamDataStore uses 0700 for board dirs; match that. The
# first writer to create the file decides its mode, so all three writers set
# 0600 explicitly (Swift passes S_IRUSR|S_IWUSR at open).
chmod 700 "$LOG_DIR" 2>/dev/null || true
umask 077

hash_stream() {
    _turn_hash_output=""
    if command -v shasum >/dev/null 2>&1; then
        _turn_hash_output="$(shasum -a 256 2>/dev/null || true)"
    elif command -v sha256sum >/dev/null 2>&1; then
        _turn_hash_output="$(sha256sum 2>/dev/null || true)"
    elif command -v python3 >/dev/null 2>&1; then
        _turn_hash_output="$(python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())' 2>/dev/null || true)"
    fi
    _turn_hash_output=${_turn_hash_output%% *}
    case "$_turn_hash_output" in
        ''|*[!0-9a-fA-F]*) printf '%s' unavailable ;;
        *) printf '%s' "$_turn_hash_output" ;;
    esac
}

# Always emits a quoted JSON string, the way `hash_stream` always emits a hash
# or the word `unavailable`: the caller splices the result straight into a
# record, so anything else breaks the line it lands in.
#
# Piping to python3 and falling back on a non-zero exit was not enough. An
# interpreter that exits 0 without writing anything leaves the substitution
# empty, and the record gets `"leader_session_id":}` — one line that no reader
# can decode, which fails the leader-participation health gate for every
# Project on the machine until the log rotates away. Check the shape, not the
# exit status.
json_string() {
    _turn_json=""
    if command -v python3 >/dev/null 2>&1; then
        _turn_json="$(printf '%s' "$1" | python3 -c 'import json, sys; print(json.dumps(sys.stdin.read(), ensure_ascii=False), end="")' 2>/dev/null || true)"
    fi
    case "$_turn_json" in
        '"'*'"') printf '%s' "$_turn_json" ;;
        *)
            # All generated values are ASCII-safe. Team names are normally
            # simple identifiers; strip JSON syntax/control bytes rather than
            # risk emitting malformed JSON.
            _turn_safe="$(printf '%s' "$1" | tr -cd 'A-Za-z0-9 ._@:/+-' 2>/dev/null || true)"
            printf '"%s"' "$_turn_safe"
            ;;
    esac
}

PROMPT_BYTES=0
PROMPT_SHA=unavailable
SESSION_ID=""
TURN_ID=unknown
EVENT=turn_end

if [ "$MODE" = --start ]; then
    EVENT=turn_start
    if command -v python3 >/dev/null 2>&1; then
        PROMPT_BYTES="$(printf '%s' "$PAYLOAD" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    prompt = data.get("prompt", "") if isinstance(data, dict) else ""
    if not isinstance(prompt, str):
        prompt = ""
except Exception:
    prompt = ""
print(len(prompt.encode("utf-8")))
' 2>/dev/null || true)"
        [ -n "$PROMPT_BYTES" ] || PROMPT_BYTES=0
        SESSION_ID="$(printf '%s' "$PAYLOAD" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    data = {}
value = None
if isinstance(data, dict):
    for key in ("session_id", "sessionId"):
        if isinstance(data.get(key), str) and data[key]:
            value = data[key]
            break
    if value is None:
        for parent, keys in (
            ("notification", ("session_id", "sessionId")),
            ("data", ("session_id", "sessionId")),
            ("session", ("id", "session_id", "sessionId")),
            ("context", ("session_id", "sessionId")),
        ):
            nested = data.get(parent)
            if not isinstance(nested, dict):
                continue
            for key in keys:
                if isinstance(nested.get(key), str) and nested[key]:
                    value = nested[key]
                    break
            if value is not None:
                break
if value is not None:
    print(value, end="")
' 2>/dev/null || true)"
        PROMPT_SHA="$(printf '%s' "$PAYLOAD" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    prompt = data.get("prompt", "") if isinstance(data, dict) else ""
    if not isinstance(prompt, str):
        prompt = ""
except Exception:
    prompt = ""
sys.stdout.buffer.write(prompt.encode("utf-8"))
' 2>/dev/null | hash_stream)"
    fi

    if [ "$PROMPT_SHA" != unavailable ]; then
        _turn_discriminator=${SESSION_ID:-$SURFACE_ID}
        # The id has to separate turns, not prompts. Hashing only the session
        # and the prompt gave one id to every repetition of the same text, and
        # repeating a short prompt is ordinary rather than an error. The second
        # `turn_start` under that id is what `leader_participation_health`
        # counts as a damaged line, so an intact log closed its own gate and
        # the board reported "malformed log line" about a file with nothing
        # wrong in it.
        #
        # The clock separates the repetitions. The pid separates two starts
        # inside the same second, since each hook invocation is its own
        # process. Neither has to be reproducible: `--end` reads the id back
        # from the state stack rather than deriving it again, and tm-agent
        # reads it from `.turn-current-<surface>` (`turn_id_from_hook_state`),
        # so nothing recomputes this value.
        _turn_nonce="$(date -u '+%Y%m%dT%H%M%S' 2>/dev/null || true)"
        _turn_full_hash="$(printf '%s:%s:%s:%s' \
            "$_turn_discriminator" "$PROMPT_SHA" "$_turn_nonce" "$$" | hash_stream)"
        if [ "$_turn_full_hash" != unavailable ]; then
            TURN_ID="$(printf '%.16s' "$_turn_full_hash")"
        fi
    fi

    # The state file is a stack, not a slot. Claude can queue input, so a second
    # UserPromptSubmit may arrive on this surface before the first Stop; a slot
    # would let the second start overwrite the first, leaving one start with no
    # end and one end attributed to nothing. Both mis-shapes inflate the very
    # gap this instrument measures, because an unmatched start is indistinguish-
    # able from a turn the leader never reported a route for. Appending instead,
    # and popping the last line at end, keeps turns matched under overlap.
    # Failure stays silent, including the redirection's own stderr.
    if acquire_state_lock; then
        { printf '%s\n' "$TURN_ID" >> "$STATE_FILE"; } 2>/dev/null || true
        release_state_lock
    fi
else
    # A continuation Stop always carries stop_hook_active=true. Any other Stop
    # therefore proves that a blocked turn still on the stack was abandoned
    # (interrupted or ended before its continuation), and it must not be
    # selected as the turn this Stop closes.
    STOP_HOOK_ACTIVE=false
    if command -v python3 >/dev/null 2>&1; then
        STOP_HOOK_ACTIVE="$(printf '%s' "$PAYLOAD" | python3 -c '
import json
import sys
try:
    value = json.load(sys.stdin)
except Exception:
    value = {}
print("true" if isinstance(value, dict) and value.get("stop_hook_active") is True else "false", end="")
' 2>/dev/null || printf false)"
    fi
    _turn_abandoned=""
    if [ "$STOP_HOOK_ACTIVE" != true ] && acquire_state_lock && [ -f "$STATE_FILE" ]; then
        _turn_kept=""
        while IFS= read -r _turn_line; do
            [ -n "$_turn_line" ] || continue
            case "$_turn_line" in
                *[!A-Za-z0-9._-]*) _turn_kept="$_turn_kept$_turn_line
"; continue ;;
            esac
            if [ -f "$LOG_DIR/.turn-block-$_turn_line" ]; then
                _turn_ab_nodispatch=0
                if grep -qx 'no_dispatch' "$LOG_DIR/.turn-route-$_turn_line" 2>/dev/null; then
                    _turn_ab_nodispatch=1
                fi
                _turn_ab_route=unstated
                [ ! -f "$LOG_DIR/.turn-route-$_turn_line" ] || _turn_ab_route=stated
                _turn_abandoned="$_turn_abandoned$_turn_line $_turn_ab_route $_turn_ab_nodispatch
"
                rm -f "$LOG_DIR/.turn-block-$_turn_line" "$LOG_DIR/.turn-route-$_turn_line" 2>/dev/null || true
            else
                _turn_kept="$_turn_kept$_turn_line
"
            fi
        done < "$STATE_FILE" 2>/dev/null
        if [ -n "$_turn_abandoned" ]; then
            if [ -n "$_turn_kept" ]; then
                _turn_state_tmp="$STATE_FILE.tmp.$$"
                if { printf '%s' "$_turn_kept" > "$_turn_state_tmp"; } 2>/dev/null; then
                    mv -f "$_turn_state_tmp" "$STATE_FILE" 2>/dev/null || true
                else
                    rm -f "$_turn_state_tmp" 2>/dev/null || true
                fi
            else
                rm -f "$STATE_FILE" 2>/dev/null || true
            fi
        fi
    fi
    release_state_lock
    if acquire_state_lock && [ -f "$STATE_FILE" ]; then
        # Which entry does this Stop close? LIFO alone is wrong whenever the
        # harness folds a mid-turn prompt into the turn already running: that
        # produces two UserPromptSubmit events and ONE Stop, so popping the
        # newest entry closes the absorbed prompt and strands the entry that
        # actually stated a route. The stranded entry can never be closed —
        # every later Stop pops a newer line — so it stays start+route with no
        # end, so the routed turn remains stated but can never link. That
        # inverts the linkage measurement: the turn that reported a route
        # reads as incomplete while the absorbed prompt reads as `unstated`.
        #
        # Prefer the oldest entry that owns a route marker, since a stated
        # route is durable evidence that the leader classified that running
        # turn. With no marker, close the oldest entry: later starts were
        # prompts absorbed into it and do not get their own Stop. An empty stack leaves
        # TURN_ID as "unknown" rather than dropping the record — a turn_end we
        # cannot attribute is still evidence that a turn ended.
        _turn_popped=""
        _turn_marked=""
        _turn_index=0
        _turn_popped_index=0
        _turn_marked_index=0
        while IFS= read -r _turn_line; do
            [ -n "$_turn_line" ] || continue
            _turn_index=$((_turn_index + 1))
            case "$_turn_line" in
                *[!A-Za-z0-9._-]*) _turn_line_key="" ;;
                *) _turn_line_key=$_turn_line ;;
            esac
            if [ -z "$_turn_marked" ] && [ -n "$_turn_line_key" ] && [ -f "$LOG_DIR/.turn-route-$_turn_line_key" ]; then
                _turn_marked="$_turn_line"
                _turn_marked_index=$_turn_index
            fi
            if [ -z "$_turn_popped" ]; then
                _turn_popped="$_turn_line"
                _turn_popped_index=$_turn_index
            fi
        done < "$STATE_FILE" 2>/dev/null
        if [ -n "$_turn_marked" ]; then
            _turn_popped="$_turn_marked"
            _turn_popped_index=$_turn_marked_index
        fi
        [ -n "$_turn_popped" ] && TURN_ID="$_turn_popped"
        # The stack is rewritten by commit_turn_pop, after the floor is decided:
        # a blocked Stop must leave the turn open for its continuation.
        _turn_absorbed=""
        if [ -n "$_turn_popped" ]; then
            _turn_index=0
            while IFS= read -r _turn_line; do
                [ -n "$_turn_line" ] || continue
                _turn_index=$((_turn_index + 1))
                if [ "$_turn_index" -gt "$_turn_popped_index" ]; then
                    _turn_absorbed="$_turn_absorbed$_turn_line
"
                fi
            done < "$STATE_FILE" 2>/dev/null
            _turn_absorbed=${_turn_absorbed%?}
        fi
    fi
    release_state_lock
fi

# A route command creates this short-lived marker after it appends its own
# turn_route record. Reading a marker is safer than searching a log another
# process may append to or that GC may rotate between the search and the end.
ROUTE_STATUS=""
ROUTE_NO_DISPATCH=""
if [ "$MODE" = --end ]; then
    ROUTE_KEY="$(printf '%s' "$TURN_ID" | tr -cd 'A-Za-z0-9._-' 2>/dev/null || true)"
    if [ -n "$ROUTE_KEY" ] && [ -f "$LOG_DIR/.turn-route-$ROUTE_KEY" ]; then
        ROUTE_STATUS=stated
        # tm-agent adds this line only for `--route direct` with a non-blank
        # `--no-dispatch-reason`; a bare route leaves the marker at "stated".
        if grep -qx 'no_dispatch' "$LOG_DIR/.turn-route-$ROUTE_KEY" 2>/dev/null; then
            ROUTE_NO_DISPATCH=1
        fi
    else
        ROUTE_STATUS=unstated
    fi
fi

TS="$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || true)"
[ -n "$TS" ] || TS=unknown
IDENTITY_FIELDS=""
if [ -n "$TEAM_UUID" ]; then
    IDENTITY_FIELDS="$IDENTITY_FIELDS,\"team_uuid\":$(json_string "$TEAM_UUID")"
fi
if [ -n "$LEADER_SESSION_ID" ]; then
    IDENTITY_FIELDS="$IDENTITY_FIELDS,\"leader_session_id\":$(json_string "$LEADER_SESSION_ID")"
fi

# Did this turn meet the delegation floor? Only `delegated` states a floor that
# a turn can measurably miss, and `task_dispatch` is written by the app rather
# than claimed by the leader, so this is the one participation signal that does
# not depend on the leader choosing to report anything. Anything unreadable
# leaves the field off entirely rather than guessing "met".
#
# An asynchronous leader may finish a no-dispatch turn only by reading work it
# dispatched earlier in the same session. Work merely remaining in flight does
# not justify unrelated direct work while a worker runs.
DELEGATION_FLOOR=""
FLOOR_DISPATCHED=""
FLOOR_WAVE=""
if [ "$MODE" = --end ] \
    && [ -n "${TERMMESH_LEADER_PARTICIPATION_CONTROL_FILE:-}" ] \
    && [ -r "${TERMMESH_LEADER_PARTICIPATION_CONTROL_FILE:-}" ] \
    && [ -r "$LOG_FILE" ] \
    && [ -r "$DISPATCH_BASELINE_FILE" ] \
    && command -v python3 >/dev/null 2>&1; then
    DELEGATION_FLOOR="$(python3 - "$TERMMESH_LEADER_PARTICIPATION_CONTROL_FILE" "$LOG_FILE" "$TEAM" "$DISPATCH_BASELINE_FILE" "$SURFACE_ID" "$LEADER_SESSION_ID" "$TURN_ID" <<'TURN_HOOK_MET' 2>/dev/null || true
import json
import os
import sys
from datetime import datetime, timezone

(
    control_path, log_path, team, baseline_path, surface_id, leader_session, turn_id,
) = sys.argv[1:8]

# Bounds the read behind the baseline of this turn, so a long-lived log never makes
# Stop slow. Daemon GC rotates turns.log every six hours anyway.
LOOKBACK_BYTES = 4 * 1024 * 1024
# The app logs no terminal record for most dispatches (abandoned, cleaned up,
# or from before lifecycle logging), so an unbounded "still in flight" would
# exempt a leader forever. The longest observed dispatch-to-terminal span was
# about 42 minutes.
IN_FLIGHT_MAX_AGE_SECONDS = 2 * 60 * 60
TERMINAL_TASK_STATUSES = {"completed", "review_ready", "failed", "blocked"}

try:
    with open(control_path, "r", encoding="utf-8") as handle:
        control = json.load(handle)
except Exception:
    sys.exit(0)

if not isinstance(control, dict):
    sys.exit(0)
if not team or control.get("project_id") != team:
    sys.exit(0)

level = control.get("delegation_effective")
if not isinstance(level, str):
    sys.exit(0)

try:
    workers = int(control.get("available_workers") or 0)
except (TypeError, ValueError):
    workers = 0
if level != "delegated" or workers <= 0:
    sys.exit(0)

try:
    cap = int(control.get("max_parallel_workers") or 3)
except (TypeError, ValueError):
    cap = 3
# Same bound the floor states at --start, so breadth is judged against the
# wave the leader was told it could run.
wave = min(max(1, min(10, cap)), workers)


def verdict(name, workers_used):
    # Breadth is reported only when it can be scoped to this leader's session.
    if leader_session:
        print("{} {} {}".format(name, workers_used, wave), end="")
    else:
        print(name, end="")

# Read the bytes this turn appended, rather than walking the log back to this
# turn's own turn_start.
#
# That walk was wrong twice over. `task_dispatch` carries a request/wave/task
# id and never this turn's id, so the streams cannot be joined by key — and the
# id a leader states with `leader turn route` is not always the one the hook
# recorded, so the walk could sail past every recent record and match a start
# from hours earlier, counting some other turn's dispatches as this one's. It
# also counted dispatches from every team on the host.
#
# The baseline is a byte offset, not a count. Counting a fixed tail at both
# ends compared two different windows: once the log outgrew that tail during a
# turn, the dispatches that slid out of it cancelled the ones the turn added,
# and a turn that did delegate was recorded as unmet. An offset needs no window
# and no id, and the scan below is still scoped to this team.
try:
    with open(baseline_path, "r", encoding="utf-8") as handle:
        baseline = int(handle.read().strip())
except Exception:
    sys.exit(0)
if baseline < 0:
    sys.exit(0)

try:
    log_stat = os.stat(log_path)
except Exception:
    sys.exit(0)
# A file shorter than the offset means the log rotated under us. Say nothing
# rather than report a truncation as "the leader delegated nothing".
if log_stat.st_size < baseline:
    sys.exit(0)


def parse_ts(value):
    try:
        return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    except Exception:
        return None


read_from = max(0, baseline - LOOKBACK_BYTES)
try:
    # Binary, because a text-mode seek only accepts offsets tell() produced.
    with open(log_path, "rb") as handle:
        handle.seek(read_from)
        chunks = handle.read().split(b"\n")
except Exception:
    sys.exit(0)

records = []
offset = read_from
for index, raw in enumerate(chunks):
    line_offset = offset
    offset += len(raw) + 1
    # A lookback that starts mid-file starts mid-line.
    if index == 0 and read_from > 0:
        continue
    raw = raw.strip()
    if not raw:
        continue
    try:
        record = json.loads(raw)
    except Exception:
        continue
    if isinstance(record, dict) and record.get("team") == team:
        records.append((line_offset, record))

# Another leader of the same team appends to the same log. With a known
# session, only this leader's dispatches count, for the floor and for breadth.
turn_dispatches = [
    record
    for line_offset, record in records
    if line_offset >= baseline
    and record.get("event") == "task_dispatch"
    and (not leader_session or record.get("leader_session_id") == leader_session)
]
if turn_dispatches:
    # A wave is parallel workers, so three tasks queued on one worker are one.
    workers_used = len({
        record.get("worker") or record.get("task_id") or str(index)
        for index, record in enumerate(turn_dispatches)
    })
    verdict("met", workers_used)
    sys.exit(0)

# Outstanding work is attributed by leader session. Without one, a task of
# another leader in the same team would exempt this leader, so no exemption.
if not leader_session:
    verdict("unmet", 0)
    sys.exit(0)

# Only explicit collection in this turn can exempt a no-dispatch turn. Both
# task_collect and a completed leader_wait carry the ids actually observed.
prior_dispatches = set()
collected_ids = set()

# A worker can outlive the 4 MiB lookback used for this turn's activity. Keep
# the bounded window for collection evidence, but find this leader's earlier
# dispatch ids across the current six-hour log generation. Most lines are not
# dispatches, so avoid JSON parsing them before the byte prefilter matches.
try:
    session_bytes = leader_session.encode("utf-8")
    with open(log_path, "rb") as handle:
        for raw in handle:
            if b'"task_dispatch"' not in raw or session_bytes not in raw:
                continue
            try:
                record = json.loads(raw)
            except Exception:
                continue
            if (
                isinstance(record, dict)
                and record.get("team") == team
                and record.get("event") == "task_dispatch"
                and record.get("leader_session_id") == leader_session
                and isinstance(record.get("task_id"), str)
            ):
                prior_dispatches.add(record["task_id"])
except Exception:
    pass

for line_offset, record in records:
    task_id = record.get("task_id")
    if record.get("leader_session_id") != leader_session:
        continue
    event = record.get("event")
    if line_offset < baseline:
        continue
    if event == "task_collect":
        task_ids = record.get("task_ids")
    elif (
        event == "leader_wait"
        and record.get("phase") == "end"
        and record.get("turn_id") == turn_id
    ):
        task_ids = record.get("task_ids")
    else:
        continue
    if isinstance(task_ids, list):
        collected_ids.update(task_id for task_id in task_ids if isinstance(task_id, str))

verdict("met_by_collection" if prior_dispatches.intersection(collected_ids) else "unmet", 0)
TURN_HOOK_MET
)"
    # shellcheck disable=SC2086 # deliberate word split of "<verdict> <dispatched> <wave>"
    set -- $DELEGATION_FLOOR
    DELEGATION_FLOOR="${1:-}"
    FLOOR_DISPATCHED="${2:-}"
    FLOOR_WAVE="${3:-}"
    case "$DELEGATION_FLOOR" in
        met|unmet|met_by_collection) ;;
        *) DELEGATION_FLOOR="" ;;
    esac
    case "$FLOOR_DISPATCHED:$FLOOR_WAVE" in
        *[!0-9:]*|:*|*:) FLOOR_DISPATCHED=""; FLOOR_WAVE="" ;;
    esac
fi

# A justified exemption is not a violation: the leader stated a direct route
# with a no-dispatch reason. The block rule below keys off the same condition.
STOP_BLOCK=0
if [ "$MODE" = --end ] && [ "$DELEGATION_FLOOR" = unmet ]; then
    if [ "$ROUTE_NO_DISPATCH" = 1 ]; then
        DELEGATION_FLOOR=waived
    else
        [ "$STOP_HOOK_ACTIVE" = true ] || STOP_BLOCK=1
    fi
fi

# An abandoned turn_end keeps the facts the turn itself established; only the
# end is synthesized, which end_reason says. Written before the block decision:
# this Stop may itself block, and the abandoned turn's markers are already gone.
if [ "$MODE" = --end ] && [ -n "${_turn_abandoned:-}" ]; then
    while IFS=' ' read -r _turn_ab_id _turn_ab_route _turn_ab_nodispatch; do
        [ -n "$_turn_ab_id" ] || continue
        _turn_ab_floor=unmet
        [ "$_turn_ab_nodispatch" != 1 ] || _turn_ab_floor=waived
        _turn_ab_line="{\"event\":\"turn_end\",\"turn_id\":$(json_string "$_turn_ab_id"),\"ts\":$(json_string "$TS"),\"team\":$(json_string "$TEAM"),\"surface_id\":$(json_string "$SURFACE_ID"),\"route_status\":$(json_string "$_turn_ab_route"),\"delegation_floor\":\"$_turn_ab_floor\",\"stop_blocked\":true,\"end_reason\":\"abandoned\"$IDENTITY_FIELDS}"
        { printf '%s\n' "$_turn_ab_line" >> "$LOG_FILE"; } 2>/dev/null || true
    done <<ABANDONED_EOF
$_turn_abandoned
ABANDONED_EOF
fi

BLOCK_MARKER=""
STOP_BLOCKED_FIELD=""
if [ "$MODE" = --end ] && [ -n "${ROUTE_KEY:-}" ]; then
    BLOCK_MARKER="$LOG_DIR/.turn-block-$ROUTE_KEY"
fi

# Blocking must not consume the turn: tm-agent resolves the continuation's
# turn id from the state stack, and the second Stop re-reads the baseline and
# route marker. Leave a marker so the final turn_end can say it was blocked.
if [ "$STOP_BLOCK" -eq 1 ]; then
    if [ -n "$BLOCK_MARKER" ]; then
        { printf '%s\n' "$TS" > "$BLOCK_MARKER"; } 2>/dev/null || true
    fi
    printf '%s\n' '{"decision":"block","reason":"Delegated mode requires at least one eligible worker dispatch before this turn can finish. Dispatch the work, or record why no eligible worker task exists with `tm-agent leader turn route --route direct --no-dispatch-reason <reason>`."}'
    exit 0
fi

commit_turn_pop() {
    [ -n "${_turn_popped:-}" ] || return 0
    acquire_state_lock || return 0
    if [ -f "$STATE_FILE" ]; then
        _turn_drop="
$_turn_popped
${_turn_absorbed:-}
"
        _turn_kept=""
        while IFS= read -r _turn_line; do
            [ -n "$_turn_line" ] || continue
            case "$_turn_drop" in
                *"
$_turn_line
"*) ;;
                *) _turn_kept="$_turn_kept$_turn_line
" ;;
            esac
        done < "$STATE_FILE" 2>/dev/null
        if [ -n "$_turn_kept" ]; then
            _turn_state_tmp="$STATE_FILE.tmp.$$"
            if { printf '%s' "$_turn_kept" > "$_turn_state_tmp"; } 2>/dev/null; then
                mv -f "$_turn_state_tmp" "$STATE_FILE" 2>/dev/null || true
            else
                rm -f "$_turn_state_tmp" 2>/dev/null || true
            fi
        else
            rm -f "$STATE_FILE" 2>/dev/null || true
        fi
    fi
    release_state_lock
}

if [ "$MODE" = --end ]; then
    commit_turn_pop
    [ -z "${ROUTE_KEY:-}" ] || rm -f "$LOG_DIR/.turn-route-$ROUTE_KEY" 2>/dev/null || true
    rm -f "$DISPATCH_BASELINE_FILE" 2>/dev/null || true
    if [ -n "$BLOCK_MARKER" ] && [ -f "$BLOCK_MARKER" ]; then
        STOP_BLOCKED_FIELD=',"stop_blocked":true'
        rm -f "$BLOCK_MARKER" 2>/dev/null || true
    fi
fi

# Entries newer than the routed turn were prompts absorbed into that running
# turn. Record and remove them explicitly so health metrics do not count them
# as independent turns that can never acquire a route or Stop.
if [ "$MODE" = --end ] && [ -n "${_turn_absorbed:-}" ]; then
    while IFS= read -r _turn_absorbed_id; do
        [ -n "$_turn_absorbed_id" ] || continue
        _turn_absorbed_line="{\"event\":\"turn_end\",\"turn_id\":$(json_string "$_turn_absorbed_id"),\"ts\":$(json_string "$TS"),\"team\":$(json_string "$TEAM"),\"surface_id\":$(json_string "$SURFACE_ID"),\"route_status\":\"absorbed\"$IDENTITY_FIELDS}"
        { printf '%s\n' "$_turn_absorbed_line" >> "$LOG_FILE"; } 2>/dev/null || true
    done <<EOF
$_turn_absorbed
EOF
fi

if [ "$MODE" = --start ]; then
    LINE="{\"event\":$(json_string "$EVENT"),\"turn_id\":$(json_string "$TURN_ID"),\"ts\":$(json_string "$TS"),\"team\":$(json_string "$TEAM"),\"surface_id\":$(json_string "$SURFACE_ID"),\"prompt_bytes\":$PROMPT_BYTES,\"prompt_sha256\":$(json_string "$PROMPT_SHA")$IDENTITY_FIELDS}"
else
    FLOOR_FIELD=""
    if [ -n "$DELEGATION_FLOOR" ]; then
        FLOOR_FIELD=",\"delegation_floor\":$(json_string "$DELEGATION_FLOOR")"
        if [ -n "$FLOOR_DISPATCHED" ]; then
            FLOOR_FIELD="$FLOOR_FIELD,\"dispatched_workers\":$FLOOR_DISPATCHED,\"wave_capacity\":$FLOOR_WAVE"
        fi
    fi
    LINE="{\"event\":$(json_string "$EVENT"),\"turn_id\":$(json_string "$TURN_ID"),\"ts\":$(json_string "$TS"),\"team\":$(json_string "$TEAM"),\"surface_id\":$(json_string "$SURFACE_ID"),\"route_status\":$(json_string "$ROUTE_STATUS")$FLOOR_FIELD$STOP_BLOCKED_FIELD$IDENTITY_FIELDS}"
fi

# A floor that passes on one dispatch says nothing about breadth: a leader can
# keep five workers idle while it lists open items or runs long checks itself.
# Leave a note for the next --start to restate, instead of blocking this Stop:
# narrow can be right when the work is serial, so this informs and never gates.
NARROW_FILE="$LOG_DIR/.turn-narrow-$STATE_KEY"
if [ "$MODE" = --end ] && [ -n "$FLOOR_DISPATCHED" ] && [ "$STOP_BLOCK" -eq 0 ]; then
    if [ "$FLOOR_WAVE" -ge 2 ] && [ "$FLOOR_DISPATCHED" -lt "$FLOOR_WAVE" ] \
        && [ "$DELEGATION_FLOOR" != unmet ]; then
        { printf '%s %s\n' "$FLOOR_DISPATCHED" "$FLOOR_WAVE" > "$NARROW_FILE"; } 2>/dev/null || true
    else
        rm -f "$NARROW_FILE" 2>/dev/null || true
    fi
fi

# Open the append once per invocation and emit one complete line. Do not retain
# this FD: daemon GC rotates turns.log at startup and every six hours, and a
# retained descriptor would keep writing to the renamed inode.
{ printf '%s\n' "$LINE" >> "$LOG_FILE"; } 2>/dev/null || true

# Record where the log ends before the turn runs, so Stop can tell whether this
# turn appended any dispatch of its own. Independent of the injection below:
# the floor may be switched off while measurement continues.
if [ "$MODE" = --start ] && command -v python3 >/dev/null 2>&1; then
    python3 - "$LOG_FILE" "$DISPATCH_BASELINE_FILE" <<'TURN_HOOK_BASELINE' 2>/dev/null || true
import os
import sys

log_path, baseline_path = sys.argv[1:3]
try:
    offset = os.path.getsize(log_path)
except FileNotFoundError:
    # No log yet. Every record Stop finds was appended after this point.
    offset = 0
except Exception:
    # The log exists but its size is unknowable, so this turn has no start
    # marker. Leave no baseline rather than a wrong one: Stop withholds the
    # verdict without it, and a stale baseline from an earlier turn would
    # otherwise be read as this turn's.
    try:
        os.unlink(baseline_path)
    except Exception:
        pass
    sys.exit(0)
tmp = baseline_path + ".tmp"
try:
    with open(tmp, "w", encoding="utf-8") as handle:
        handle.write(str(offset))
    os.replace(tmp, baseline_path)
except Exception:
    try:
        os.unlink(tmp)
    except Exception:
        pass
TURN_HOOK_BASELINE
fi

# The delegation floor. Everything above this line observes; this block is the
# only part that speaks back, and stdout is the reason it can: Claude Code adds
# a UserPromptSubmit hook's stdout to the turn's context, which makes this the
# one request boundary that a directly typed prompt cannot bypass. It restates
# the Project's own configured level and the roster the app already wrote into
# the control file — it never decides anything the app did not already decide.
#
# Every failure is silent and empty. A missing, unreadable, or malformed control
# file, absent python3, or a zero roster leave stdout
# untouched, because a hook that garbles a leader turn costs more than a hook
# that says nothing. Stop's stdout is not injected, so only --start emits.
if [ "$MODE" = --start ] \
    && [ -n "${TERMMESH_LEADER_PARTICIPATION_CONTROL_FILE:-}" ] \
    && [ -r "${TERMMESH_LEADER_PARTICIPATION_CONTROL_FILE:-}" ] \
    && command -v python3 >/dev/null 2>&1; then
    # TERMMESH_LEADER_PROJECT_ID is a display ID (e.g. "team:<uuid>"), not the team
    # name control payloads use as project_id, so only TERMMESH_TEAM can match it.
    python3 - "$TERMMESH_LEADER_PARTICIPATION_CONTROL_FILE" "$TEAM" "$NARROW_FILE" <<'TURN_HOOK_FLOOR' 2>/dev/null || true
import json
import os
import sys

try:
    with open(sys.argv[1], "r", encoding="utf-8") as handle:
        control = json.load(handle)
except Exception:
    sys.exit(0)

if not isinstance(control, dict):
    sys.exit(0)

# Refuse an unrecognized schema or another Project's control file rather than inject its floor here.
schema_version = control.get("schema_version")
if type(schema_version) is not int or schema_version != 1:
    sys.exit(0)

expected_project = sys.argv[2] if len(sys.argv) > 2 else ""
if not expected_project or control.get("project_id") != expected_project:
    sys.exit(0)

level = control.get("delegation_effective")
if not isinstance(level, str):
    sys.exit(0)

try:
    workers = int(control.get("available_workers") or 0)
except (TypeError, ValueError):
    workers = 0
if workers <= 0:
    sys.exit(0)

if level != "delegated":
    # Non-delegated Projects stay closed even when legacy rollout fields are on.
    sys.exit(0)

try:
    cap = int(control.get("max_parallel_workers") or 3)
except (TypeError, ValueError):
    cap = 3
cap = max(1, cap)
cap = min(10, cap)
# What a wave can actually be here: never more than the roster, never more than
# the Project allows. A cap of one means waves are off, not that they are small.
wave = min(cap, workers)

names = control.get("worker_names")
names = [n for n in names if isinstance(n, str) and n] if isinstance(names, list) else []
team_uuid = os.environ.get("TERMMESH_LEADER_TEAM_UUID", "")
route_file = ""
if team_uuid:
    safe = "".join(
        c for c in ("leader-" + team_uuid).lower()
        if c.isascii() and (c.isalnum() or c == "-")
    )[:48]
    route_file = os.path.expanduser("~/.term-mesh/agent-routes/" + safe + ".json")

if wave >= 2:
    wave_clause = (
        "Prefer a parallel wave of up to {} workers whenever at least two units are "
        "dependency-ready, independently verifiable, and ownership-disjoint.".format(wave)
    )
else:
    wave_clause = (
        "Parallel waves are off for this Project, so keep the work in one lane."
    )

FLOORS = {
    "leaderFirst": (
        wave_clause
        + " Direct execution stays available for trivial, same-file, or "
        "dependency-serial work."
    ),
    "guarded": (
        "Serial work stays in the leader lane, but a risk condition (cross-subsystem, "
        "protocol or persistence, irreversible or release, unverified core assumption, "
        "repeated failure) spends exactly one read-only worker probe first. "
        + wave_clause
    ),
    "delegated": (
        "Delegated guidance is mandatory. Assign every useful dependency-ready unit up to "
        "the available roster, configured maximum, or ten workers, whichever is lower, and "
        "keep coordination, integration, and review in the leader lane. If the work is serial, "
        "use one worker. Fill every useful independent unit, but never invent units only to fill capacity. "
        "Open items you already reported in this session that need no user decision (unverified checks, "
        "flaky-test investigations, agreed follow-up fixes) are dependency-ready units: dispatch them to "
        "idle workers instead of only listing them. When dependent units wait on a base you integrate, "
        "keep only the conflict resolution and commit in the leader lane, dispatch the dependent units, "
        "then run or delegate long verification while they work. A leader mutation lane "
        "requires isolated checkout, explicit disjoint ownership, zero write overlap, and "
        "serial integration. Implementing it yourself requires "
        "`tm-agent leader turn route --route direct --no-dispatch-reason <reason>`. "
        + wave_clause
    ),
}
floor = FLOORS.get(level)
if floor is None:
    sys.exit(0)

project = control.get("project_id")
project = project if isinstance(project, str) and project else "this Project"
roster = " ({})".format(", ".join(names[:8])) if names else ""

print(
    "[term-mesh] Delegation floor for this turn — project: {}, level: {}, "
    "workers available: {}{}, max parallel: {}".format(
        project, level, workers, roster, cap
    )
)
if route_file:
    print(
        "Use the current Project route for every tm-agent command in this turn: "
        "prefix it with TERMMESH_LEADER_ROUTE_FILE={}.".format(route_file)
    )
print(floor)

narrow_path = sys.argv[3] if len(sys.argv) > 3 else ""
try:
    with open(narrow_path, "r", encoding="utf-8") as handle:
        last_dispatched, last_wave = (int(v) for v in handle.read().split()[:2])
except Exception:
    last_dispatched = last_wave = None
if last_wave is not None and 0 <= last_dispatched < last_wave:
    print(
        "Your previous turn dispatched to {} worker(s) against a wave of {}. Before this turn ends, "
        "check the open items you reported earlier: dispatch each one that needs no user "
        "decision to an idle worker.".format(last_dispatched, last_wave)
    )
TURN_HOOK_FLOOR
fi
# Consumed whether or not the floor printed, so a stale note never resurfaces.
[ "$MODE" != --start ] || rm -f "$NARROW_FILE" 2>/dev/null || true

exit 0
