#!/usr/bin/env python3
"""A daemon pane whose shell dies with the daemon reopens the Claude session it ran.

A daemon shell outlives the app but not the daemon or a reboot. The bundled
Claude Code plugin reports each session's id at SessionStart; when the app
has to start such a pane's shell anew it starts `claude --resume <id>` there,
with the options the session was started with, instead of a bare shell.

A fake `claude` stands in for Claude Code: it logs its argv, writes the
transcript a session with a prompt has, and reports through the bundled
plugin's own run.sh, so the hook, the CLI, the app and the restore all run.

Asserted, on a daemon pane D, each round killing the daemon and starting a
new one:
1. D's Claude, started with options and a first prompt, comes back as
   `claude --resume <id> <options>` without the prompt, and the app says
   `resumed` for the new pane.
2. The reopened Claude reports again, so a second daemon death reopens it again.
3. After the user leaves Claude (SessionEnd prompt_input_exit) the next
   restore starts a bare shell: `new_shell`, and Claude does not start.
4. A session without a transcript (no prompt was ever sent) is not reopened:
   `shell_only` with reason `no_transcript`.

With TERMMESH_E2E_REAL_CLAUDE=1, a fifth round runs the installed Claude Code
(`--model haiku`), sends it one prompt, kills the daemon, and checks that the
new pane runs `claude --resume <id> --model haiku` showing the earlier answer.
It needs a logged-in `claude` on the test Mac and spends one short prompt.
"""
from __future__ import annotations

import os
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DAEMON_SOCKET = os.environ.get("TERMMESH_DAEMON_UNIX_PATH", "")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
DAEMON_PANES_KEY = "terminal.daemonOwnedPanes.enabled"
RESUME_KEY = "claudeResumeAfterRestart"
SID_1 = "8f1c2a4e-1111-4b2c-9d3e-0a1b2c3d4e5f"
SID_2 = "8f1c2a4e-2222-4b2c-9d3e-0a1b2c3d4e5f"
REAL_CLAUDE = os.environ.get("TERMMESH_E2E_REAL_CLAUDE") == "1"

