#!/usr/bin/env python3
"""A relay pane adopted into a workspace team replies to its leader (#1358).

The leader is this app. The member is a shell on another Mac, reached as a
relay pane: the staged GUI fixture on `TERMMESH_E2E_REMOTE_FIXTURE_SSH_TARGET`
hosts it. That shell started before it joined any team, so it has no
`TERMMESH_TEAM`, `TERMMESH_AGENT_NAME` or route variable. `team.adopt_panels`
makes the leader app stage a route file named after the pane's surface id on
the remote host, and `tm-agent reply` there finds it (#1357).

The test checks, in order:

1. adopting the relay pane stages `~/.term-mesh/agent-routes/surface-<id>.json`
   on the remote host, owner-only;
2. `tm-agent reply` in that shell, with no team environment, lands on the
   leader's board as one report and one inbox post (as a local worker's
   reply does), both from the adopted member's name and none from
   `anonymous`;
3. `--from <other member>` and `--team <other team>` are refused and are
   recorded nowhere;
4. after the member is removed, the route file is gone, the same reply does
   not reach the leader, and the remote shell is still alive.

Run it with the staged remote fixture and its GUI host:

  TERMMESH_E2E_REQUIRE_REMOTE_PROJECT=1 \\
  TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1 TERMMESH_E2E_GUI_SESSION_OWNER_FIXTURE=1 \\
  TERMMESH_E2E_REQUIRE_SESSION_OWNER_REDIRECT=1 \\
  TERMMESH_E2E_REMOTE_FIXTURE_SSH_TARGET=<host> TERMMESH_E2E_CANDIDATE_SHA=<HEAD> \\
  ./scripts/run-tests-v2.sh tests_v2/test_workspace_team_remote_member_reply.py
"""
from __future__ import annotations

import json
import os
import re
import shlex
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError
from test_remote_adopted_pane_restart_reattach import (
    PROFILE_ENV, _remote, _surfaces, _text, _wait,
)

MEMBER = "remote-mate"
FORGED_MEMBER = "other-mate"
FORGED_TEAM = "ws-0000feed"
ROUTE_DIR = "~/.term-mesh/agent-routes"


def _route_names(surface_id: str) -> list[str]:
    """The two file names #1358 writes for one 16-byte surface id."""
    hex32 = surface_id.replace("-", "").lower()
    canonical = str(uuid.UUID(hex=hex32))
    return [f"surface-{canonical}.json", f"surface-{hex32}.json"]


def _route_listing(target: str, names: list[str]) -> dict[str, str]:
    """`stat` mode and owner of each named route file that exists remotely."""
    q = " ".join(shlex.quote(n) for n in names)
    result = _remote(
        target,
        f"cd {ROUTE_DIR} 2>/dev/null || exit 0; "
        f"for f in {q}; do [ -e \"$f\" ] && stat -f '%N %Lp %Su' \"$f\"; done; exit 0",
    )
    found = {}
    for line in result.stdout.splitlines():
        parts = line.split()
        if len(parts) == 3:
            found[parts[0]] = f"{parts[1]} {parts[2]}"
    return found


def _remove_routes(target: str, names: list[str]) -> None:
    q = " ".join(shlex.quote(f"{ROUTE_DIR}/{n}") for n in names)
    _remote(target, f"rm -f {q}")


def _run_in_pane(c, sid: str, command: str, timeout_s: float = 60) -> tuple[int, str]:
    """Run `command` in the pane's shell; return its exit status and output.

    The echoed command line holds both markers too, but its end marker is
    followed by `$?`, not digits, so the digit match is the output's.
    """
    tag = uuid.uuid4().hex[:10]
    start, end = f"B{tag}", f"E{tag}"
    c.send_surface(sid, f"echo {start}; {command} 2>&1; echo {end}=$?\n")
    done = re.compile(rf"{end}=(\d+)")

    def finished():
        text = _text(c, sid)
        match = done.search(text)
        if not match:
            return None
        begin = text.rfind(start, 0, match.start())
        return int(match.group(1)), text[begin + len(start):match.start()]

    result = _wait(finished, timeout_s=timeout_s, interval_s=0.25)
    if result is None:
        raise termmeshError(
            f"the remote shell did not finish {command!r} in {timeout_s}s; "
            f"screen tail: {_text(c, sid)[-1200:]!r}"
        )
    return result


