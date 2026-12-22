#!/usr/bin/env python3
"""term-mesh v2 Python Client

A client library for programmatically controlling term-mesh via the Unix socket.

This client speaks the v2 JSON line protocol (one JSON request/response per line).
It intentionally mirrors the existing v1 Python client's convenience API so the
existing test suite can be ported with minimal churn.

Protocol:
  Request:  {"id": 1, "method": "surface.list", "params": {..}}
  Response: {"id": 1, "ok": true, "result": {...}}

Notes:
- v2 uses stable UUID handles for workspaces/panes/surfaces.
- For test convenience, this client accepts integer indexes for many methods and
  resolves them to IDs using list calls.
"""

import base64
import errno
import json
import os
import select
import socket
import time
import uuid
from pathlib import Path
from typing import Any, Callable, Dict, List, Literal, Optional, Tuple, TypedDict, Union


class ProjectLayout(TypedDict):
    version: int
    projectID: str
    root: Dict[str, Any]
    focusedSurfaceID: Optional[str]


# Matches the runner's launch: tests match English UI text, and the app
# otherwise follows the test Mac's system language.
E2E_APP_LANGUAGE_ARGS = ("-AppleLanguages", "(en)")


class termmeshError(Exception):
    """Exception raised for term-mesh errors.

    `code` carries the protocol's own error code when the failure came back
    over the socket, so callers can branch on it instead of matching prose
    that is free to change. `data` is the error's structured payload, when the
    server sent one.
    """

    def __init__(
        self, message: str, code: Optional[str] = None, data: Optional[Any] = None
    ) -> None:
        super().__init__(message)
        self.code = code
        self.data = data


def _default_socket_path() -> str:
    # Backwards/forward compatibility: some scripts export CMUX_SOCKET,
    # while the client historically used CMUX_SOCKET_PATH.
    override = (os.environ.get("TERMMESH_SOCKET_PATH") or os.environ.get("CMUX_SOCKET_PATH")
                or os.environ.get("TERMMESH_SOCKET") or os.environ.get("CMUX_SOCKET"))
    if override:
        return override
    candidates = ["/tmp/term-mesh-debug.sock", "/tmp/term-mesh.sock"]
    for path in candidates:
        if os.path.exists(path):
            return path
    return candidates[0]


def _looks_like_uuid(s: str) -> bool:
    try:
        uuid.UUID(s)
        return True
    except Exception:
        return False


def _looks_like_ref(s: str, kind: Optional[str] = None) -> bool:
    parts = s.split(":", 1)
    if len(parts) != 2:
        return False
    ref_kind, ordinal = parts[0].strip().lower(), parts[1].strip()
    if kind is not None and ref_kind != kind:
        return False
    if ref_kind not in {"window", "workspace", "pane", "surface"}:
        return False
    return ordinal.isdigit()


def _unescape_backslash_controls(s: str) -> str:
    """Interpret \n/\r/\t/\\ sequences in a string.

    v2 can carry raw newlines via JSON, but a lot of existing callsites use
    backslash escapes (because v1 was line-oriented). This keeps the API
    ergonomic for tests and scripts.
    """

    out: List[str] = []
    i = 0
    while i < len(s):
        ch = s[i]
        if ch != "\\" or i + 1 >= len(s):
            out.append(ch)
            i += 1
            continue

        nxt = s[i + 1]
        if nxt == "n":
            out.append("\n")
            i += 2
        elif nxt == "r":
            out.append("\r")
            i += 2
        elif nxt == "t":
            out.append("\t")
            i += 2
        elif nxt == "\\":
            out.append("\\")
            i += 2
        else:
            # Preserve unknown escapes literally.
            out.append(ch)
            i += 1
    return "".join(out)