FAKE_CLAUDE_C = r"""
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static volatile sig_atomic_t leave = 0;
static void on_usr1(int sig) { (void)sig; leave = 1; }

static void read_line(const char *path, char *out, size_t size) {
    out[0] = 0;
    FILE *f = fopen(path, "r");
    if (!f) return;
    if (fgets(out, (int)size, f)) out[strcspn(out, "\n")] = 0;
    fclose(f);
}

static char events_path[PATH_MAX];

static void note(const char *what, const char *sid, int value) {
    FILE *f = fopen(events_path, "a");
    if (!f) return;
    fprintf(f, "%d %s %s %d\n", (int)getpid(), what, sid, value);
    fclose(f);
}

static int hook(const char *event, const char *json) {
    const char *dirs = getenv("CLAUDE_CODE_PLUGIN_DIRS");
    if (!dirs) return -1;
    char copy[4096];
    snprintf(copy, sizeof copy, "%s", dirs);
    for (char *dir = strtok(copy, ":"); dir; dir = strtok(NULL, ":")) {
        if (!strstr(dir, "claude-plugin")) continue;
        char cmd[PATH_MAX + 64];
        snprintf(cmd, sizeof cmd, "'%s/hooks/run.sh' %s >/dev/null 2>&1", dir, event);
        FILE *p = popen(cmd, "w");
        if (!p) return -1;
        fputs(json, p);
        return pclose(p);
    }
    return -1;
}

int main(int argc, char **argv) {
    /* Before anything else: the test signals once the app has the record,
       which can be while the SessionStart hook still runs. */
    signal(SIGUSR1, on_usr1);
    char dir[PATH_MAX], path[PATH_MAX], sid[128] = "", cwd[PATH_MAX];
    snprintf(dir, sizeof dir, "%s", argv[0]);
    char *slash = strrchr(dir, '/');
    if (!slash) return 2;
    *slash = 0;
    snprintf(events_path, sizeof events_path, "%s/events.log", dir);

    snprintf(path, sizeof path, "%s/argv.log", dir);
    FILE *log = fopen(path, "a");
    for (int i = 0; i < argc; i++) fprintf(log, "%s%s", i ? "\x1f" : "", argv[i]);
    fprintf(log, "\n");
    fclose(log);

    for (int i = 1; i + 1 < argc; i++)
        if (strcmp(argv[i], "--resume") == 0) snprintf(sid, sizeof sid, "%s", argv[i + 1]);
    int resumed = sid[0] != 0;
    if (!resumed) {
        snprintf(path, sizeof path, "%s/next-sid", dir);
        read_line(path, sid, sizeof sid);
    }

    char transcript[PATH_MAX];
    snprintf(transcript, sizeof transcript, "%s/%s.jsonl", dir, sid);
    snprintf(path, sizeof path, "%s/no-transcript", dir);
    if (access(path, F_OK) != 0) {
        FILE *t = fopen(transcript, "a");
        if (t) { fputs("{}\n", t); fclose(t); }
    }

    char pid[32];
    snprintf(pid, sizeof pid, "%d", (int)getpid());
    setenv("CLAUDE_PID", pid, 1);
    snprintf(path, sizeof path, "%s/pid", dir);
    FILE *pf = fopen(path, "w");
    if (pf) { fputs(pid, pf); fclose(pf); }

    if (!getcwd(cwd, sizeof cwd)) return 2;
    char json[PATH_MAX * 3];
    snprintf(json, sizeof json,
             "{\"session_id\":\"%s\",\"cwd\":\"%s\",\"transcript_path\":\"%s\",\"source\":\"%s\"}",
             sid, cwd, transcript, resumed ? "resume" : "startup");
    int status = hook("session-start", json);
    note("session-start", sid, status);
    printf("FAKE-CLAUDE-READY %s hook=%d\n", sid, status);
    fflush(stdout);

    while (!leave) pause();
    note("usr1", sid, 0);
    snprintf(json, sizeof json, "{\"session_id\":\"%s\",\"reason\":\"prompt_input_exit\"}", sid);
    status = hook("session-end", json);
    note("session-end", sid, status);
    printf("FAKE-CLAUDE-LEFT %s hook=%d\n", sid, status);
    return 0;
}
"""


def fail(msg: str) -> None:
    raise termmeshError(msg)


def wait_for(pred, timeout_s: float, what: str, step_s: float = 0.3):
    deadline = time.time() + timeout_s
    last = None
    while time.time() < deadline:
        try:
            last = pred()
            if last:
                return last
        except termmeshError as exc:
            last = exc
        time.sleep(step_s)
    fail(f"timed out after {timeout_s}s waiting for {what} (last={last!r})")


def defaults_read(key: str):
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, key], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def defaults_write_bool(key: str, on: bool) -> None:
    subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, key, "-bool", "true" if on else "false"], check=True)


def defaults_restore(key: str, old) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, key], capture_output=True)
    else:
        defaults_write_bool(key, old == "1")


def daemon_pids() -> set[int]:
    """Only the term-meshd processes holding this run's daemon socket."""
    out = subprocess.run(
        ["lsof", "-a", "-c", "term-meshd", "-Fp", "--", DAEMON_SOCKET],
        capture_output=True, text=True,
    ).stdout
    return {int(line[1:]) for line in out.splitlines() if line.startswith("p")}


def start_daemon(image: str) -> subprocess.Popen:
    base = DAEMON_SOCKET[:-len(".sock")] if DAEMON_SOCKET.endswith(".sock") else DAEMON_SOCKET
    env = dict(os.environ)
    env.update({
        "TERMMESH_DAEMON_UNIX_PATH": DAEMON_SOCKET,
        "TERMMESH_PEER_SOCKET": base + "-peer.sock",
        "TERM_MESH_HTTP_DISABLED": "1",
    })
    log = open("/tmp/term-mesh-e2e-replacement-daemon.log", "ab")
    return subprocess.Popen([image], env=env, stdout=log, stderr=log, stdin=subprocess.DEVNULL)