def _run_as_shell(target: str, env: dict[str, str], command: str) -> tuple[int, str]:
    """Run `command` over ssh with the remote shell's own TERMMESH_* values."""
    assigns = " ".join(f"{k}={shlex.quote(v)}" for k, v in sorted(env.items()))
    result = _remote(target, f"env {assigns} {command} 2>&1")
    return result.returncode, result.stdout


KNOWN_TEAMS: set[str] = {FORGED_TEAM}


def _all_messages(c) -> list[dict]:
    """Every team message the leader app holds: its listed teams, plus the
    adopted team and the forged name even when no listed team has them."""
    # A lookup that fails raises: an absence check must not pass because the
    # board could not be read.
    teams = c._call("team.list", {})
    if isinstance(teams, dict):
        teams = teams.get("teams")
    if not isinstance(teams, list):
        raise termmeshError(f"team.list returned no team list: {teams!r}")
    names = {t.get("team_name") or t.get("name") for t in teams if isinstance(t, dict)}
    out = []
    for name in sorted(n for n in names | KNOWN_TEAMS if n):
        listing = c._call("team.message.list", {"team_name": name})
        messages = listing.get("messages") if isinstance(listing, dict) else None
        if not isinstance(messages, list):
            raise termmeshError(f"team.message.list {name} returned no message list: {listing!r}")
        for m in messages:
            out.append({**m, "_team": name})
    return out


def _messages_with(c, marker: str) -> list[dict]:
    return [m for m in _all_messages(c) if marker in str(m.get("content", ""))]


def _reply_cmd(tm_agent: str, marker: str, flags: str = "") -> str:
    """`tm-agent reply` with the worker reply contract's STATUS header."""
    body = f"$(printf 'STATUS: DONE\\n\\n%s' {shlex.quote(marker)})"
    return f"{tm_agent} reply {flags} \"{body}\"".replace("  ", " ")


# How tm-agent reports a reply the leader app refused. The app refuses with
# forged_agent or forged_team; the reverse route does not carry that code to
# tm-agent today, which then prints the codeless form. Either is a refusal.
def _refused_as_forged(rc: int, out: str, code: str) -> bool:
    return (
        rc == 1
        and '"code": "report_not_recorded"' in out
        and (
            f"remote leader proxy [{code}]" in out
            or "remote leader proxy returned non-ok" in out
        )
    )


