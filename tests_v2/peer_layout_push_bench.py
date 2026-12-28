#!/usr/bin/env python3
"""Layout-push lag and echo latency per connection of an isolated term-meshd.

One pane (or --spinners N) retitles itself, so the daemon keeps pushing
layouts. The bench reports how late the last connection gets each push, the
echo latency on that connection and on one other, and the daemon's own
section timings. A before/after comparison runs it once per binary:

    python3 tests_v2/peer_layout_push_bench.py <term-meshd> <label> <git dir>

Run it on a test Mac (mac-sub2), not on the development Mac, with nothing
else busy there. It starts its own daemon with its own HOME and sockets and
touches no other. It needs `protobuf`, not the app.
"""
import argparse
import collections
import json
import re
import selectors
import socket
import struct
import subprocess
import threading
import time

from peer_client import PeerClient, TermMeshDaemon
import peer_pb2 as pb



def parse_args():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("binary")
    parser.add_argument("label")
    parser.add_argument("repo", help="git directory every shell changes into")
    parser.add_argument("--seconds", type=float, default=12.0, help="length of each of the two phases")
    parser.add_argument("--workspaces", type=int, default=26)
    parser.add_argument("--surfaces", type=int, default=57)
    parser.add_argument("--clients", type=int, default=22)
    parser.add_argument("--spinners", type=int, default=1, help="retitling panes, each in its own workspace")
    parser.add_argument("--status-interval", type=float, default=0.0,
                        help="call daemon.status this often, as the app does every 3 s (0 = never)")
    return parser.parse_args()


def pct(values, q):
    values = sorted(values)
    return values[min(len(values) - 1, int(len(values) * q))] if values else float("nan")


def surface_ids(layout, out):
    kind = layout.WhichOneof("node")
    if kind == "pane":
        out.extend(bytes(t.surface_id) for t in layout.pane.tabs)
    elif kind == "split":
        surface_ids(layout.split.first, out)
        surface_ids(layout.split.second, out)


def workspaces(client):
    seq = client._send(list_workspaces=pb.ListWorkspaces())
    env = client._read_until(
        lambda e: e.correlation_id == seq and e.WhichOneof("payload") == "workspace_list", 30)
    result = []
    for ws in env.workspace_list.workspaces:
        ids = []
        if ws.HasField("layout"):
            surface_ids(ws.layout, ids)
        result.append((bytes(ws.workspace_id), ids))
    return result


def keys(client, sid, data):
    client._send(input=pb.Input(surface_id=sid, keys=data))


def cpu_seconds(pid):
    text = subprocess.check_output(["ps", "-o", "time=", "-p", str(pid)], text=True).strip()
    total = 0.0
    for part in text.split(":"):
        total = total * 60 + float(part)
    return total


def poll_status(path, interval, stop, took):
    while not stop.wait(interval):
        began = time.perf_counter()
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(10)
            sock.connect(str(path))
            sock.sendall(b'{"id":1,"method":"daemon.status","params":{}}\n')
            data = b""
            while not data.endswith(b"\n"):
                chunk = sock.recv(65536)
                if not chunk:
                    break
                data += chunk
        assert b"live_surfaces" in data, data[:200]
        took.append((time.perf_counter() - began) * 1000)


def section_totals(log):
    """Per label, the windows that closed and the warnings in this log."""
    out = {}
    for label, count, total, longest, over in re.findall(
            r"peer section timing: label=(\w+) window_s=\d+ count=(\d+) "
            r"total_ms=([\d.]+) max_ms=([\d.]+) over=(\d+)", log):
        row = out.setdefault(label, {"count": 0, "total_ms": 0.0, "max_ms": 0.0, "over": 0, "warnings": 0})
        row["count"] += int(count)
        row["total_ms"] = round(row["total_ms"] + float(total), 2)
        row["max_ms"] = max(row["max_ms"], float(longest))
        row["over"] += int(over)
    for label in re.findall(r"peer slow section: label=(\w+)", log):
        out.setdefault(label, {"warnings": 0})["warnings"] += 1
    return out


class Loop:
    """One thread reads every connection, so arrival times share a clock."""

    def __init__(self, clients):
        self.sel = selectors.DefaultSelector()
        self.buf = {}
        self.clients = clients
        for i, c in enumerate(clients):
            self.buf[i] = c._recv_buf
            self.sel.register(c._sock, selectors.EVENT_READ, i)

    def poll(self, timeout, on_event):
        for key, _ in self.sel.select(max(0.0, timeout)):
            i = key.data
            key.fileobj.settimeout(None)
            chunk = key.fileobj.recv(1 << 20)
            now = time.perf_counter()
            if not chunk:
                raise SystemExit(f"connection {i} closed")
            data = self.buf[i] + chunk
            at = 0
            while len(data) - at >= 4:
                (n,) = struct.unpack_from("<I", data, at)
                if len(data) - at - 4 < n:
                    break
                env = pb.Envelope()
                env.ParseFromString(data[at + 4:at + 4 + n])
                at += 4 + n
                on_event(i, env, now)
            self.buf[i] = data[at:]