class Daemon:
    """Kills the run's daemon and starts another the way the runner does."""

    def __init__(self) -> None:
        self.replacement: subprocess.Popen | None = None

    def restart(self) -> None:
        before = daemon_pids()
        if len(before) != 1:
            fail(f"expected one daemon on {DAEMON_SOCKET}, found {sorted(before)}")
        old_pid = next(iter(before))
        image = subprocess.run(
            ["ps", "-o", "comm=", "-p", str(old_pid)], capture_output=True, text=True
        ).stdout.strip()
        if not image or not os.path.exists(image):
            fail(f"cannot read the image of daemon pid {old_pid}: {image!r}")
        os.kill(old_pid, signal.SIGKILL)
        wait_for(lambda: not daemon_pids(), 15, "the killed daemon to exit")
        if self.replacement is not None:
            self.replacement.wait(timeout=10)
        self.replacement = start_daemon(image)
        wait_for(
            lambda: (lambda now: len(now) == 1 and not (now & before))(daemon_pids()),
            30, "the replacement daemon to listen",
        )

    def stop(self) -> None:
        if self.replacement is not None and self.replacement.poll() is None:
            self.replacement.kill()
            self.replacement.wait(timeout=10)


def argv_lines(fake_dir: Path) -> list[list[str]]:
    path = fake_dir / "argv.log"
    if not path.exists():
        return []
    return [line.split("\x1f") for line in path.read_text().splitlines() if line]


def status(c) -> dict:
    return c._call("claude.resume.status", {}) or {}


def recorded(c, sid: str):
    return next((r for r in status(c).get("records") or [] if r.get("session_id") == sid), None)


def outcome_for(c, surface: str):
    want = surface.lower()
    return next(
        (o for o in status(c).get("outcomes") or [] if (o.get("panel_id") or "").lower() == want),
        None,
    )


def replacement_surface(c, ws: str, ended: str, known: set[str], what: str) -> str:
    def replaced():
        now = {s for _, s, _ in c.list_surfaces(ws)}
        if ended in now:
            return None
        fresh = now - known
        return next(iter(fresh)) if len(fresh) == 1 else None

    return wait_for(replaced, 60, what)


def real_claude_round(c, ws: str, pane: str, known: set[str], daemon: "Daemon") -> None:
    work = Path(tempfile.mkdtemp(prefix="tm-e2e-realclaude-", dir="/tmp")).resolve()
    sid = None
    try:
        c.send_surface(pane, f"cd {work} && claude --model haiku\n")

        def ready():
            text = c.read_terminal_text(pane)
            if "Trust this folder" in text or "trust this folder" in text:
                # "Yes, I trust this folder" is the second choice.
                c.send_surface(pane, "\x1b[B")
                time.sleep(0.3)
                c.send_surface(pane, "\r")
                time.sleep(1.0)
                return None
            return next(
                (r for r in status(c).get("records") or [] if os.path.realpath(r.get("cwd", "")) == str(work)),
                None,
            )

        record = wait_for(ready, 90, "the real Claude session to be recorded", step_s=1.0)
        sid = record["session_id"]
        if record.get("flags") != ["--model", "haiku"]:
            fail(f"real Claude recorded the wrong flags: {record!r}")
        c.send_surface(pane, "What is 6*7? Reply with only the number.")
        time.sleep(0.5)
        c.send_surface(pane, "\r")
        wait_for(lambda: "42" in c.read_terminal_text(pane), 120, "the real Claude to answer", step_s=1.0)

        daemon.restart()
        pane = replacement_surface(c, ws, pane, known, "a new shell after the real Claude's daemon died")
        got = wait_for(lambda: outcome_for(c, pane), 15, "the real Claude restore outcome")
        if got.get("state") != "resumed" or got.get("session_id") != sid:
            fail(f"real Claude outcome: {got!r}")

        def running():
            out = subprocess.run(["pgrep", "-fl", "--", f"--resume {sid}"], capture_output=True, text=True).stdout
            return out if "--model haiku" in out else None

        wait_for(running, 30, "the resumed real Claude process")
        # Ends the resumed Claude by its pid in `finally`; the first one died
        # with the daemon.
        wait_for(lambda: "42" in c.read_terminal_text(pane), 60, "the resumed session to show the earlier answer", step_s=1.0)
        print("PASS round 5: the real Claude session came back with its option and its conversation")
    finally:
        if sid:
            # Only the processes this round started: the session id is new.
            out = subprocess.run(["pgrep", "-f", "--", f"--resume {sid}"], capture_output=True, text=True).stdout
            for pid in out.split():
                try:
                    os.kill(int(pid), signal.SIGTERM)
                except (ProcessLookupError, ValueError):
                    pass
        subprocess.run(["rm", "-rf", str(work)], check=False)