def main() -> int:
    raw = os.environ.get(PROFILE_ENV, "").strip()
    profile = json.loads(raw)[0] if raw else {}
    target = profile.get("sshTarget", "")
    remote_sock = profile.get("remoteSocket", "")
    if not target or not remote_sock.endswith("/gui-peer.sock"):
        print(
            "SKIP: needs the staged remote GUI fixture "
            "(TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1, TERMMESH_E2E_GUI_SESSION_OWNER_FIXTURE=1)"
        )
        return 0

    route_names: list[str] = []
    preexisting: set[str] = set()
    failures: list[str] = []
    with termmesh() as c:
        workspace = c.current_workspace()
        before = _surfaces(c)
        if not before:
            raise termmeshError("the leader workspace has no local pane")
        leader_panel = before[0]
        c._call("debug.peer.open_remote_pane", {
            "ssh_target": target, "remote_sock_path": remote_sock,
        })
        result = _wait(
            lambda: c.peer_pane_status().get("last_open_result") or None, timeout_s=90
        )
        if not isinstance(result, dict) or not result.get("ok"):
            raise termmeshError(f"opening the remote pane failed: {result!r}")
        added = [sid for sid in _surfaces(c) if sid not in before]
        if len(added) != 1:
            raise termmeshError(f"expected one new pane, got {added!r}")
        remote = added[0]
        live = _wait(
            lambda: [s for s in (c.peer_pane_status().get("pane_sessions") or []) if s.get("healthy")],
            timeout_s=60,
        )
        if not live:
            raise termmeshError(f"the remote pane never went live: {c.peer_pane_status()!r}")

        try:
            # The member's shell: on the other Mac, with no team environment.
            rc, out = _run_in_pane(
                c, remote,
                "echo HOST=$(uname -n) SID=$TERMMESH_SURFACE_ID "
                "TEAM=${TERMMESH_TEAM-unset} AGENT=${TERMMESH_AGENT_NAME-unset} "
                "ROUTE=${TERMMESH_LEADER_ROUTE_FILE-unset} "
                "TAG=${TERMMESH_LEADER_TEAM_UUID-unset} BIN=${TERMMESH_APP_BIN-unset}",
            )
            fields = dict(re.findall(r"(\w+)=(\S*)", out))
            print(f"remote shell: {fields}")
            if fields.get("HOST", "") == os.uname().nodename:
                raise termmeshError(f"the relay pane's shell runs on this Mac: {fields!r}")
            for key in ("TEAM", "AGENT", "ROUTE", "TAG"):
                if fields.get(key) != "unset":
                    raise termmeshError(f"the remote shell already has {key}: {fields!r}")
            surface_id = fields.get("SID", "")
            if len(surface_id.replace("-", "")) != 32:
                raise termmeshError(f"the remote shell has no 16-byte surface id: {fields!r}")
            route_names = _route_names(surface_id)
            _, env_out = _run_in_pane(c, remote, "echo PID=$$; env | grep '^TERMMESH_' | sed 's/^/ENV:/'")
            shell_pid = int(re.search(r"PID=(\d+)", env_out).group(1))
            shell_env = dict(
                line[4:].split("=", 1) for line in env_out.splitlines()
                if line.startswith("ENV:") and "=" in line
            )
            print(f"remote shell pid {shell_pid}, TERMMESH_* keys: {sorted(shell_env)}")
            preexisting = set(_route_listing(target, route_names))
            if preexisting:
                raise termmeshError(
                    f"route files exist before adoption and are left in place: {sorted(preexisting)!r}"
                )
            bin_dir = fields.get("BIN", "unset")
            tm_agent = shlex.quote(
                (bin_dir if bin_dir != "unset" else "/tmp/term-mesh-release-relay-target/release")
                + "/tm-agent"
            )
            rc, out = _run_in_pane(c, remote, f"{tm_agent} --version")
            print(f"remote tm-agent {tm_agent}: rc={rc} {out.strip()!r}")

            adopted = c._call("team.adopt_panels", {
                "workspace_id": workspace,
                "leader_panel_id": leader_panel,
                "members": [{"panel_id": remote, "name": MEMBER}],
            })
            team = adopted["team_name"]
            KNOWN_TEAMS.add(team)
            print(f"adopted into {team}: {adopted.get('adopted')!r}")

            # 1. The leader app stages the route on the remote host.
            routes = _wait(
                lambda: (lambda found: found if len(found) == 2 else None)(
                    _route_listing(target, route_names)
                ),
                timeout_s=45, interval_s=0.5,
            )
            if not routes:
                raise termmeshError(
                    f"route files not staged on {target} within 45s: "
                    f"found {_route_listing(target, route_names)!r} of {route_names!r}"
                )
            if any(not mode.startswith("600 ") for mode in routes.values()):
                raise termmeshError(f"route files are not owner-only: {routes!r}")
            print(f"PASS: adoption staged {sorted(routes)} on {target} as 0600")

            # 2. A reply with no team environment reaches the leader as one report and one inbox post.
            # With no task assigned, tm-agent records the reply and exits 2
            # (no_active_task); that is its normal outcome for this reply.
            marker = f"reply-{uuid.uuid4().hex[:12]}"
            rc, out = _run_in_pane(c, remote, _reply_cmd(tm_agent, marker))
            if rc not in (0, 2) or (rc == 2 and "no_active_task" not in out):
                raise termmeshError(f"tm-agent reply failed (rc={rc}): {out.strip()!r}")
            _wait(lambda: _messages_with(c, marker), timeout_s=20, interval_s=0.5)
            time.sleep(3)  # a duplicate would arrive within the same window
            got = _messages_with(c, marker)
            summary = [(m.get("from"), m.get("type"), m.get("to"), m["_team"]) for m in got]
            print(f"board entries for the reply: {summary!r}")
            # A reply leaves two entries, as a local worker's does. Both carry
            # type=report: team.report records one with no `to`, and the inbox
            # post that follows names to=leader.
            kinds = sorted(str(m.get("to")) for m in got)
            if (
                len(got) != 2
                or kinds != ["None", "leader"]
                or any(m.get("type") != "report" for m in got)
                or any(m.get("from") != MEMBER or m["_team"] != team for m in got)
            ):
                failures.append(
                    f"expected one report record and one inbox post in {team}, both type=report "
                    f"and from {MEMBER}, got (from, type, to, team) {summary!r}"
                )
            else:
                print(f"PASS: the reply reached {team} as a report and an inbox post, both from {MEMBER}")

            # 3. Forged author or team is refused and recorded nowhere.
            for flag, value, code in (
                ("--from", FORGED_MEMBER, "forged_agent"),
                ("--team", FORGED_TEAM, "forged_team"),
            ):
                forged = f"forged-{uuid.uuid4().hex[:12]}"
                rc, out = _run_in_pane(c, remote, _reply_cmd(tm_agent, forged, f"{flag} {value}"))
                time.sleep(3)
                leaked = _messages_with(c, forged)
                if leaked or not _refused_as_forged(rc, out, code):
                    raise termmeshError(
                        f"reply {flag} {value} was not refused as forged: rc={rc} "
                        f"out={out.strip()!r} recorded={leaked!r}"
                    )
                # The same route still carries an honest reply, so the refusal
                # came from the forged option and not from a broken route.
                honest = f"honest-{uuid.uuid4().hex[:12]}"
                hrc, hout = _run_in_pane(c, remote, _reply_cmd(tm_agent, honest))
                if hrc not in (0, 2) or (hrc == 2 and "no_active_task" not in hout):
                    raise termmeshError(
                        f"an honest reply after {flag} failed (rc={hrc}): {hout.strip()!r}"
                    )
                if not _wait(lambda: _messages_with(c, honest), timeout_s=20, interval_s=0.5):
                    raise termmeshError(f"an honest reply after {flag} did not reach the leader")
                named = f"[{code}]" in out
                print(
                    f"PASS: reply {flag} {value} refused (rc=1, report_not_recorded, "
                    f"{'names ' + code if named else 'code not carried to tm-agent'}), "
                    f"recorded nowhere; an honest reply right after still arrives"
                )

            # 4. Removing the member takes the route down.
            c._call("team.detach", {"agent_name": MEMBER, "team_name": team})
            gone = _wait(
                lambda: not _route_listing(target, route_names), timeout_s=45, interval_s=0.5
            )
            if not gone:
                raise termmeshError(
                    f"route files still on {target} 45s after removal: "
                    f"{_route_listing(target, route_names)!r}"
                )
            # team.detach also closes a member's pane in the leader app, so the
            # rest runs over ssh in the same environment the shell has.
            after = f"after-{uuid.uuid4().hex[:12]}"
            rc, out = _run_as_shell(target, shell_env, _reply_cmd(tm_agent, after))
            time.sleep(3)
            leaked = _messages_with(c, after)
            if leaked:
                failures.append(f"a reply after removal reached the leader: {leaked!r}")
            alive = _remote(target, f"kill -0 {shell_pid}").returncode == 0
            if not alive:
                failures.append(f"the remote shell {shell_pid} did not survive removal")
            pane_kept = remote in _surfaces(c)
            print(
                f"after removal: route deleted; reply rc={rc} out={out.strip()[-300:]!r}; "
                f"recorded={bool(leaked)}; remote shell alive={alive}; leader pane kept={pane_kept}"
            )
            if not leaked and alive:
                print("PASS: removal deleted the route, the reply reached no leader, the shell lives")

        finally:
            for name in sorted(KNOWN_TEAMS - {FORGED_TEAM}):
                try:
                    c._call("team.detach", {"agent_name": MEMBER, "team_name": name})
                except termmeshError:
                    pass
            ours = [n for n in route_names if n not in preexisting]
            if ours:
                _wait(lambda: not _route_listing(target, ours), timeout_s=20, interval_s=0.5)
                _remove_routes(target, ours)
    if failures:
        raise termmeshError("; ".join(failures))
    return 0


if __name__ == "__main__":
    sys.exit(main())