def main():
    args = parse_args()
    with TermMeshDaemon(args.binary, extra_env={"SHELL": "/bin/sh"}) as daemon:
        control = PeerClient(str(daemon.peer_socket_path))
        control.connect()
        control.handshake()
        while len(workspaces(control)) < args.workspaces:
            control.create_workspace("bench")
        rows = workspaces(control)
        for _ in range(3):
            total = sum(len(ids) for _, ids in rows)
            for n in range(max(0, args.surfaces - total)):
                ws_id, ids = rows[n % len(rows)]
                control._send(workspace_control=pb.WorkspaceControl(
                    new_tab=pb.NewTabRequest(workspace_id=ws_id, pane_id=ids[0] if ids else b"")))
                time.sleep(0.02)
            time.sleep(1.0)
            rows = workspaces(control)
        all_ids = [sid for _, ids in rows for sid in ids]
        spinners = [ids[0] for _, ids in rows if ids][:args.spinners]
        targets = [sid for sid in all_ids if sid not in spinners][:args.clients]

        clients = []
        for sid in targets:
            c = PeerClient(str(daemon.peer_socket_path),
                           capabilities=["workspace.list.subscribe.v1"] + control.capabilities)
            c.connect()
            c.handshake()
            c.attach_surface(sid)
            clients.append(c)
        setup = PeerClient(str(daemon.peer_socket_path))
        setup.connect()
        setup.handshake()
        # Every shell sits in a git directory, as the shells of a real host do.
        for sid in all_ids:
            setup.attach_surface(sid)
            if sid in spinners:
                keys(setup, sid, (f"cd '{args.repo}'; i=0; while :; do i=$((i+1)); "
                                  "printf '\\033]0;spin %s\\007' $i; sleep 0.1; done\n").encode())
            elif sid in targets:
                keys(setup, sid, f"cd '{args.repo}'; stty -icanon; exec cat >/dev/null\n".encode())
            else:
                keys(setup, sid, f"cd '{args.repo}'\n".encode())
        time.sleep(3.0)
        setup.close()
        control.close()
        # One viewer reads the roster, as the app does.
        clients[0]._send(subscribe_workspace_list=pb.SubscribeWorkspaceList())
        loop = Loop(clients)

        pushes = [[] for _ in clients]
        rosters = []

        def passive(i, env, now):
            if env.WhichOneof("payload") == "workspace_update":
                pushes[i].append(now)
            elif i == 0 and env.WhichOneof("payload") == "workspace_list_changed":
                rosters.append(now)

        end = time.perf_counter() + 3
        while time.perf_counter() < end:
            loop.poll(0.1, lambda *a: None)
        log_start = daemon.log_path.stat().st_size
        stop, status_ms = threading.Event(), []
        if args.status_interval > 0:
            threading.Thread(target=poll_status, daemon=True,
                             args=(daemon.daemon_socket_path, args.status_interval, stop, status_ms)).start()
        cpu0, wall0 = cpu_seconds(daemon.proc.pid), time.perf_counter()
        end = wall0 + args.seconds
        while time.perf_counter() < end:
            loop.poll(0.1, passive)
        cpu = (cpu_seconds(daemon.proc.pid) - cpu0) / (time.perf_counter() - wall0) * 100

        events = sorted((t, i) for i, ts in enumerate(pushes) for t in ts)
        groups, cur = [], []
        for t, i in events:
            # A push reaches each client once: a repeated client starts the next.
            if cur and (i in {c for _, c in cur} or t - cur[0][0] > 0.9):
                groups.append(cur)
                cur = []
            cur.append((t, i))
        groups = [g for g in groups if len(g) >= len(clients) - 1]
        lags = [(g[-1][0] - g[0][0]) * 1000 for g in groups]
        lasts = collections.Counter(g[-1][1] for g in groups)
        victim = lasts.most_common(1)[0][0] if lasts else 1
        other = next(i for i in range(1, len(clients)) if i != victim)

        # Type on the connection served last and on one other, every 82 ms.
        echo = {victim: [], other: []}
        sent = {victim: collections.deque(), other: collections.deque()}

        def typing(i, env, now):
            if env.WhichOneof("payload") == "pty_data" and i in sent:
                for _ in range(len(env.pty_data.payload)):
                    if sent[i]:
                        echo[i].append((now - sent[i].popleft()) * 1000)

        end = time.perf_counter() + args.seconds
        following = time.perf_counter()
        while time.perf_counter() < end:
            now = time.perf_counter()
            if now >= following:
                for i in (victim, other):
                    sent[i].append(time.perf_counter())
                    keys(clients[i], targets[i], b"x")
                following += 0.082
            loop.poll(min(0.02, following - time.perf_counter()), typing)

        stop.set()
        with open(daemon.log_path, errors="replace") as log:
            log.seek(log_start)
            sections = section_totals(log.read())

        def summary(values):
            return {"n": len(values), "p50": round(pct(values, .5), 2), "p99": round(pct(values, .99), 2),
                    "max": round(max(values, default=float("nan")), 2),
                    "over_100ms": sum(v > 100 for v in values)}

        print(json.dumps({
            "label": args.label, "workspaces": len(rows), "surfaces": len(all_ids), "clients": len(clients),
            "daemon_cpu_pct": round(cpu, 1), "pushes": len(groups),
            "rosters": len(rosters), "rosters_per_s": round(len(rosters) / args.seconds, 2),
            "last_client_lag_ms": {"p50": round(pct(lags, .5), 2), "p90": round(pct(lags, .9), 2),
                                   "max": round(max(lags, default=float("nan")), 2)},
            "last_client_counts": lasts.most_common(3),
            "echo_last_client_ms": summary(echo[victim]), "echo_other_client_ms": summary(echo[other]),
            "daemon_status_ms": summary(status_ms) if status_ms else None, "sections": sections,
        }), flush=True)
        for c in clients:
            c.close()


if __name__ == "__main__":
    main()