def main() -> int:
    if not DAEMON_SOCKET or not os.path.exists(DAEMON_SOCKET):
        fail(f"E2E daemon socket missing: {DAEMON_SOCKET!r}")
    default_daemon = os.path.join(os.environ.get("TMPDIR", "/tmp"), "term-meshd.sock")
    if os.path.realpath(DAEMON_SOCKET) == os.path.realpath(default_daemon):
        fail("refusing to kill the production daemon: TERMMESH_DAEMON_UNIX_PATH is the default socket")

    fake_dir = Path(tempfile.mkdtemp(prefix="tm-e2e-fakeclaude-", dir="/tmp")).resolve()
    (fake_dir / "fake.c").write_text(FAKE_CLAUDE_C)
    subprocess.run(["cc", "-O0", "-o", str(fake_dir / "claude"), str(fake_dir / "fake.c")], check=True)
    fake = str(fake_dir / "claude")
    options = ["--model", "opus", "--dangerously-skip-permissions"]

    old_daemon_panes = defaults_read(DAEMON_PANES_KEY)
    old_resume = defaults_read(RESUME_KEY)
    daemon = Daemon()
    try:
        defaults_write_bool(RESUME_KEY, True)
        defaults_write_bool(DAEMON_PANES_KEY, False)
        with termmesh(SOCKET_PATH) as c:
            created: list[str] = []
            try:
                ws = c.new_workspace()
                created.append(ws)
                time.sleep(1.0)
                seed = c.list_surfaces(ws)[0][1]
                c.focus_surface(seed)
                c.wait_for_terminal_text(seed, timeout_s=15)

                defaults_write_bool(DAEMON_PANES_KEY, True)
                c.new_split("right")
                pane = wait_for(
                    lambda: next((s for _, s, _ in c.list_surfaces(ws) if s != seed), None),
                    15, "daemon pane D",
                )
                c.wait_for_terminal_text(pane, timeout_s=20)
                state = c._call("debug.daemon_fallback_banner", {"surface_id": pane}) or {}
                if not state.get("daemon_owned") or state.get("showing"):
                    fail(f"pane D does not run a daemon shell: {state!r}")
                known = {seed, pane}

                # Round 1: options and a first prompt; the prompt must not come back.
                (fake_dir / "next-sid").write_text(SID_1 + "\n")
                c.send_surface(pane, f"{fake} {' '.join(options)} 'first prompt'\n")
                record = wait_for(lambda: recorded(c, SID_1), 20, "the session to be recorded")
                if record.get("flags") != options or record.get("command") != fake:
                    fail(f"recorded the wrong command: {record!r}")
                first_key = record.get("key")
                daemon.restart()
                pane = replacement_surface(c, ws, pane, known, "a new shell in D after the daemon died")
                known.add(pane)
                want = [fake, "--resume", SID_1, *options]
                wait_for(lambda: len(argv_lines(fake_dir)) == 2, 30, "the resumed claude to start")
                if argv_lines(fake_dir)[1] != want:
                    fail(f"resumed with {argv_lines(fake_dir)[1]!r}, want {want!r}")
                got = wait_for(lambda: outcome_for(c, pane), 10, "the restore outcome")
                if got.get("state") != "resumed" or got.get("session_id") != SID_1:
                    fail(f"outcome after round 1: {got!r}")
                print("PASS round 1: the session came back with its options and without the prompt")

                # Round 2: the reopened Claude reported again, so it comes back again.
                # Filed under the new shell's key by the reopened Claude's own
                # report: the restore removed the record it used.
                wait_for(
                    lambda: (lambda r: r if r and r.get("key") != first_key else None)(recorded(c, SID_1)),
                    20, "the reopened session to be recorded again under its new shell",
                )
                daemon.restart()
                pane = replacement_surface(c, ws, pane, known, "a new shell in D after the second death")
                known.add(pane)
                wait_for(lambda: len(argv_lines(fake_dir)) == 3, 30, "the second resume")
                if argv_lines(fake_dir)[2] != want:
                    fail(f"second resume ran {argv_lines(fake_dir)[2]!r}")
                got = wait_for(lambda: outcome_for(c, pane), 10, "the second restore outcome")
                if got.get("state") != "resumed":
                    fail(f"outcome after round 2: {got!r}")
                print("PASS round 2: the reopened session came back again")

                # Round 3: the user leaves Claude; the next restore is a bare shell.
                fake_pid = int((fake_dir / "pid").read_text())
                os.kill(fake_pid, signal.SIGUSR1)
                try:
                    wait_for(lambda: recorded(c, SID_1) is None, 20, "the session the user left to be forgotten")
                except termmeshError:
                    events = (fake_dir / "events.log").read_text() if (fake_dir / "events.log").exists() else ""
                    print(f"fake pid {fake_pid} events:\n{events}records: {status(c).get('records')!r}")
                    raise
                daemon.restart()
                pane = replacement_surface(c, ws, pane, known, "a new shell in D after the third death")
                known.add(pane)
                got = wait_for(lambda: outcome_for(c, pane), 15, "the third restore outcome")
                if got.get("state") != "new_shell":
                    fail(f"outcome after the user left: {got!r}")
                c.send_surface(pane, "echo tm-e2e-bare-$((40+2))\n")
                wait_for(lambda: "tm-e2e-bare-42" in c.read_terminal_text(pane), 20, "the bare shell to run a command")
                if len(argv_lines(fake_dir)) != 3:
                    fail(f"claude started after the user left it: {argv_lines(fake_dir)!r}")
                print("PASS round 3: a session the user left is not reopened")

                # Round 4: no prompt was sent, so there is no transcript to reopen.
                (fake_dir / "no-transcript").write_text("")
                (fake_dir / "next-sid").write_text(SID_2 + "\n")
                c.send_surface(pane, f"{fake}\n")
                wait_for(lambda: recorded(c, SID_2), 20, "the empty session to be recorded")
                daemon.restart()
                pane = replacement_surface(c, ws, pane, known, "a new shell in D after the fourth death")
                got = wait_for(lambda: outcome_for(c, pane), 15, "the fourth restore outcome")
                if got.get("state") != "shell_only" or got.get("reason") != "no_transcript":
                    fail(f"outcome for an empty session: {got!r}")
                if any("--resume" in line and SID_2 in line for line in argv_lines(fake_dir)):
                    fail(f"an empty session was resumed: {argv_lines(fake_dir)!r}")
                print("PASS round 4: a session without a transcript is not reopened")

                if REAL_CLAUDE:
                    known.add(pane)
                    real_claude_round(c, ws, pane, known, daemon)
            finally:
                for ws_id in created:
                    try:
                        c._call("workspace.close", {"workspace_id": ws_id})
                    except termmeshError as exc:
                        print(f"WARN: closing workspace {ws_id} failed: {exc}")
                daemon.stop()
                pid_file = fake_dir / "pid"
                if pid_file.exists():
                    try:
                        os.kill(int(pid_file.read_text()), signal.SIGKILL)
                    except (ProcessLookupError, ValueError):
                        pass
    finally:
        defaults_restore(DAEMON_PANES_KEY, old_daemon_panes)
        defaults_restore(RESUME_KEY, old_resume)
        subprocess.run(["rm", "-rf", str(fake_dir)], check=False)
    return 0


if __name__ == "__main__":
    sys.exit(main())
