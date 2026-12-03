#!/usr/bin/env python3
"""Live daemon E2E for the remote Background tab's surface calls under load.

The Review Board reads a remote pane's background jobs through two calls on
the pane's own peer connection: surface.claude_background (the Claude
transcript lines that report jobs) and surface.background_log (a job's
output file). Covers the capability, the attachment check, transcript paging
from an offset, the host's path confinement, and a burst of both calls
pipelined on one connection while another attached surface keeps streaming:
every answer must come back once, under its own correlation id, and the
stream must still be flowing afterwards. The answers share the connection's
one writer with the stream, so the stream's longest gap is recorded.
"""

from __future__ import annotations

import json
import os
import shlex
import shutil
import statistics
import sys
import tempfile
import time
import uuid
from contextlib import closing
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import peer_client as pc
from peer_client import PeerClient, PeerClientError, TermMeshDaemon

CLAUDE_BACKGROUND = "surface.claude_background"
BACKGROUND_LOG = "surface.background_log"
SESSION_ID = str(uuid.uuid4())
BURST_EACH = int(os.environ.get("TERMMESH_E2E_BG_BURST", "100"))
# The stream waits behind answers already queued on the same writer, so the
# gap during the burst depends on how fast this client reads. After the
# burst the stream must be back within this long.
STREAM_RESUME_S = 5.0
MAX_ANSWER_LINE_BYTES = 2 << 20


def require(condition: bool, message: str) -> None:
    if not condition:
        raise PeerClientError(message)


def marker_lines(count: int, start: int = 0, pad: int = 0) -> list[str]:
    """Transcript lines the host must send: each carries a job marker."""
    lines = []
    for i in range(start, start + count):
        kind = i % 4
        if kind == 0:
            line = {"type": "assistant", "message": {"content": [{"type": "tool_use", "id": f"toolu_{i}",
                    "name": "Bash", "input": {"command": f"sleep {i}", "run_in_background": True}}]}}
        elif kind == 1:
            line = {"type": "user", "toolUseResult": {"backgroundTaskId": f"b{i}", "stdout": ""}}
        elif kind == 2:
            line = {"type": "user", "toolUseResult": {"isAsync": True, "agentId": f"a{i}"}}
        else:
            line = {"type": "attachment", "attachment": {"type": "queued_command",
                    "origin": {"kind": "task-notification"}, "prompt": f"<task-id>b{i}</task-id>"}}
        if pad:
            line["pad"] = "x" * pad
        lines.append(json.dumps(line, separators=(",", ":")))
    return lines


def filler_lines(count: int, size: int) -> list[str]:
    """Lines the host must not send: no job marker in them."""
    body = "y" * size
    return [json.dumps({"type": "assistant", "message": {"content": body}}) for _ in range(count)]


def answer(response, method: str) -> dict:
    require(response.ok, f"{method} refused: {response.error_code} {response.error_message}")
    return json.loads(response.result_json)


def write_lines(path: Path, lines: list[str], mode: str = "w") -> None:
    with open(path, mode) as f:
        for line in lines:
            f.write(line + "\n")