class termmesh:
    """Client for controlling term-mesh via the v2 JSON Unix socket."""

    DEFAULT_SOCKET_PATH = _default_socket_path()

    # How long a surface read or input waits for a terminal that answers
    # `unavailable` with `retryable: true` (Ghostty has not mounted it yet,
    # or its relay helper is still starting).
    MOUNTING_WAIT_S = 15.0

    def __init__(self, socket_path: str = None):
        self.socket_path = socket_path or self.DEFAULT_SOCKET_PATH
        self._socket: Optional[socket.socket] = None
        self._recv_buffer: str = ""
        self._next_id: int = 1

    # ---------------------------------------------------------------------
    # Connection
    # ---------------------------------------------------------------------

    def connect(self) -> None:
        if self._socket is not None:
            return

        start = time.time()
        while not os.path.exists(self.socket_path):
            if time.time() - start >= 10.0:
                raise termmeshError(
                    f"Socket not found at {self.socket_path}. Is term-mesh running?"
                )
            time.sleep(0.1)

        last_error: Optional[socket.error] = None
        while True:
            self._socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                self._socket.connect(self.socket_path)
                self._socket.settimeout(10.0)
                return
            except socket.error as e:
                last_error = e
                try:
                    self._socket.close()
                except Exception:
                    pass
                self._socket = None
                if e.errno in (errno.ECONNREFUSED, errno.ENOENT) and time.time() - start < 10.0:
                    time.sleep(0.1)
                    continue
                raise termmeshError(f"Failed to connect: {e}")

    def close(self) -> None:
        if self._socket is not None:
            try:
                self._socket.close()
            finally:
                self._socket = None

    def relaunch(
        self,
        *,
        settle_s: float = 1.5,
        timeout_s: float = 60.0,
        while_stopped: Optional[Callable[[], None]] = None,
    ) -> None:
        """Quit the app and start it again, keeping the state it saved.

        Some defects are only visible across a restart — a workspace losing the
        identity every UUID-keyed sidecar is filed under, for one — and the
        runner relaunches only *between* test files. This gives one test its own
        restart boundary.

        Quits through AppleScript rather than a signal: `applicationWillTerminate`
        is where the session is written, and `pkill`'s SIGTERM does not run it,
        so a signal-killed app restores whatever the debounced periodic save
        happened to catch. Requires `TERMMESH_APP_BIN`,
        `TERMMESH_E2E_APP_PID_FILE` and `TERMMESH_E2E_STATE_DIR` from the
        runner — without the state dir the app would be saving over the
        developer's real session.

        `while_stopped` runs after the app has quit and before it starts again,
        for a test that changes what the saved session points at.
        """
        import subprocess

        app_bin = os.environ.get("TERMMESH_APP_BIN")
        if not app_bin:
            raise termmeshError(
                "relaunch needs TERMMESH_APP_BIN; run through scripts/run-tests-v2.sh"
            )
        pid_file = os.environ.get("TERMMESH_E2E_APP_PID_FILE")
        if not pid_file:
            raise termmeshError(
                "relaunch needs TERMMESH_E2E_APP_PID_FILE to quit this run's app; "
                "run through scripts/run-tests-v2.sh"
            )
        if not os.environ.get("TERMMESH_E2E_STATE_DIR"):
            raise termmeshError(
                "relaunch needs TERMMESH_E2E_STATE_DIR so the app does not save "
                "over the real session; run through scripts/run-tests-v2.sh"
            )

        # Wait for the session to actually be on disk before quitting. The save
        # is debounced and its write runs on a background queue, so quitting on a
        # timer races it — and a relaunch that restores a pre-mutation session
        # asserts nothing while looking like it did.
        session_file = os.path.join(os.environ["TERMMESH_E2E_STATE_DIR"], "session.json")
        written_at: Optional[float] = None
        quiet_since: Optional[float] = None
        deadline = time.time() + settle_s + 15.0
        while time.time() < deadline:
            try:
                stamp = os.path.getmtime(session_file)
            except OSError:
                stamp = None
            if stamp is not None and stamp == written_at:
                quiet_since = quiet_since or time.time()
                if time.time() - quiet_since >= 0.75:
                    break
            else:
                written_at, quiet_since = stamp, None
            time.sleep(0.1)
        else:
            raise termmeshError(
                f"no session save settled in {session_file} before the relaunch"
            )
        self.close()

        # Quit and wait by PID, never by name: every tagged Debug app on a test
        # Mac is named "term-mesh DEV", so `quit app` could quit another
        # session's app and `pgrep -x` kept seeing them after this one exited.
        # NSRunningApplication.terminate sends the quit Apple Event, so
        # applicationWillTerminate still runs.
        app_pid = int(Path(pid_file).read_text().strip())
        quit_script = (
            'ObjC.import("AppKit"); '
            f"var app = $.NSRunningApplication.runningApplicationWithProcessIdentifier({app_pid}); "
            'app.isNil() ? "gone" : (app.terminate ? "quit" : "refused")'
        )
        subprocess.run(
            ["osascript", "-l", "JavaScript", "-e", quit_script],
            capture_output=True, timeout=60,
        )
        # An app this method relaunched is this process's child and stays a
        # zombie after it exits until it is reaped; kill(pid, 0) still finds a
        # zombie, so read the state and count Z as gone.
        deadline = time.time() + 30.0
        while time.time() < deadline:
            stat = subprocess.run(
                ["ps", "-o", "stat=", "-p", str(app_pid)],
                capture_output=True, text=True,
            ).stdout.strip()
            if not stat or stat.startswith("Z"):
                break
            time.sleep(0.25)
        else:
            raise termmeshError(f"term-mesh DEV (pid {app_pid}) did not quit")
        # Start the app again even if the callback fails, so a failed test does
        # not leave the next one without an app; its error is raised after.
        stopped_error: Optional[BaseException] = None
        if while_stopped is not None:
            try:
                while_stopped()
            except BaseException as exc:
                stopped_error = exc

        relaunched = subprocess.Popen(
            [app_bin, *E2E_APP_LANGUAGE_ARGS], env=dict(os.environ),
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        Path(pid_file).write_text(f"{relaunched.pid}\n")

        deadline = time.time() + timeout_s
        last: Optional[Exception] = None
        while time.time() < deadline:
            try:
                self.connect()
                self.current_workspace()
            except Exception as e:  # socket not up yet, or no workspace yet
                last = e
                self.close()
                time.sleep(0.25)
                continue
            if stopped_error is not None:
                raise stopped_error
            return
        raise termmeshError(
            f"term-mesh DEV (pid {relaunched.pid}) did not come back: {last}"
        ) from stopped_error

    def __enter__(self):
        self.connect()
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        self.close()
        return False

    # ---------------------------------------------------------------------
    # Low-level protocol
    # ---------------------------------------------------------------------

    def _recv_line(self, timeout_s: float = 20.0) -> str:
        if self._socket is None:
            raise termmeshError("Not connected")

        if "\n" in self._recv_buffer:
            line, rest = self._recv_buffer.split("\n", 1)
            self._recv_buffer = rest
            return line

        deadline = time.time() + timeout_s
        while time.time() < deadline:
            remaining = max(0.0, deadline - time.time())
            ready, _, _ = select.select([self._socket], [], [], min(0.2, remaining))
            if not ready:
                continue

            chunk = self._socket.recv(8192)
            if not chunk:
                raise termmeshError("Socket closed")
            self._recv_buffer += chunk.decode("utf-8", errors="replace")

            if "\n" in self._recv_buffer:
                line, rest = self._recv_buffer.split("\n", 1)
                self._recv_buffer = rest
                return line

        raise termmeshError("Timed out waiting for response")

    def _call(self, method: str, params: Optional[Dict[str, Any]] = None, timeout_s: float = 20.0) -> Any:
        if self._socket is None:
            raise termmeshError("Not connected")

        req_id = self._next_id
        self._next_id += 1

        payload = {
            "id": req_id,
            "method": method,
            "params": params or {},
        }
        line = json.dumps(payload, separators=(",", ":")) + "\n"
        self._socket.sendall(line.encode("utf-8"))

        resp_line = self._recv_line(timeout_s=timeout_s)
        try:
            resp = json.loads(resp_line)
        except json.JSONDecodeError as e:
            raise termmeshError(f"Invalid JSON response: {e}: {resp_line[:200]}")

        if not isinstance(resp, dict):
            raise termmeshError(f"Invalid response type: {type(resp).__name__}")

        if resp.get("id") != req_id:
            raise termmeshError(f"Mismatched response id: expected {req_id}, got {resp.get('id')}")

        if resp.get("ok") is True:
            return resp.get("result")

        err = resp.get("error") or {}
        code = err.get("code") or "error"
        msg = err.get("message") or "Unknown error"
        data = err.get("data")
        if data is not None:
            raise termmeshError(f"{code}: {msg} ({data})", code=code, data=data)
        raise termmeshError(f"{code}: {msg}", code=code)

    @staticmethod
    def _is_mounting(exc: termmeshError) -> bool:
        return (
            exc.code == "unavailable"
            and isinstance(exc.data, dict)
            and exc.data.get("retryable") is True
        )

    def _call_surface(
        self, method: str, params: Dict[str, Any], wait_s: Optional[float] = None
    ) -> Any:
        """`_call` for a command that reads or writes one terminal surface.

        A new surface answers `unavailable` with `retryable: true` until
        Ghostty mounts it, and a test that read or typed into it on the spot
        failed on that not-ready state. Retry only that error, and only within
        `wait_s` (default `MOUNTING_WAIT_S`); no call starts after it. Every
        other error and the last mounting error propagate unchanged.

        A call without `surface_id` targets the focused surface. Its retries
        name the surface that answered, so a focus change while it mounts
        cannot send the input to another terminal.
        """
        interval = 0.1
        deadline = time.time() + (self.MOUNTING_WAIT_S if wait_s is None else max(0.0, wait_s))
        while True:
            try:
                return self._call(method, params)
            except termmeshError as exc:
                if not self._is_mounting(exc) or time.time() + interval >= deadline:
                    raise
                if "surface_id" not in params and exc.data.get("surface_id"):
                    params = dict(params, surface_id=exc.data["surface_id"])
                last = exc
            time.sleep(interval)
            # A sleep can overrun; never start a call past the deadline.
            if time.time() >= deadline:
                raise last

    # ---------------------------------------------------------------------
    # ID resolution helpers (index -> id)
    # ---------------------------------------------------------------------

    def _resolve_workspace_id(self, workspace: Union[str, int, None]) -> Optional[str]:
        if workspace is None:
            res = self._call("workspace.current")
            wsid = (res or {}).get("workspace_id")
            if not wsid:
                raise termmeshError("No workspace selected")
            return str(wsid)

        if isinstance(workspace, int):
            items = (self._call("workspace.list") or {}).get("workspaces") or []
            for row in items:
                if int(row.get("index", -1)) == workspace:
                    return str(row.get("id"))
            raise termmeshError(f"Workspace index not found: {workspace}")

        s = str(workspace).strip()
        if not s:
            return None
        if s.isdigit():
            return self._resolve_workspace_id(int(s))
        if _looks_like_ref(s, "workspace"):
            return s
        if not _looks_like_uuid(s):
            raise termmeshError(f"Invalid workspace id: {s}")
        return s

    def _resolve_surface_id(self, surface: Union[str, int, None], workspace_id: Optional[str] = None) -> Optional[str]:
        if surface is None:
            # Try fast-path via identify.
            ident = self._call("system.identify")
            focused = (ident or {}).get("focused") or {}
            sid = focused.get("surface_id") if isinstance(focused, dict) else None
            return None if sid in (None, "", {}) else str(sid)

        if isinstance(surface, int):
            params: Dict[str, Any] = {}
            if workspace_id:
                params["workspace_id"] = workspace_id
            items = (self._call("surface.list", params) or {}).get("surfaces") or []
            for row in items:
                if int(row.get("index", -1)) == surface:
                    return str(row.get("id"))
            raise termmeshError(f"Surface index not found: {surface}")

        s = str(surface).strip()
        if not s:
            return None
        if s.isdigit():
            return self._resolve_surface_id(int(s), workspace_id=workspace_id)
        if _looks_like_ref(s, "surface"):
            return s
        if not _looks_like_uuid(s):
            raise termmeshError(f"Invalid surface id: {s}")
        return s

    def _resolve_pane_id(self, pane: Union[str, int, None], workspace_id: Optional[str] = None) -> Optional[str]:
        if pane is None:
            ident = self._call("system.identify")
            focused = (ident or {}).get("focused") or {}
            pid = focused.get("pane_id") if isinstance(focused, dict) else None
            return None if pid in (None, "", {}) else str(pid)

        if isinstance(pane, int):
            params: Dict[str, Any] = {}
            if workspace_id:
                params["workspace_id"] = workspace_id
            items = (self._call("pane.list", params) or {}).get("panes") or []
            for row in items:
                if int(row.get("index", -1)) == pane:
                    return str(row.get("id"))
            raise termmeshError(f"Pane index not found: {pane}")

        s = str(pane).strip()
        if not s:
            return None
        if s.isdigit():
            return self._resolve_pane_id(int(s), workspace_id=workspace_id)
        if _looks_like_ref(s, "pane"):
            return s
        if not _looks_like_uuid(s):
            raise termmeshError(f"Invalid pane id: {s}")
        return s

    # ---------------------------------------------------------------------
    # System
    # ---------------------------------------------------------------------

    def ping(self) -> bool:
        res = self._call("system.ping")
        return bool((res or {}).get("pong"))

    def capabilities(self) -> dict:
        return dict(self._call("system.capabilities") or {})

    def identify(self, caller: Optional[dict] = None) -> dict:
        params: Dict[str, Any] = {}
        if caller is not None:
            params["caller"] = caller
        return dict(self._call("system.identify", params) or {})

    # ---------------------------------------------------------------------
    # Windows
    # ---------------------------------------------------------------------

    def list_windows(self) -> List[dict]:
        res = self._call("window.list") or {}
        return list(res.get("windows") or [])

    def current_window(self) -> str:
        res = self._call("window.current") or {}
        wid = res.get("window_id")
        if not wid:
            raise termmeshError(f"window.current returned no window_id: {res}")
        return str(wid)

    def new_window(self) -> str:
        res = self._call("window.create") or {}
        wid = res.get("window_id")
        if not wid:
            raise termmeshError(f"window.create returned no window_id: {res}")
        return str(wid)

    def focus_window(self, window_id: str) -> None:
        self._call("window.focus", {"window_id": str(window_id)})

    def close_window(self, window_id: str) -> None:
        self._call("window.close", {"window_id": str(window_id)})

    def request_sheet(self, window_id: str, kind: str) -> dict:
        return dict(self._call("debug.sheet.request", {
            "window_id": str(window_id),
            "kind": str(kind),
        }) or {})

    def sheet_state(self, window_id: str) -> dict:
        return dict(self._call("debug.sheet.state", {
            "window_id": str(window_id),
        }) or {})

    def dismiss_sheet(self, window_id: str) -> None:
        self._call("debug.sheet.dismiss", {"window_id": str(window_id)})

    # ---------------------------------------------------------------------
    # Workspaces
    # ---------------------------------------------------------------------

    def list_workspaces(self, window_id: Optional[str] = None) -> List[Tuple[int, str, str, bool]]:
        params: Dict[str, Any] = {}
        if window_id is not None:
            params["window_id"] = str(window_id)
        res = self._call("workspace.list", params) or {}
        out: List[Tuple[int, str, str, bool]] = []
        for row in res.get("workspaces") or []:
            out.append((
                int(row.get("index", 0)),
                str(row.get("id")),
                str(row.get("title", "")),
                bool(row.get("selected", False)),
            ))
        return out

    def new_workspace(self, window_id: Optional[str] = None, select: bool = True) -> str:
        params: Dict[str, Any] = {}
        if window_id is not None:
            params["window_id"] = str(window_id)
        res = self._call("workspace.create", params) or {}
        wsid = res.get("workspace_id")
        if not wsid:
            raise termmeshError(f"workspace.create returned no workspace_id: {res}")
        wsid = str(wsid)
        if select:
            select_params: Dict[str, Any] = {"workspace_id": wsid}
            if window_id is not None:
                select_params["window_id"] = str(window_id)
            self._call("workspace.select", select_params)
        return wsid

    def select_workspace(self, workspace: Union[str, int]) -> None:
        wsid = self._resolve_workspace_id(workspace)
        self._call("workspace.select", {"workspace_id": wsid})

    def rename_workspace(
        self,
        title: str,
        workspace: Union[str, int, None] = None,
        source: Optional[str] = None,
    ) -> dict:
        renamed = str(title).strip()
        if not renamed:
            raise termmeshError("rename_workspace requires a non-empty title")
        wsid = self._resolve_workspace_id(workspace)
        params: Dict[str, Any] = {"title": renamed}
        if wsid:
            params["workspace_id"] = wsid
        if source:
            params["source"] = source
        return self._call("workspace.rename", params) or {}

    def clear_agent_workspace_name(self, workspace: Union[str, int, None] = None) -> dict:
        wsid = self._resolve_workspace_id(workspace)
        params: Dict[str, Any] = {"source": "agent", "clear": True}
        if wsid:
            params["workspace_id"] = wsid
        return self._call("workspace.rename", params) or {}

    def current_workspace(self) -> str:
        wsid = self._resolve_workspace_id(None)
        if not wsid:
            raise termmeshError("No current workspace")
        return wsid

    def next_workspace(self) -> str:
        res = self._call("workspace.next") or {}
        wsid = res.get("workspace_id")
        if not wsid:
            raise termmeshError(f"workspace.next returned no workspace_id: {res}")
        return str(wsid)

    def previous_workspace(self) -> str:
        res = self._call("workspace.previous") or {}
        wsid = res.get("workspace_id")
        if not wsid:
            raise termmeshError(f"workspace.previous returned no workspace_id: {res}")
        return str(wsid)

    def last_workspace(self) -> str:
        res = self._call("workspace.last") or {}
        wsid = res.get("workspace_id")
        if not wsid:
            raise termmeshError(f"workspace.last returned no workspace_id: {res}")
        return str(wsid)

    def move_workspace_to_window(self, workspace: Union[str, int], window_id: str, focus: bool = True) -> None:
        wsid = self._resolve_workspace_id(workspace)
        self._call(
            "workspace.move_to_window",
            {"workspace_id": wsid, "window_id": str(window_id), "focus": bool(focus)},
        )

    def reorder_workspace(
        self,
        workspace: Union[str, int],
        *,
        index: Optional[int] = None,
        before_workspace: Union[str, int, None] = None,
        after_workspace: Union[str, int, None] = None,
        window_id: Optional[str] = None,
    ) -> None:
        wsid = self._resolve_workspace_id(workspace)
        params: Dict[str, Any] = {"workspace_id": wsid}

        targets = 0
        if index is not None:
            params["index"] = int(index)
            targets += 1
        if before_workspace is not None:
            params["before_workspace_id"] = self._resolve_workspace_id(before_workspace)
            targets += 1
        if after_workspace is not None:
            params["after_workspace_id"] = self._resolve_workspace_id(after_workspace)
            targets += 1
        if targets != 1:
            raise termmeshError("reorder_workspace requires exactly one target: index|before_workspace|after_workspace")

        if window_id is not None:
            params["window_id"] = str(window_id)

        self._call("workspace.reorder", params)

    def close_workspace(self, workspace_id: str) -> None:
        wsid = self._resolve_workspace_id(workspace_id)
        self._call("workspace.close", {"workspace_id": wsid})

    # Backwards-compatible aliases
    def list_tabs(self) -> List[Tuple[int, str, str, bool]]:
        return self.list_workspaces()

    def new_tab(self) -> str:
        return self.new_workspace()

    def close_tab(self, workspace_id: str) -> None:
        return self.close_workspace(workspace_id)

    def select_tab(self, workspace: Union[str, int]) -> None:
        return self.select_workspace(workspace)

    def current_tab(self) -> str:
        return self.current_workspace()

    # ---------------------------------------------------------------------
    # Surfaces / panes
    # ---------------------------------------------------------------------

    def list_surfaces(self, workspace: Union[str, int, None] = None) -> List[Tuple[int, str, bool]]:
        params: Dict[str, Any] = {}
        if workspace is not None:
            wsid = self._resolve_workspace_id(workspace)
            params["workspace_id"] = wsid
        res = self._call("surface.list", params) or {}
        out: List[Tuple[int, str, bool]] = []
        for row in res.get("surfaces") or []:
            out.append((
                int(row.get("index", 0)),
                str(row.get("id")),
                bool(row.get("focused", False)),
            ))
        return out

    def focus_surface(self, surface: Union[str, int]) -> None:
        sid = self._resolve_surface_id(surface)
        if not sid:
            raise termmeshError(f"Invalid surface: {surface!r}")
        self._call("surface.focus", {"surface_id": sid})

    def focus_surface_by_panel(self, surface_id: str) -> None:
        # In v2, surface_id is the panel UUID.
        self.focus_surface(surface_id)

    def new_split(self, direction: str) -> str:
        res = self._call("surface.split", {"direction": direction}) or {}
        sid = res.get("surface_id")
        if not sid:
            raise termmeshError(f"surface.split returned no surface_id: {res}")
        return str(sid)

    def drag_surface_to_split(self, surface: Union[str, int], direction: str) -> None:
        sid = self._resolve_surface_id(surface)
        if not sid:
            raise termmeshError(f"Invalid surface: {surface!r}")
        self._call("surface.drag_to_split", {"surface_id": sid, "direction": direction})

    def new_pane(self, direction: str = "right", panel_type: str = "terminal", url: str = None) -> str:
        params: Dict[str, Any] = {"direction": direction, "type": panel_type}
        if url:
            params["url"] = url
        res = self._call("pane.create", params) or {}
        sid = res.get("surface_id")
        if not sid:
            raise termmeshError(f"pane.create returned no surface_id: {res}")
        pane_id = res.get("pane_id")
        if pane_id:
            self._call("pane.focus", {"pane_id": str(pane_id)})
        return str(sid)

    def new_surface(self, pane: Union[str, int, None] = None, panel_type: str = "terminal", url: str = None) -> str:
        params: Dict[str, Any] = {"type": panel_type}
        if pane is not None:
            pid = self._resolve_pane_id(pane)
            if not pid:
                raise termmeshError(f"Invalid pane: {pane!r}")
            params["pane_id"] = pid
        if url:
            params["url"] = url
        res = self._call("surface.create", params) or {}
        sid = res.get("surface_id")
        if not sid:
            raise termmeshError(f"surface.create returned no surface_id: {res}")
        return str(sid)

    def close_surface(self, surface: Union[str, int, None] = None) -> None:
        params: Dict[str, Any] = {}
        if surface is not None:
            sid = self._resolve_surface_id(surface)
            if not sid:
                raise termmeshError(f"Invalid surface: {surface!r}")
            params["surface_id"] = sid
        self._call("surface.close", params)

    def tear_off_surface(
        self,
        surface: Union[str, int],
        x: Optional[float] = None,
        y: Optional[float] = None,
        focus: bool = False,
    ) -> dict:
        sid = self._resolve_surface_id(surface)
        if not sid:
            raise termmeshError(f"Invalid surface: {surface!r}")
        params: Dict[str, Any] = {"surface_id": sid, "focus": bool(focus)}
        if x is not None or y is not None:
            params["x"] = x
            params["y"] = y
        return dict(self._call("surface.tear_off", params) or {})

    def move_surface(
        self,
        surface: Union[str, int],
        *,
        pane: Union[str, int, None] = None,
        workspace: Union[str, int, None] = None,
        window_id: Optional[str] = None,
        before_surface: Union[str, int, None] = None,
        after_surface: Union[str, int, None] = None,
        index: Optional[int] = None,
        focus: bool = True,
    ) -> None:
        sid = self._resolve_surface_id(surface)
        if not sid:
            raise termmeshError(f"Invalid surface: {surface!r}")

        params: Dict[str, Any] = {"surface_id": sid, "focus": bool(focus)}
        if pane is not None:
            pid = self._resolve_pane_id(pane)
            if not pid:
                raise termmeshError(f"Invalid pane: {pane!r}")
            params["pane_id"] = pid
        if workspace is not None:
            wsid = self._resolve_workspace_id(workspace)
            if not wsid:
                raise termmeshError(f"Invalid workspace: {workspace!r}")
            params["workspace_id"] = wsid
        if window_id is not None:
            params["window_id"] = str(window_id)
        if before_surface is not None:
            before_id = self._resolve_surface_id(before_surface)
            if not before_id:
                raise termmeshError(f"Invalid before_surface: {before_surface!r}")
            params["before_surface_id"] = before_id
        if after_surface is not None:
            after_id = self._resolve_surface_id(after_surface)
            if not after_id:
                raise termmeshError(f"Invalid after_surface: {after_surface!r}")
            params["after_surface_id"] = after_id
        if index is not None:
            params["index"] = int(index)

        self._call("surface.move", params)

    def reorder_surface(
        self,
        surface: Union[str, int],
        *,
        index: Optional[int] = None,
        before_surface: Union[str, int, None] = None,
        after_surface: Union[str, int, None] = None,
    ) -> None:
        sid = self._resolve_surface_id(surface)
        if not sid:
            raise termmeshError(f"Invalid surface: {surface!r}")

        params: Dict[str, Any] = {"surface_id": sid}
        targets = 0
        if index is not None:
            params["index"] = int(index)
            targets += 1
        if before_surface is not None:
            before_id = self._resolve_surface_id(before_surface)
            if not before_id:
                raise termmeshError(f"Invalid before_surface: {before_surface!r}")
            params["before_surface_id"] = before_id
            targets += 1
        if after_surface is not None:
            after_id = self._resolve_surface_id(after_surface)
            if not after_id:
                raise termmeshError(f"Invalid after_surface: {after_surface!r}")
            params["after_surface_id"] = after_id
            targets += 1
        if targets != 1:
            raise termmeshError("reorder_surface requires exactly one target: index|before_surface|after_surface")

        self._call("surface.reorder", params)

    def trigger_flash(self, surface: Union[str, int, None] = None) -> None:
        params: Dict[str, Any] = {}
        if surface is not None:
            sid = self._resolve_surface_id(surface)
            if not sid:
                raise termmeshError(f"Invalid surface: {surface!r}")
            params["surface_id"] = sid
        self._call("surface.trigger_flash", params)

    def refresh_surfaces(self, workspace: Union[str, int, None] = None) -> None:
        params: Dict[str, Any] = {}
        if workspace is not None:
            wsid = self._resolve_workspace_id(workspace)
            params["workspace_id"] = wsid
        self._call("surface.refresh", params)

    def surface_health(self, workspace: Union[str, int, None] = None) -> List[dict]:
        params: Dict[str, Any] = {}
        if workspace is not None:
            wsid = self._resolve_workspace_id(workspace)
            params["workspace_id"] = wsid
        res = self._call("surface.health", params) or {}
        return list(res.get("surfaces") or [])

    def clear_history(self, surface: Union[str, int, None] = None, workspace: Union[str, int, None] = None) -> None:
        params: Dict[str, Any] = {}
        if workspace is not None:
            wsid = self._resolve_workspace_id(workspace)
            params["workspace_id"] = wsid
        if surface is not None:
            sid = self._resolve_surface_id(surface, workspace_id=params.get("workspace_id"))
            if not sid:
                raise termmeshError(f"Invalid surface: {surface!r}")
            params["surface_id"] = sid
        self._call("surface.clear_history", params)

    # ---------------------------------------------------------------------
    # Pane commands
    # ---------------------------------------------------------------------

    def list_panes(self) -> List[Tuple[int, str, int, bool]]:
        res = self._call("pane.list") or {}
        out: List[Tuple[int, str, int, bool]] = []
        for row in res.get("panes") or []:
            out.append((
                int(row.get("index", 0)),
                str(row.get("id")),
                int(row.get("surface_count", 0)),
                bool(row.get("focused", False)),
            ))
        return out

    def focus_pane(self, pane: Union[str, int]) -> None:
        pid = self._resolve_pane_id(pane)
        if not pid:
            raise termmeshError(f"Invalid pane: {pane!r}")
        self._call("pane.focus", {"pane_id": pid})

    def resize_pane(
        self,
        pane: Union[str, int],
        direction: Literal["left", "right", "up", "down"],
        amount: int,
    ) -> None:
        pid = self._resolve_pane_id(pane)
        if not pid:
            raise termmeshError(f"Invalid pane: {pane!r}")
        self._call("pane.resize", {
            "pane_id": pid,
            "direction": direction,
            "amount": int(amount),
        })

    def list_pane_surfaces(self, pane: Union[str, int, None] = None) -> List[Tuple[int, str, str, bool]]:
        params: Dict[str, Any] = {}
        if pane is not None:
            pid = self._resolve_pane_id(pane)
            params["pane_id"] = pid
        res = self._call("pane.surfaces", params) or {}
        out: List[Tuple[int, str, str, bool]] = []
        for row in res.get("surfaces") or []:
            out.append((
                int(row.get("index", 0)),
                str(row.get("id")),
                str(row.get("title", "")),
                bool(row.get("selected", False)),
            ))
        return out

    def swap_pane(self, pane: Union[str, int], target_pane: Union[str, int], focus: bool = True) -> None:
        source = self._resolve_pane_id(pane)
        target = self._resolve_pane_id(target_pane)
        if not source or not target:
            raise termmeshError(f"Invalid panes: pane={pane!r}, target_pane={target_pane!r}")
        self._call("pane.swap", {"pane_id": source, "target_pane_id": target, "focus": bool(focus)})

    def break_pane(self, pane: Union[str, int, None] = None, surface: Union[str, int, None] = None, focus: bool = True) -> str:
        params: Dict[str, Any] = {"focus": bool(focus)}
        if pane is not None:
            pid = self._resolve_pane_id(pane)
            if not pid:
                raise termmeshError(f"Invalid pane: {pane!r}")
            params["pane_id"] = pid
        if surface is not None:
            sid = self._resolve_surface_id(surface)
            if not sid:
                raise termmeshError(f"Invalid surface: {surface!r}")
            params["surface_id"] = sid
        res = self._call("pane.break", params) or {}
        wsid = res.get("workspace_id")
        if not wsid:
            raise termmeshError(f"pane.break returned no workspace_id: {res}")
        return str(wsid)

    def join_pane(
        self,
        target_pane: Union[str, int],
        pane: Union[str, int, None] = None,
        surface: Union[str, int, None] = None,
        focus: bool = True,
    ) -> None:
        target = self._resolve_pane_id(target_pane)
        if not target:
            raise termmeshError(f"Invalid target_pane: {target_pane!r}")
        params: Dict[str, Any] = {"target_pane_id": target, "focus": bool(focus)}
        if pane is not None:
            source = self._resolve_pane_id(pane)
            if not source:
                raise termmeshError(f"Invalid pane: {pane!r}")
            params["pane_id"] = source
        if surface is not None:
            sid = self._resolve_surface_id(surface)
            if not sid:
                raise termmeshError(f"Invalid surface: {surface!r}")
            params["surface_id"] = sid
        self._call("pane.join", params)

    def last_pane(self) -> str:
        res = self._call("pane.last") or {}
        pid = res.get("pane_id")
        if not pid:
            raise termmeshError(f"pane.last returned no pane_id: {res}")
        return str(pid)

    # ---------------------------------------------------------------------
    # Input
    # ---------------------------------------------------------------------

    def send(self, text: str) -> None:
        text2 = _unescape_backslash_controls(text)
        self._call_surface("surface.send_text", {"text": text2})

    def send_surface(self, surface: Union[str, int], text: str) -> None:
        sid = self._resolve_surface_id(surface)
        if not sid:
            raise termmeshError(f"Invalid surface: {surface!r}")
        text2 = _unescape_backslash_controls(text)
        self._call_surface("surface.send_text", {"surface_id": sid, "text": text2})

    def send_key(self, key: str) -> None:
        self._call_surface("surface.send_key", {"key": key})

    def send_key_surface(self, surface: Union[str, int], key: str) -> None:
        sid = self._resolve_surface_id(surface)
        if not sid:
            raise termmeshError(f"Invalid surface: {surface!r}")
        self._call_surface("surface.send_key", {"surface_id": sid, "key": key})

    def send_ctrl_c(self) -> None:
        self.send_key("ctrl-c")

    def send_ctrl_d(self) -> None:
        self.send_key("ctrl-d")

    # ---------------------------------------------------------------------
    # Notifications
    # ---------------------------------------------------------------------

    def notify(self, title: str, subtitle: str = "", body: str = "") -> None:
        self._call("notification.create", {"title": title, "subtitle": subtitle, "body": body})

    def notify_surface(self, surface: Union[str, int], title: str, subtitle: str = "", body: str = "") -> None:
        sid = self._resolve_surface_id(surface)
        if not sid:
            raise termmeshError(f"Invalid surface: {surface!r}")
        self._call(
            "notification.create_for_surface",
            {"surface_id": sid, "title": title, "subtitle": subtitle, "body": body},
        )

    def list_notifications(self) -> list[dict]:
        res = self._call("notification.list") or {}
        return list(res.get("notifications") or [])

    def clear_notifications(self) -> None:
        self._call("notification.clear")

    def set_app_focus(self, active: Union[bool, None]) -> None:
        if active is None:
            state = "clear"
        else:
            state = "active" if active else "inactive"
        self._call("app.focus_override.set", {"state": state})

    def simulate_app_active(self) -> None:
        self._call("app.simulate_active")

    # Debug-only: focus via notification flow
    def focus_notification(self, workspace: Union[str, int], surface: Union[str, int, None] = None) -> None:
        wsid = self._resolve_workspace_id(workspace)
        params: Dict[str, Any] = {"workspace_id": wsid}
        if surface is not None:
            sid = self._resolve_surface_id(surface, workspace_id=wsid)
            params["surface_id"] = sid
        self._call("debug.notification.focus", params)

    # ---------------------------------------------------------------------
    # Browser
    # ---------------------------------------------------------------------

    def open_browser(self, url: str = None) -> str:
        params: Dict[str, Any] = {}
        if url:
            params["url"] = url
        res = self._call("browser.open_split", params) or {}
        sid = res.get("surface_id")
        if not sid:
            raise termmeshError(f"browser.open_split returned no surface_id: {res}")
        return str(sid)

    def navigate(self, panel_id: str, url: str) -> None:
        sid = self._resolve_surface_id(panel_id)
        if not sid:
            raise termmeshError(f"Invalid surface: {panel_id!r}")
        self._call("browser.navigate", {"surface_id": sid, "url": url})

    def browser_back(self, panel_id: str) -> None:
        sid = self._resolve_surface_id(panel_id)
        self._call("browser.back", {"surface_id": sid})

    def browser_forward(self, panel_id: str) -> None:
        sid = self._resolve_surface_id(panel_id)
        self._call("browser.forward", {"surface_id": sid})

    def browser_reload(self, panel_id: str) -> None:
        sid = self._resolve_surface_id(panel_id)
        self._call("browser.reload", {"surface_id": sid})

    def get_url(self, panel_id: str) -> str:
        sid = self._resolve_surface_id(panel_id)
        res = self._call("browser.url.get", {"surface_id": sid}) or {}
        return str(res.get("url") or "")

    def focus_webview(self, panel_id: str) -> None:
        sid = self._resolve_surface_id(panel_id)
        self._call("browser.focus_webview", {"surface_id": sid})

    def is_webview_focused(self, panel_id: str) -> bool:
        sid = self._resolve_surface_id(panel_id)
        res = self._call("browser.is_webview_focused", {"surface_id": sid}) or {}
        return bool(res.get("focused"))

    def wait_for_webview_focus(self, panel_id: str, timeout_s: float = 2.0) -> None:
        start = time.time()
        while time.time() - start < timeout_s:
            if self.is_webview_focused(panel_id):
                return
            time.sleep(0.05)
        raise termmeshError(f"Timed out waiting for webview focus: {panel_id}")

    def wait_for_terminal_text(
        self,
        panel: Union[str, int, None] = None,
        timeout_s: float = 10.0,
        interval_s: float = 0.2,
    ) -> str:
        """Poll a surface until it has rendered text, then return that text.

        `surface.create` answers with an id before the surface is registered
        for reads, so a read issued right after it fails with "Terminal surface
        not found", and a registered surface Ghostty has not mounted yet fails
        with `unavailable` and `retryable: true`. Both are not-ready signals
        while the deadline holds; any other error propagates on the spot.
        """
        deadline = time.time() + timeout_s
        while True:
            try:
                text = self.read_terminal_text(
                    panel, mounting_wait_s=max(0.0, deadline - time.time())
                )
                if text.strip():
                    return text
            except termmeshError as exc:
                # Only the surface being unknown or unmounted *yet* is a
                # not-ready signal. A wrong id raises the same code as an
                # unknown one, so the deadline below is what separates them;
                # every other failure is immediate.
                not_found = (
                    exc.code == "internal_error"
                    and "surface not found" in str(exc).lower()
                )
                if not (not_found or self._is_mounting(exc)):
                    raise
            remaining = deadline - time.time()
            if remaining > 0:
                time.sleep(min(interval_s, remaining))
            # Re-check after the sleep: a read that starts past the deadline
            # could return text the caller's timeout no longer allows.
            if time.time() >= deadline:
                raise termmeshError(
                    f"surface {panel!r} rendered no text within {timeout_s}s"
                )

    # ---------------------------------------------------------------------
    # Sidebar state
    # ---------------------------------------------------------------------

    def sidebar_state(self, workspace: Union[str, int, None] = None) -> str:
        """Dump sidebar metadata for a workspace as key=value text."""
        params: Dict[str, Any] = {}
        if workspace is not None:
            wsid = self._resolve_workspace_id(workspace)
            params["workspace_id"] = wsid
        res = self._call("workspace.sidebar_state", params) or {}
        lines = []
        for k, v in res.items():
            if isinstance(v, list):
                v = ",".join(str(x) for x in v)
            lines.append(f"{k}={v}")
        return "\n".join(lines)

    def program_statuses(self, workspace: Union[str, int, None] = None) -> List[dict]:
        """Per-surface program status records (OSC 7501) held by a workspace."""
        params: Dict[str, Any] = {}
        if workspace is not None:
            params["workspace_id"] = self._resolve_workspace_id(workspace)
        res = self._call("workspace.sidebar_state", params) or {}
        return list(res.get("program_statuses") or [])

    # ---------------------------------------------------------------------
    # Debug / test-only
    # ---------------------------------------------------------------------

    def set_shortcut(self, name: str, combo: str) -> None:
        self._call("debug.shortcut.set", {"name": name, "combo": combo})

    def simulate_shortcut(self, combo: str) -> None:
        self._call("debug.shortcut.simulate", {"combo": combo})

    def simulate_type(self, text: str) -> None:
        text2 = _unescape_backslash_controls(text)
        self._call("debug.type", {"text": text2})

    def activate_app(self) -> None:
        self._call("debug.app.activate")

    # ------------------------------------------------------------------
    # Drag / drop debug probes
    # ------------------------------------------------------------------

    def simulate_file_drop(self, surface: Union[str, int], paths: Union[str, List[str]]) -> None:
        """Simulate dropping file path(s) onto a terminal surface (debug builds only)."""
        sid = self._resolve_surface_id(surface)
        payload = paths if isinstance(paths, str) else "|".join(paths)
        self._call("debug.drag.simulate_file_drop", {"surface_id": sid, "paths": payload})

    def seed_drag_pasteboard_fileurl(self) -> None:
        self._call("debug.drag.seed_pasteboard", {"type": "fileurl"})

    def seed_drag_pasteboard_tabtransfer(self) -> None:
        self._call("debug.drag.seed_pasteboard", {"type": "tabtransfer"})

    def seed_drag_pasteboard_sidebar_reorder(self) -> None:
        self._call("debug.drag.seed_pasteboard", {"type": "sidebarreorder"})

    def seed_drag_pasteboard_types(self, types: List[str]) -> None:
        self._call("debug.drag.seed_pasteboard", {"types": ",".join(t.strip() for t in types if t.strip())})

    def clear_drag_pasteboard(self) -> None:
        self._call("debug.drag.clear_pasteboard")

    def overlay_hit_gate(self, event_type: str) -> bool:
        res = self._call("debug.drag.overlay_hit_gate", {"event_type": event_type}) or {}
        return bool(res.get("captured"))

    def overlay_drop_gate(self, source: str = "external") -> bool:
        res = self._call("debug.drag.overlay_drop_gate", {"source": source}) or {}
        return bool(res.get("captured"))

    def portal_hit_gate(self, event_type: str) -> bool:
        res = self._call("debug.drag.portal_hit_gate", {"event_type": event_type}) or {}
        return bool(res.get("pass_through"))

    def sidebar_overlay_gate(self, state: str = "active") -> bool:
        res = self._call("debug.drag.sidebar_overlay_gate", {"state": state}) or {}
        return bool(res.get("captured"))

    def drop_hit_test(self, x: float, y: float) -> Optional[str]:
        res = self._call("debug.drag.drop_hit_test", {"x": x, "y": y}) or {}
        val = res.get("surface_id")
        return None if not val or val == "none" else str(val)

    def drag_hit_chain(self, x: float, y: float) -> str:
        res = self._call("debug.drag.drag_hit_chain", {"x": x, "y": y}) or {}
        return str(res.get("chain") or "none")

    def open_command_palette_rename_tab_input(self, window_id: Optional[str] = None) -> None:
        params: Dict[str, Any] = {}
        if window_id is not None:
            params["window_id"] = str(window_id)
        self._call("debug.command_palette.rename_tab.open", params)

    def command_palette_results(self, window_id: str, limit: int = 20) -> dict:
        res = self._call(
            "debug.command_palette.results",
            {"window_id": str(window_id), "limit": int(limit)},
        ) or {}
        return dict(res)

    def command_palette_rename_select_all(self) -> bool:
        res = self._call("debug.command_palette.rename_input.select_all") or {}
        return bool(res.get("enabled"))

    def set_command_palette_rename_select_all(self, enabled: bool) -> bool:
        res = self._call("debug.command_palette.rename_input.select_all", {"enabled": bool(enabled)}) or {}
        return bool(res.get("enabled"))

    def command_palette_switcher_style(self) -> dict:
        return dict(self._call("debug.command_palette.switcher_style") or {})

    def set_command_palette_switcher_style(self, style: Optional[str] = None, grouping: Optional[str] = None) -> dict:
        params: Dict[str, Any] = {}
        if style is not None:
            params["style"] = style
        if grouping is not None:
            params["grouping"] = grouping
        return dict(self._call("debug.command_palette.switcher_style", params) or {})

    def is_terminal_focused(self, panel: Union[str, int]) -> bool:
        sid = self._resolve_surface_id(panel)
        res = self._call("debug.terminal.is_focused", {"surface_id": sid}) or {}
        return bool(res.get("focused"))

    def read_terminal_text(
        self, panel: Union[str, int, None] = None, mounting_wait_s: Optional[float] = None
    ) -> str:
        params: Dict[str, Any] = {}
        if panel is not None:
            sid = self._resolve_surface_id(panel)
            params["surface_id"] = sid
        try:
            res = self._call_surface("surface.read_text", params, wait_s=mounting_wait_s) or {}
            if "text" in res:
                return str(res.get("text") or "")
            b64 = str(res.get("base64") or "")
            raw = base64.b64decode(b64) if b64 else b""
            return raw.decode("utf-8", errors="replace")
        except termmeshError as exc:
            # Back-compat for older builds that only expose the debug method.
            if "method_not_found" not in str(exc):
                raise

        res = self._call("debug.terminal.read_text", params) or {}
        b64 = str(res.get("base64") or "")
        raw = base64.b64decode(b64) if b64 else b""
        return raw.decode("utf-8", errors="replace")

    def render_stats(self, panel: Union[str, int, None] = None) -> dict:
        params: Dict[str, Any] = {}
        if panel is not None:
            sid = self._resolve_surface_id(panel)
            params["surface_id"] = sid
        res = self._call("debug.terminal.render_stats", params) or {}
        # Server wraps the underlying stats object under "stats".
        return dict(res.get("stats") or {})

    def surface_free_status(self, surface_id: str) -> dict:
        """Counters and last duration for a surface's synchronous ghostty free.

        Answers while the app's main thread is blocked inside that free, which is
        the point: it lets a test see when the block starts instead of sleeping
        and hoping.
        """
        return dict(
            self._call("debug.surface_free.status", {"surface_id": str(surface_id)}) or {}
        )

    def layout_debug(self) -> dict:
        res = self._call("debug.layout") or {}
        # Server wraps LayoutDebugResponse under "layout".
        return dict(res.get("layout") or {})

    def _render_view(self) -> Tuple[Dict[str, str], List[str], Dict[str, int], Dict[str, str]]:
        """Frames of the selected panels, the visible terminals among them, those
        terminals' presentCount, and the terminals whose stats could not be read
        (a pane closing between the two reads), read now.

        presentCount counts changes of the layer's contents seen by successive
        reads, so a new pane's first read already counts its first contents."""
        frames: Dict[str, str] = {}
        terminals: List[str] = []
        for p in self.layout_debug().get("selectedPanels") or []:
            pid = p.get("panelId")
            if not pid:
                continue
            frames[pid] = json.dumps(p.get("viewFrame"), sort_keys=True)
            if p.get("panelType") == "terminal" and p.get("inWindow") and not p.get("hidden"):
                terminals.append(pid)
        presents: Dict[str, int] = {}
        unreadable: Dict[str, str] = {}
        for pid in terminals:
            try:
                presents[pid] = int(self.render_stats(pid).get("presentCount", 0) or 0)
            except termmeshError as exc:
                unreadable[pid] = str(exc)
        return frames, terminals, presents, unreadable

    def render_snapshot(self, timeout_s: float = 2.0) -> Dict[str, Dict[str, Any]]:
        """Selected panel frames and terminal presentCounts, for `wait_layout_settled`."""
        deadline = time.monotonic() + timeout_s
        while True:
            frames, _terminals, presents, unreadable = self._render_view()
            if not unreadable:
                return {"frames": frames, "presents": presents}
            if time.monotonic() >= deadline:
                raise termmeshError(f"render stats unreadable for {timeout_s}s: {unreadable!r}")
            time.sleep(0.03)

    def wait_layout_settled(
        self,
        changed_from: Optional[Dict[str, Dict[str, Any]]] = None,
        quiet_s: float = 0.15,
        timeout_s: float = 5.0,
        poll_s: float = 0.03,
    ) -> Dict[str, int]:
        """Wait until the selected panels' frames have not changed for `quiet_s`.

        With `changed_from` (a `render_snapshot()` taken before an action), first
        wait for the frames to differ from it, so a layout that has not started
        to change yet does not count as settled. A terminal whose stats cannot
        be read (closing) counts as a change still in progress. Returns, for
        each visible terminal whose frame differs from `changed_from` or is
        new, its presentCount at the poll before its frame last changed; pass
        that to `wait_new_frame`. A terminal whose frame did not change draws
        nothing new and is left out. Raises termmeshError naming what it waited
        for.
        """
        deadline = time.monotonic() + timeout_s
        before_frames = (changed_from or {}).get("frames")
        last_frames = before_frames
        last_presents: Dict[str, int] = dict((changed_from or {}).get("presents") or {})
        marks: Dict[str, int] = {}
        changed = changed_from is None
        stable_since = time.monotonic()
        unreadable: Dict[str, str] = {}
        while True:
            frames, terminals, presents, unreadable = self._render_view()
            now = time.monotonic()
            if unreadable:
                stable_since = now
            if frames != last_frames:
                for pid in terminals:
                    if last_frames is None or last_frames.get(pid) != frames.get(pid):
                        marks[pid] = last_presents.get(pid, 0)
                if before_frames is not None and frames != before_frames:
                    changed = True
                last_frames = frames
                stable_since = now
            last_presents = presents
            if changed and now - stable_since >= quiet_s:
                if before_frames is None:
                    return {}
                return {
                    pid: marks[pid]
                    for pid in terminals
                    if pid in marks and before_frames.get(pid) != frames.get(pid)
                }
            if now >= deadline:
                if not changed:
                    raise termmeshError(f"layout never changed from {before_frames!r} within {timeout_s}s")
                raise termmeshError(
                    f"layout still changing after {timeout_s}s: {frames!r}; unreadable: {unreadable!r}"
                )
            time.sleep(poll_s)

    def wait_new_frame(self, after: Dict[str, int], timeout_s: float = 2.0, poll_s: float = 0.03) -> None:
        """Wait until each terminal in `after` shows new layer contents past the
        given presentCount (from `wait_layout_settled`). A new pane passes once
        it has any contents. Raises termmeshError naming the terminals that
        showed nothing new."""
        deadline = time.monotonic() + timeout_s
        pending = dict(after)
        while pending:
            for pid in list(pending):
                if int(self.render_stats(pid).get("presentCount", 0) or 0) > pending[pid]:
                    del pending[pid]
            if not pending:
                return
            if time.monotonic() >= deadline:
                raise termmeshError(
                    f"no new frame within {timeout_s}s on terminal(s) {pending!r} (presentCount still at these values)"
                )
            time.sleep(poll_s)

    def panel_snapshot_reset(self, panel: Union[str, int]) -> None:
        sid = self._resolve_surface_id(panel)
        self._call("debug.panel_snapshot.reset", {"surface_id": sid})

    def panel_snapshot(self, panel: Union[str, int], label: str = "") -> dict:
        sid = self._resolve_surface_id(panel)
        params: Dict[str, Any] = {"surface_id": sid}
        if label:
            params["label"] = label
        res = dict(self._call("debug.panel_snapshot", params) or {})
        # Normalize key to match the v1 client (panel_id).
        if "panel_id" not in res and "surface_id" in res:
            res["panel_id"] = res.get("surface_id")
        return res

    def bonsplit_underflow_count(self) -> int:
        res = self._call("debug.bonsplit_underflow.count") or {}
        return int(res.get("count") or 0)

    def reset_bonsplit_underflow_count(self) -> None:
        self._call("debug.bonsplit_underflow.reset")

    def empty_panel_count(self) -> int:
        res = self._call("debug.empty_panel.count") or {}
        return int(res.get("count") or 0)

    def reset_empty_panel_count(self) -> None:
        self._call("debug.empty_panel.reset")

    def flash_count(self, surface: Union[str, int]) -> int:
        sid = self._resolve_surface_id(surface)
        res = self._call("debug.flash.count", {"surface_id": sid}) or {}
        return int(res.get("count") or 0)

    def reset_flash_counts(self) -> None:
        self._call("debug.flash.reset")

    def inject_peer_input(self, surface: Union[str, int], data: bytes) -> int:
        """Inject raw bytes through the host peer-relay re-encode path
        (sendPeerInputBytes), exactly as if a connected peer client sent an
        Input frame — no live peer server required. DEBUG-only. Returns the
        number of bytes accepted into the re-encode path (a deferred escape
        tail may not be flushed to the surface yet). Used by the ESC+':wq!'
        freeze regression test to exercise trailingIncompleteEscape /
        peerPendingInputTail."""
        sid = self._resolve_surface_id(surface)
        if not sid:
            raise termmeshError(f"Invalid surface: {surface!r}")
        res = self._call("debug.peer.inject_input", {"surface_id": sid, "bytes_hex": data.hex()}) or {}
        return int(res.get("bytes") or 0)

    def peer_demux_probe(self) -> dict:
        """Exercise the real client-side PeerSessionDemux (P1 shared-session
        fan-out) end to end and return each surface's delivered bytes. No
        live peer server required — the probe drives register / route /
        deregister / finishAll in-process. DEBUG-only. Returns a dict with
        keys: a, b (delivered text per surface) and a_count, b_count."""
        return dict(self._call("debug.peer.demux_probe", {}) or {})

    def read_grid(self, surface_id: Union[str, int, None] = None) -> dict:
        """Read a surface's current rendered grid via `debug.peer.read_grid`
        (P5, DEBUG-only). Works on any live TerminalSurface — a regular
        local pane or a peer relay-viewer surface — since "reading a remote
        pane's grid" is really just reading the local surface that renders
        it, no wire round trip needed. Returns the raw
        {ok, grid_text, rows, cols} (or {ok: False, error: "unknown_surface"})
        payload as-is: callers check res["ok"] rather than relying on an
        exception, since an unknown surface_id is an expected (not
        exceptional) outcome for this method."""
        sid = self._resolve_surface_id(surface_id)
        params: Dict[str, Any] = {}
        if sid:
            params["surface_id"] = sid
        return dict(self._call("debug.peer.read_grid", params) or {})

    def replay_probe(self, surface_id: Union[str, int, None] = None) -> dict:
        """Arm and/or query the P4 attach-time replay decision for a surface
        via `debug.peer.replay_probe` (DEBUG-only). The first call against a
        given surface creates its PtyTapHub and wires the real PTY tap
        callback, so output produced AFTER that first call accumulates into
        the ring buffer; call again later to read the current
        mode/bytes/chunks/bytes_text. `mode` is "buffer" when the surface's
        complete output history since the probe first armed it fits under
        the 64KB replay cap (ANSI/style-preserving replay), or "snapshot"
        when it's empty or has overflowed the cap (plain-text fallback) --
        the same decision `GhosttyPaneSurfaceProvider.attach()` makes for a
        real peer attach. Returns the raw
        {ok, mode, bytes, chunks, bytes_text} (or
        {ok: False, error: "unknown_surface"}) payload as-is."""
        sid = self._resolve_surface_id(surface_id)
        params: Dict[str, Any] = {}
        if sid:
            params["surface_id"] = sid
        return dict(self._call("debug.peer.replay_probe", params) or {})

    def peer_open_remote_pane(
        self,
        sock_path: Optional[str] = None,
        ssh_target: Optional[str] = None,
        remote_sock_path: Optional[str] = None,
        ssh_port: Optional[int] = None,
    ) -> dict:
        """Fire-and-forget headless remote-pane open via
        `debug.peer.open_remote_pane` (DEBUG-only, Phase 1 remote pane
        primitive). With no sock_path the app brings up its own peer
        server and loopback-mirrors one of its surfaces. With ssh_target and
        remote_sock_path it opens the pane through an SSH tunnel instead.
        Poll `peer_pane_status()['last_open_result']` for the outcome."""
        params: Dict[str, Any] = {}
        if sock_path:
            params["sock_path"] = sock_path
        if ssh_target:
            params["ssh_target"] = ssh_target
        if remote_sock_path:
            params["remote_sock_path"] = remote_sock_path
        if ssh_port:
            params["ssh_port"] = ssh_port
        return dict(self._call("debug.peer.open_remote_pane", params) or {})

    def peer_host_list(self) -> list:
        """Saved/known peer hosts and their connection state via
        `peer.host.list`. Each entry: {id, display_name, state,
        has_sidebar_lease, workspace_count} plus optional ssh_target /
        remote_sock_path / active_sock_path / failure_reason.

        Unlike the `debug.peer.*` family this drives the same
        RemoteHostStore the sidebar renders, so it observes exactly what a
        user would see — including the `.connected` + no-lease combination
        that used to leave a row with no available action at all."""
        reply = dict(self._call("peer.host.list", {}) or {})
        return list(reply.get("hosts") or [])

    def peer_host_connect(self, host: str) -> dict:
        """Start connecting a saved host (`peer.host.connect`). Asynchronous:
        returns once the attempt is scheduled — poll `peer_host_list()` for
        the resulting state. `host` accepts the stable id or display name."""
        return dict(self._call("peer.host.connect", {"host": host}) or {})

    def peer_host_retry(self, host: str) -> dict:
        """Abandon the in-flight attempt and start a fresh one
        (`peer.host.retry`). Valid from any state — this is the escape hatch
        for a row wedged in `.connecting`."""
        return dict(self._call("peer.host.retry", {"host": host}) or {})

    def peer_host_reconnect(self, host: str) -> dict:
        """Replace the host transport and start over (`peer.host.reconnect`).
        Reports {started, state, transport_replaced, panes_preserved,
        previous_sock_path?}. The connect is asynchronous: poll
        `peer_host_list` until `active_sock_path` differs from
        `previous_sock_path`."""
        return dict(self._call("peer.host.reconnect", {"host": host}) or {})

    def peer_host_cancel(self, host: str) -> dict:
        """Cancel an in-progress connect (`peer.host.cancel`), returning the
        row to `saved`. Reports {cancelled: bool, state}."""
        return dict(self._call("peer.host.cancel", {"host": host}) or {})

    def peer_host_disconnect(self, host: str) -> dict:
        """Release the sidebar's lease only (`peer.host.disconnect`). Panes
        and mirrors opened from the host keep their own connections and stay
        open by design, so the row can end up back at `connected` — the reply
        reports the state after the fact rather than assuming."""
        return dict(self._call("peer.host.disconnect", {"host": host}) or {})

    def peer_host_force_disconnect(self, host: str, *, confirm: bool = False) -> dict:
        """Close every pane, mirror and relay window opened from the host,
        then release the lease (`peer.host.force_disconnect`). Reports
        Requires `confirm=True`. Reports {closed: N, closed_by_type, warning,
        state, has_sidebar_lease}, where `closed` counts the rows asked to close
        — window closes land asynchronously, so poll `peer_pane_status()` to
        observe them actually gone."""
        return dict(self._call(
            "peer.host.force_disconnect", {"host": host, "confirm": confirm}
        ) or {})

    def peer_open_pane(self, host: str) -> dict:
        """Attach the host's first attachable surface as a pane in the current
        workspace (`peer.surface.open_pane`) — the sidebar's "Open Surface as
        Pane…" without the picker. Fire-and-forget, same polling contract as
        `peer_open_remote_pane`: watch `peer_pane_status()`."""
        return dict(self._call("peer.surface.open_pane", {"host": host}) or {})

    def peer_pane_status(self, include_input_latency: bool = False) -> dict:
        """Snapshot of remote-pane sessions + host-lease count via
        `peer.pane.status`. Returns the inner status dict: {pane_sessions:
        [...], lease_count: N, last_open_result}.

        Deliberately the production endpoint rather than the DEBUG-only
        `debug.peer.pane_status`: `peer_open_pane()` is a production command,
        and polling its outcome through a DEBUG-only method would fail with
        `unknown_method` against a Release app. Both return the same payload."""
        reply = dict(self._call("peer.pane.status", {
            "include_input_latency": include_input_latency,
        }) or {})
        return dict(reply.get("status") or {})

    def peer_mirror_status(self) -> dict:
        """First live workspace mirror's state via `debug.peer.mirror_status`,
        or {} when none is open.

        Beyond `leaf_count`/`subscription_alive`, carries what a leaf count
        cannot witness: `resync` ({kept, watching, respawned,
        stranded_respawned}) says how the last reconnect classified the panes
        it found — keeping four live panes and respawning four dead ones both
        settle at four leaves — `ghost_pane_closes` counts panels B3c closed
        because nothing mapped or queued them, and `panes[]` carries each pane's
        `relay_startup_state` beside its real `relay_liveness`, which is where
        the two visibly disagree.

        `dropped_pane_reports` counts pushes that named a removal;
        `dropped_pane_names` names the last one's. Assert on the COUNT: panes
        carry their shell's title, so two consecutive drops both read
        `["Terminal"]` and the list cannot tell a repeat from silence.
        `dropped_pane_reports_after_reconnect` counts only those a reconnect's
        own reconcile named — the path that had no baseline to diff against
        and was therefore silent."""
        reply = dict(self._call("debug.peer.mirror_status", {}) or {})
        mirrors = (reply.get("status") or {}).get("mirrors") or []
        return dict(mirrors[0]) if mirrors else {}

    def peer_host_status(self) -> dict:
        """Host-side layout-broadcast diagnostics via
        `debug.peer.host_status`: `dropping_broadcasts` counts pushes that
        removed a leaf, `last_dropped_leaves` names the ones the last such
        push removed."""
        reply = dict(self._call("debug.peer.host_status", {}) or {})
        return dict(reply.get("status") or {})

    def peer_mirror_drop_subscription(self, hold_reconnect_s: float = 0) -> dict:
        """Drop the live mirror's layout subscription and NOTHING else
        (`debug.peer.mirror_drop_subscription`, DEBUG-only).

        The only way to produce "the mirror resynced while every pane was
        fine": killing the tunnel takes the panes down with it, which is the
        opposite of the case under test.

        `hold_reconnect_s` keeps it down that long, so a test can change the
        host layout WHILE it is down. Without it, doing so is a race against
        the 2s first-attempt backoff."""
        params: Dict[str, Any] = {}
        if hold_reconnect_s:
            params["hold_reconnect_s"] = hold_reconnect_s
        return dict(self._call("debug.peer.mirror_drop_subscription", params) or {})

    def peer_mirror_drop_pane_transport(self, surface_id: Optional[str] = None) -> dict:
        """Close one mirrored pane's owned transport without closing its
        panel/helper, forcing the production unexpected-EOF reconnect path."""
        params = {"surface_id": surface_id} if surface_id else {}
        return dict(self._call("debug.peer.mirror_drop_pane_transport", params) or {})

    def peer_mirror_end_pane_relay(self, surface_id: Optional[str] = None) -> dict:
        """End one mirrored pane's relay WITHOUT tearing down its pane session
        (`debug.peer.mirror_end_pane_relay`, DEBUG-only). `surface_id` is
        base64 as reported by `peer_mirror_status()["panes"]`; omitted, the
        first mirrored surface is used.

        That combination is what a heartbeat death leaves behind, and it is
        the state in which `relay_startup_state` still reads `started` — the
        reason a start latch cannot answer "did this pane recover"."""
        params = {"surface_id": surface_id} if surface_id else {}
        return dict(self._call("debug.peer.mirror_end_pane_relay", params) or {})

    def peer_mirror_reconcile_attach_delay(self, seconds: float, respawn_all: bool = False) -> dict:
        """Hold each reconcile Phase A attach open for `seconds`, and optionally
        respawn every mirrored pane through the scheduled-apply chain the way
        the stranded-pane deadline does
        (`debug.peer.mirror_reconcile_attach_delay`, DEBUG-only)."""
        params = {"seconds": seconds, "respawn_all": respawn_all}
        return dict(self._call("debug.peer.mirror_reconcile_attach_delay", params) or {})

    def peer_mirror_teardown_pane_session(self, surface_id: Optional[str] = None) -> dict:
        """Tear down one mirrored pane's SESSION while its panel stays in the
        tree (`debug.peer.mirror_teardown_pane_session`, DEBUG-only).

        What `relayStartupFailure` leaves behind in production: the pane is
        bannered and its session torn down, but the panel is not closed. It is
        the state in which unmapping alone strands the panel — nothing left
        iterates it, so it stays open holding a dead relay helper while the
        next push reattaches the surface as a second tab."""
        params = {"surface_id": surface_id} if surface_id else {}
        return dict(self._call("debug.peer.mirror_teardown_pane_session", params) or {})

    def debug_simulate_wake(self, timeout_s: float = 70.0) -> dict:
        """Run the post-wake peer tunnel sweep now (`debug.app.simulate_wake`,
        DEBUG-only) and report {replaced}: how many pooled tunnels were dead
        and got a replacement. The sweep joins each restarting tunnel for up
        to 15s, so the call can take that long per host."""
        return dict(self._call("debug.app.simulate_wake", {}, timeout_s=timeout_s) or {})

    def peer_tunnel_probe(self, target: str, remote_sock: Optional[str] = None,
                          timeout_s: float = 60.0) -> dict:
        """Spawn the real SSH tunnel against `target` and report what came
        back (`debug.peer.tunnel_probe`, DEBUG-only): {outcome, detail,
        elapsed_ms, ssh_connect_timeout_s, forward_socket_deadline_s}.

        `outcome` is the claim under test. `spawn_failed` means ssh spent its
        own connect budget and reported why; `socket_never_appeared` means
        this side's deadline fired first and killed it, which is what produced
        an empty stderr tail on every timeout in the field."""
        params: Dict[str, Any] = {"target": target}
        if remote_sock:
            params["remote_sock"] = remote_sock
        return dict(self._call("debug.peer.tunnel_probe", params, timeout_s=timeout_s) or {})

    def coalesce_probe(self) -> dict:
        """Exercise the real `PtyDataCoalescer` (Phase P7) via
        `debug.peer.coalesce_probe` (DEBUG-only). No live 2-node peer
        session required -- the probe submits synthetic, precisely-timed
        chunks directly to the same production coalescer type
        `pumpByteStream` uses. Returns a dict with keys `burst`,
        `isolated`, `capped`, each `{chunks_submitted, frames_sent,
        bytes_total, max_frame_bytes}` -- see
        `TerminalController+Debug.swift`'s `v2DebugPeerCoalesceProbe` for
        the exact per-scenario timing/sizes."""
        return dict(self._call("debug.peer.coalesce_probe", {}) or {})

    def capabilities_probe(self) -> dict:
        """Exercise the P3 capability plumbing via
        `debug.peer.capabilities_probe` (DEBUG-only). No live 2-node peer
        session required (same situation as `coalesce_probe`/
        `peer_demux_probe`) -- this build's self-advertised
        `Hello.capabilities` list is returned directly, plus a best-effort
        `round_trip_*` set of booleans from a real, throwaway PeerServer +
        PeerSession handshake completed entirely within the app process
        against a temp Unix socket. Returns a dict with key
        `self_advertised` (list[str], always present) and optional
        `round_trip_ptydata_coalesce_v1` / `round_trip_replay_ring_v1` /
        `round_trip_unknown_capability` (bool, present only if the
        throwaway loopback could be set up) -- see
        `TerminalController+Debug.swift`'s `v2DebugPeerCapabilitiesProbe`."""
        return dict(self._call("debug.peer.capabilities_probe", {}) or {})

    def peer_route_probe(self, ssh_target: str, configured_socket: str,
                         discovered_socket: str) -> dict:
        return dict(self._call("debug.peer.route_probe", {
            "ssh_target": ssh_target,
            "configured_socket": configured_socket,
            "discovered_socket": discovered_socket,
        }) or {})

    def peer_route_probe_status(self, operation_id: str) -> dict:
        return dict(self._call("debug.peer.route_probe_status", {
            "operation_id": operation_id,
        }) or {})

    def screenshot(self, label: str = "") -> dict:
        params: Dict[str, Any] = {}
        if label:
            params["label"] = label
        return dict(self._call("debug.window.screenshot", params) or {})

    # --- Agent teams ---

    def team_create(self, team_name: str, agents: List[Dict[str, Any]],
                    leader_mode: str = "repl") -> dict:
        return dict(self._call("team.create", {
            "team_name": team_name,
            "leader_mode": leader_mode,
            "skip_runbook_init_prompt": True,
            "agents": agents,
        }) or {})

    def team_list(self) -> List[Dict[str, Any]]:
        return list(self._call("team.list", {}) or [])

    def team_status(self, team_name: str) -> Dict[str, Any]:
        return dict(self._call("team.status", {"team_name": team_name}) or {})

    def team_repair_collaboration(
        self, team_name: str, *, host_key: Optional[str] = None,
        team_uuid: Optional[str] = None, project_id: Optional[str] = None
    ) -> Dict[str, Any]:
        params: Dict[str, Any] = {"team_name": team_name}
        if host_key is not None: params["host_key"] = host_key
        if team_uuid is not None: params["team_uuid"] = team_uuid
        if project_id is not None: params["project_id"] = project_id
        return dict(self._call(
            "team.repair_collaboration", params, timeout_s=300
        ) or {})

    def debug_project_create(self, directory: str, roles: List[str],
                             leader_cli: str = "claude",
                             leader_model: str = "sonnet",
                             leader_host: Optional[str] = None,
                             leader_directory: Optional[str] = None,
                             remote_host: Optional[str] = None,
                             remote_path: Optional[str] = None,
                             worker_cli: Optional[str] = None,
                             preset_id: Optional[str] = None) -> dict:
        params: Dict[str, Any] = {
            "directory": directory,
            "roles": roles,
            "leader_cli": leader_cli,
            "leader_model": leader_model,
        }
        if leader_host:
            params["leader_host"] = leader_host
        if leader_directory:
            params["leader_directory"] = leader_directory
        if remote_host:
            params["host"] = remote_host
        if remote_path:
            params["remote_path"] = remote_path
        if worker_cli:
            params["worker_cli"] = worker_cli
        if preset_id:
            params["preset_id"] = preset_id
        return dict(self._call("debug.project.create", params) or {})

    def debug_project_creation_attempt(
        self, name: str, directory: str, roles: Optional[List[str]] = None,
        host: Optional[str] = None, leader_cli: Optional[str] = None,
        leader_model: Optional[str] = None, worker_cli: Optional[str] = None,
        worker_model: Optional[str] = None,
        isolate: bool = True, git_url: str = "",
        leader_work: Optional[str] = None,
    ) -> dict:
        params: Dict[str, Any] = {
            "name": name, "directory": directory,
            "roles": roles or [], "isolate": isolate, "git_url": git_url,
        }
        if host:
            params["host"] = host
        if leader_cli:
            params["leader_cli"] = leader_cli
        if leader_model:
            params["leader_model"] = leader_model
        if worker_cli:
            params["worker_cli"] = worker_cli
        if leader_work:
            params["leader_work"] = leader_work
        if worker_model:
            params["worker_model"] = worker_model
        return dict(self._call("debug.project.creation_attempt", params) or {})

    def debug_leader_participation_configure(
        self, mode: str, percent: int, projects: List[str],
        kill_switch: bool = False,
    ) -> dict:
        return dict(self._call("debug.leader_participation.configure", {
            "mode": mode, "percent": percent,
            "projects": projects, "kill_switch": kill_switch,
        }) or {})

    def team_leader_send(
        self, team: str, text: str, request_id: str,
        task_shape: str = "single_unit", risk_reasons: Optional[List[str]] = None,
    ) -> dict:
        return dict(self._call("team.leader.send", {
            "team_name": team, "text": text, "request_id": request_id,
            "task_shape": task_shape, "risk_reasons": risk_reasons or [],
        }) or {})

    def team_task_list(self, team: str) -> List[Dict[str, Any]]:
        result = dict(self._call("team.task.list", {"team_name": team}) or {})
        return list(result.get("tasks") or [])

    def debug_leader_request_status(self, team: str, request_id: str) -> dict:
        return dict(self._call("debug.leader_request.status", {
            "team": team, "request_id": request_id,
        }) or {})

    def debug_project_create_status(self, operation_id: str) -> dict:
        return dict(self._call("debug.project.create_status", {
            "operation_id": operation_id,
        }) or {})

    def debug_project_creation_status(self, operation_id: str) -> dict:
        return dict(self._call("debug.project.creation_status", {
            "operation_id": operation_id,
        }) or {})

    def debug_project_delete(self, team_name: str, state_only: bool = False) -> dict:
        return dict(self._call("debug.project.delete", {
            "team": team_name,
            "state_only": state_only,
        }) or {})

    def debug_project_delete_status(self, operation_id: str) -> dict:
        return dict(self._call("debug.project.delete_status", {
            "operation_id": operation_id,
        }) or {})

    def debug_project_name_conflict(
        self,
        name: str,
        working_directory: Optional[str] = None,
        host_key: Optional[str] = None,
        project_id: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Evaluate a New Project name exactly as the sheet does, creating
        nothing (`debug.project.name_conflict`).

        `debug_project_creation_attempt` reaches the same verdict only by
        actually creating the Project when nothing blocks it, so it can assert
        that a name is taken and never that it is free. Reports
        {conflict, action, location, blocks_create} plus, when a record backs
        the conflict, {roster_verified, leader_ready, can_open_remote,
        can_repair_leader, project_id}."""
        params: Dict[str, Any] = {"name": name}
        if working_directory is not None:
            params["working_directory"] = working_directory
        if host_key is not None:
            params["host_key"] = host_key
        if project_id is not None:
            params["project_id"] = project_id
        return dict(self._call("debug.project.name_conflict", params) or {})

    def debug_peer_roster_failure(
        self, host: str, reason: Optional[str] = None
    ) -> Dict[str, Any]:
        """Hold a host's Project roster in the state a failed read leaves it in
        — previous entries kept, host still connected — or clear it by passing
        no reason (`debug.peer.roster_failure`).

        The real cause is a transport or name-resolution failure on a live
        machine, which a test cannot arrange from outside. Note the 15s roster
        poll clears an injected failure on its next success, so assert
        promptly after injecting."""
        params: Dict[str, Any] = {"host": host}
        if reason is not None:
            params["reason"] = reason
        return dict(self._call("debug.peer.roster_failure", params) or {})

    def debug_project_remote_presentations(self, host: str) -> List[Dict[str, Any]]:
        result = dict(self._call("debug.project.remote_presentations", {"host": host}) or {})
        return list(result.get("projects") or [])

    def debug_sidebar_projects(self, window_id: str) -> List[Dict[str, Any]]:
        result = dict(self._call("debug.sidebar.projects", {"window_id": window_id}) or {})
        return list(result.get("projects") or [])

    def debug_project_adopt_remote(self, host: str, project_id: str) -> dict:
        return dict(self._call("debug.project.adopt_remote", {
            "host": host,
            "project_id": project_id,
        }) or {})

    def debug_project_layout(self, team_name: str) -> Dict[str, Optional[ProjectLayout]]:
        result = dict(self._call("debug.project.layout", {"team": team_name}) or {})
        live = result.get("live")
        persisted = result.get("persisted")
        return {
            "live": ProjectLayout(**dict(live)) if isinstance(live, dict) else None,
            "persisted": (
                ProjectLayout(**dict(persisted)) if isinstance(persisted, dict) else None
            ),
        }

    def team_destroy(self, team_name: str) -> dict:
        return dict(self._call("team.destroy", {"team_name": team_name}) or {})

    def team_message_post(self, team_name: str, sender: str, content: str,
                          to: Optional[str] = None, type: str = "note") -> dict:
        params: Dict[str, Any] = {
            "team_name": team_name, "from": sender,
            "content": content, "type": type,
        }
        if to is not None:
            params["to"] = to
        return dict(self._call("team.message.post", params) or {})

    def team_inbox(self, team_name: str, agent_name: Optional[str] = None) -> List[Dict[str, Any]]:
        params: Dict[str, Any] = {"team_name": team_name}
        if agent_name is not None:
            params["agent_name"] = agent_name
        return list((self._call("team.inbox", params) or {}).get("items") or [])

    def team_agent_launch_env(self, team_name: str, agent_name: str) -> dict:
        """What a native agent pane's launch carried of its team identity
        (`team.debug.agent_launch_env`, DEBUG-only -- named under `team.`
        because only that prefix reaches the async team dispatcher). Returns
        `identity` (dict of the pane's own `TERMMESH_*` identifiers) and
        `path_present`. The rest of the launch environment is not exposed."""
        return dict(self._call("team.debug.agent_launch_env", {
            "team_name": team_name, "agent_name": agent_name,
        }) or {})


def main() -> None:
    import argparse

    parser = argparse.ArgumentParser(description="term-mesh v2 socket client")
    parser.add_argument("-s", "--socket", default=termmesh.DEFAULT_SOCKET_PATH, help="Socket path")
    parser.add_argument("--method", help="v2 method name")
    parser.add_argument("--params", default="{}", help="JSON params")

    args = parser.parse_args()

    with termmesh(args.socket) as c:
        if not args.method:
            # Minimal smoke.
            print(json.dumps(c.capabilities(), indent=2, sort_keys=True))
            return
        params = json.loads(args.params)
        print(json.dumps(c._call(args.method, params), indent=2, sort_keys=True))


def screen_is_locked() -> bool:
    """True while this Mac's login session shows the lock screen.

    A locked session keeps every app inactive, so no window becomes key and
    typed input never reaches a terminal. A test that types or checks focus
    cannot verify anything then and should skip instead of passing on a
    fallback. Same check as scripts/awake-run.sh.
    """
    import subprocess

    try:
        registry = subprocess.run(
            ["ioreg", "-n", "Root", "-d1"], capture_output=True, text=True, timeout=10
        ).stdout
    except Exception:
        return False
    return '"CGSSessionScreenIsLocked"=Yes' in registry


def _default_daemon_socket_path() -> str:
    """Return the daemon socket path for watch.* and headless RPCs.

    Priority:
    1. TERMMESH_DAEMON_SOCKET or TERMMESH_DAEMON_UNIX_PATH env var.
    2. Derive from the app socket path (replace 'term-mesh*.sock' with 'term-meshd.sock').
    3. /tmp/term-meshd.sock default.
    """
    for var in ("TERMMESH_DAEMON_SOCKET", "TERMMESH_DAEMON_UNIX_PATH"):
        val = os.environ.get(var)
        if val:
            return val
    # Derive from app socket sibling (both live in /tmp or TMPDIR)
    app_sock = _default_socket_path()
    import pathlib
    parent = pathlib.Path(app_sock).parent
    candidate = parent / "term-meshd.sock"
    if candidate.exists():
        return str(candidate)
    tmpdir = os.environ.get("TMPDIR")
    if tmpdir:
        candidate = pathlib.Path(tmpdir) / "term-meshd.sock"
        if candidate.exists():
            return str(candidate)
    return "/tmp/term-meshd.sock"


def daemon_call(
    method: str,
    params: Optional[Dict[str, Any]] = None,
    timeout: float = 10.0,
    daemon_socket: Optional[str] = None,
) -> Any:
    """Send a JSON-RPC call to the daemon socket (watch.*, headless.*) and return result.

    watch.* RPCs target the daemon socket (term-meshd), not the app socket.
    Raises termmeshError on RPC-level errors or connection failures.
    """
    sock_path = daemon_socket or _default_daemon_socket_path()
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout)
    try:
        s.connect(sock_path)
        payload = json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n"
        s.sendall(payload.encode("utf-8"))
        data = b""
        deadline = time.time() + timeout
        while b"\n" not in data:
            remaining = max(0.1, deadline - time.time())
            s.settimeout(remaining)
            chunk = s.recv(8192)
            if not chunk:
                break
            data += chunk
        line = data.decode("utf-8", errors="replace").split("\n")[0]
        resp = json.loads(line)
    except (OSError, json.JSONDecodeError) as e:
        raise termmeshError(f"daemon_call {method}: {e}")
    finally:
        try:
            s.close()
        except Exception:
            pass

    # Daemon (term-meshd) responds with {"id": N, "result": ...} without an "ok" field.
    # App socket responds with {"id": N, "ok": true/false, "result": ...}.
    # Accept either form: if "ok" is present, respect it; if "result" exists and
    # no "error", treat as success.
    if "error" in resp:
        err = resp.get("error") or {}
        msg = err.get("message") if isinstance(err, dict) else str(err)
        raise termmeshError(f"daemon RPC error ({method}): {msg}")
    if resp.get("ok") is False:
        err = resp.get("error") or {}
        msg = err.get("message") if isinstance(err, dict) else str(err)
        raise termmeshError(f"daemon RPC error ({method}): {msg}")
    if "result" in resp or resp.get("ok") is True:
        return resp.get("result")
    raise termmeshError(f"daemon_call unexpected response ({method}): {resp}")


if __name__ == "__main__":
    main()