def main() -> int:
    fixture = Path(tempfile.mkdtemp(prefix="tm-bg-e2e-", dir="/tmp")).resolve()
    task_root = Path(f"/tmp/claude-{os.getuid()}") / f"tm-bg-e2e-{uuid.uuid4().hex[:8]}"
    tasks = task_root / "tasks"
    daemon = TermMeshDaemon()
    receipt: dict = {"session_id": SESSION_ID, "burst_each": BURST_EACH}
    try:
        work = fixture / "work"
        work.mkdir()
        bin_dir = fixture / "bin"
        bin_dir.mkdir()
        # The pane tracker names a pane's CLI by its process name.
        shutil.copy("/bin/sleep", bin_dir / "claude")
        home = daemon.home_dir
        sessions = home / ".claude" / "sessions"
        project = home / ".claude" / "projects" / "".join(c if c.isalnum() else "-" for c in str(work))
        project.mkdir(parents=True)
        transcript = project / f"{SESSION_ID}.jsonl"
        small = marker_lines(8)
        write_lines(transcript, [filler_lines(1, 40)[0], *small[:4], filler_lines(1, 40)[0], *small[4:]])

        tasks.mkdir(parents=True)
        log = tasks / "b1.output"
        log.write_text("tick 1\ntick 2\n")
        big_log = tasks / "b2.output"
        big_log.write_text("".join(f"line {i:06d}\n" for i in range(20000)))
        (task_root / "notes.txt").write_text("not a task output\n")
        (tasks / "escape.output").symlink_to("/etc/hosts")

        daemon.start()

        # The record claude writes for its own process: how the host pairs
        # the pane with its session.
        launcher = (
            f"mkdir -p {shlex.quote(str(sessions))} && "
            f"printf '{{\"pid\":%d,\"sessionId\":\"%s\",\"procStart\":\"%s\"}}' $$ {SESSION_ID} "
            f"\"$(LC_ALL=C date -u '+%a %b %e %H:%M:%S %Y')\" > {shlex.quote(str(sessions))}/$$.json && "
            f"exec {shlex.quote(str(bin_dir / 'claude'))} 3600"
        )

        with closing(PeerClient(str(daemon.peer_socket_path), display_name="bg-calls-e2e")) as client:
            client.connect()
            client.handshake()
            require(pc.SURFACE_BACKGROUND_CAPABILITY in client.host_capabilities,
                    f"host omitted {pc.SURFACE_BACKGROUND_CAPABILITY}: {client.host_capabilities}")

            agent = client.ensure_surface(key="bg-agent", cwd=str(work), executable="/bin/sh",
                                          args=["-c", launcher])
            stream = client.ensure_surface(key="bg-stream", cwd=str(work), executable="/bin/sh",
                                           args=["-c", "i=0; while :; do i=$((i+1)); echo tick $i; sleep 0.01; done"])
            agent_hex = agent.surface_id.hex()

            for method, params in ((CLAUDE_BACKGROUND, {}), (BACKGROUND_LOG, {"output_path": str(log)})):
                refused = client.team_call(method, {"surface_id": agent_hex, **params})
                require(not refused.ok and refused.error_code == "not_attached",
                        f"{method} before attach: {refused}")

            client.attach_surface(agent.surface_id)
            client.attach_surface(stream.surface_id)

            # The pane tracker polls every 250 ms; the session appears once
            # it has seen the process.
            deadline = time.time() + 20
            first = {}
            while time.time() < deadline:
                first = answer(client.team_call(CLAUDE_BACKGROUND, {"surface_id": agent_hex}), CLAUDE_BACKGROUND)
                if first.get("session_id"):
                    break
                time.sleep(0.25)
            require(first.get("session_id") == SESSION_ID, f"host never found the session: {first}")
            require(first["lines"] == small, f"first read sent {first['lines']!r}, want only the marker lines")
            require(first["offset"] == transcript.stat().st_size and not first["more"], f"first read: {first}")

            more = marker_lines(2, start=100)
            write_lines(transcript, [filler_lines(1, 40)[0], *more], mode="a")
            nxt = answer(client.team_call(CLAUDE_BACKGROUND, {"surface_id": agent_hex, "session_id": SESSION_ID,
                                                              "offset": first["offset"]}), CLAUDE_BACKGROUND)
            require(nxt["lines"] == more, f"continued read sent {nxt['lines']!r}, want {more!r}")

            other = answer(client.team_call(CLAUDE_BACKGROUND, {"surface_id": agent_hex, "session_id": "other",
                                                                "offset": nxt["offset"]}), CLAUDE_BACKGROUND)
            require(other["lines"] == small + more, "a different session must start the read over")

            # A long transcript: the first read starts inside its tail and
            # pages through it in answers of bounded size.
            tail_markers = marker_lines(6000, start=1000, pad=900)
            write_lines(transcript, filler_lines(20 * 1024, 1024), mode="a")
            markers_start = transcript.stat().st_size
            write_lines(transcript, tail_markers, mode="a")
            size = transcript.stat().st_size
            pages, got, offset, started = 0, [], None, time.time()
            while True:
                params = {"surface_id": agent_hex}
                if offset is not None:
                    params.update(session_id=SESSION_ID, offset=offset)
                page = answer(client.team_call(CLAUDE_BACKGROUND, params, timeout_s=30), CLAUDE_BACKGROUND)
                pages += 1
                require(sum(len(line) for line in page["lines"]) <= MAX_ANSWER_LINE_BYTES,
                        f"page {pages} carried more than {MAX_ANSWER_LINE_BYTES} bytes of lines")
                got.extend(page["lines"])
                offset = page["offset"]
                if not page["more"]:
                    break
                require(pages < 64, "paging did not end")
            require(offset == size, f"paging stopped at {offset}, transcript is {size}")
            require(got[-len(tail_markers):] == tail_markers, "paging lost or reordered the tail's marker lines")
            require(all(json.loads(line).get("type") != "assistant" or "Bash" in line for line in got),
                    "paging sent a line with no job marker")
            receipt["long_transcript"] = {"bytes": size, "pages": pages, "lines": len(got),
                                          "seconds": round(time.time() - started, 3)}

            tail = answer(client.team_call(BACKGROUND_LOG, {"surface_id": agent_hex, "output_path": str(log)}),
                          BACKGROUND_LOG)
            require(tail == {"text": "tick 1\ntick 2\n", "truncated": False}, f"log read: {tail}")
            big = answer(client.team_call(BACKGROUND_LOG, {"surface_id": agent_hex, "output_path": str(big_log)}),
                         BACKGROUND_LOG)
            require(big["truncated"] and big["text"].endswith("line 019999\n") and len(big["text"]) <= 65536,
                    f"large log read: truncated={big.get('truncated')} bytes={len(big.get('text', ''))}")
            for path, why in (("/etc/hosts", "outside the task root"),
                              (str(task_root / "notes.txt"), "not in a tasks directory"),
                              (str(tasks / "escape.output"), "a symlink out of the root"),
                              ("tasks/b1.output", "a relative path")):
                refused = client.team_call(BACKGROUND_LOG, {"surface_id": agent_hex, "output_path": path})
                require(not refused.ok and refused.error_code == "log_unavailable",
                        f"{why} was not refused: {refused}")

            # Burst: both calls pipelined on one connection while the other
            # surface streams. Each transcript read starts at the marker lines,
            # so each answer carries a full page of them.
            heavy = {"surface_id": agent_hex, "session_id": SESSION_ID, "offset": markers_start}
            sent = {}
            for i in range(BURST_EACH):
                sent[client.send_team_call(CLAUDE_BACKGROUND, heavy)] = (CLAUDE_BACKGROUND, time.time())
                sent[client.send_team_call(BACKGROUND_LOG, {"surface_id": agent_hex, "output_path": str(log)})] = (
                    BACKGROUND_LOG, time.time())
            latencies = {CLAUDE_BACKGROUND: [], BACKGROUND_LOG: []}
            answered_bytes = 0
            seen = set()
            last_stream, max_gap = time.time(), 0.0
            stream_frames = 0
            deadline = time.time() + 120
            while len(seen) < len(sent):
                require(time.time() < deadline, f"burst answered {len(seen)} of {len(sent)} calls")
                env = client._recv_envelope(max(0.1, deadline - time.time()))
                kind = env.WhichOneof("payload")
                if kind == "pty_data" and env.pty_data.surface_id == stream.surface_id:
                    now = time.time()
                    max_gap = max(max_gap, now - last_stream)
                    last_stream = now
                    stream_frames += 1
                elif kind == "team_call_response":
                    require(env.correlation_id in sent, f"answer for a call never sent: {env.correlation_id}")
                    require(env.correlation_id not in seen, f"two answers for call {env.correlation_id}")
                    seen.add(env.correlation_id)
                    method, at = sent[env.correlation_id]
                    got_answer = answer(env.team_call_response, method)
                    if method == CLAUDE_BACKGROUND:
                        require(got_answer.get("session_id") == SESSION_ID
                                and got_answer["lines"][0] == tail_markers[0] and got_answer["more"],
                                f"burst read did not start at the marker lines: {str(got_answer)[:200]}")
                    else:
                        require(got_answer["text"] == "tick 1\ntick 2\n", f"burst log read: {got_answer}")
                    answered_bytes += len(env.team_call_response.result_json)
                    latencies[method].append(time.time() - at)
            burst_seconds = time.time() - min(at for _, at in sent.values())
            max_gap = max(max_gap, time.time() - last_stream)
            client._read_until(
                lambda e: e.WhichOneof("payload") == "pty_data" and e.pty_data.surface_id == stream.surface_id,
                STREAM_RESUME_S,
            )

            def stats(values: list[float]) -> dict:
                ordered = sorted(values)
                return {"n": len(ordered), "p50_ms": round(statistics.median(ordered) * 1000, 1),
                        "p95_ms": round(ordered[int(len(ordered) * 0.95) - 1] * 1000, 1),
                        "max_ms": round(ordered[-1] * 1000, 1)}

            receipt["burst"] = {method: stats(values) for method, values in latencies.items()}
            receipt["burst"]["answered_mb"] = round(answered_bytes / (1 << 20), 1)
            receipt["burst"]["seconds"] = round(burst_seconds, 3)
            receipt["burst"]["stream_frames"] = stream_frames
            receipt["burst"]["stream_max_gap_ms"] = round(max_gap * 1000, 1)
            client.ping(9)

        print("PERF " + json.dumps(receipt, sort_keys=True))
        out = os.environ.get("TERMMESH_E2E_BG_RECEIPT")
        if out:
            Path(out).write_text(json.dumps(receipt, indent=2, sort_keys=True))
    finally:
        daemon.cleanup()
        shutil.rmtree(task_root, ignore_errors=True)
        shutil.rmtree(fixture, ignore_errors=True)

    print("PASS: surface.claude_background and surface.background_log answer correctly and in full under a pipelined burst")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
