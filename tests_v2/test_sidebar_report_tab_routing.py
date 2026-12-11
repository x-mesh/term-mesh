#!/usr/bin/env python3
"""Check that sidebar socket writes and clears are scoped to one tab."""

from contextlib import ExitStack

from termmesh import termmesh


def send(client: termmesh, command: str) -> None:
    client._socket.sendall((command + "\n").encode("utf-8"))


def sidebar(client: termmesh, tab: str) -> tuple[str, tuple[str, ...], tuple[str, ...]]:
    send(client, f"sidebar_state --tab={tab}")
    first = client._recv_line()
    assert first.lower() == f"tab={tab}".lower(), first
    progress = None
    statuses = []
    while True:
        line = client._recv_line()
        if line.startswith("progress="):
            progress = line.removeprefix("progress=")
        elif line.startswith("  "):
            statuses.append(line.strip())
        elif line.startswith("log_count="):
            count = int(line.removeprefix("log_count="))
            break
    logs = tuple(client._recv_line().strip() for _ in range(min(count, 5)))
    assert progress is not None, first
    return progress, tuple(statuses), logs


def write(client: termmesh, tab_option: str, marker: str) -> None:
    for command in (
        f"set_status route {marker}{tab_option}",
        f"set_progress 0.25 --label={marker}{tab_option}",
        f"log --level=info{tab_option} -- {marker}",
    ):
        send(client, command)
        reply = client._recv_line()
        assert reply == "OK", (command, reply)


def clear(client: termmesh, tab_option: str) -> None:
    for command in (
        f"clear_status route{tab_option}",
        f"clear_progress{tab_option}",
        f"clear_log{tab_option}",
    ):
        send(client, command)
        reply = client._recv_line()
        assert reply == "OK", (command, reply)


def main() -> int:
    with termmesh() as client, ExitStack() as cleanup:
        original_window = client.current_window()
        original_tab = client.current_workspace()

        other_window = client.new_window()
        cleanup.callback(client.close_window, other_window)
        other_tab = client.new_workspace(window_id=other_window, select=False)

        inactive_tab = client.new_workspace(window_id=original_window, select=False)
        cleanup.callback(client.close_workspace, inactive_tab)
        selected_tab = client.new_workspace(window_id=original_window, select=False)
        cleanup.callback(client.close_workspace, selected_tab)
        cleanup.callback(client.select_workspace, original_tab)
        cleanup.callback(client.focus_window, original_window)

        client.focus_window(original_window)
        client.select_workspace(selected_tab)
        assert client.current_window() == original_window
        assert client.current_workspace() == selected_tab
        original_tabs = {tab: selected for _, tab, _, selected in client.list_workspaces(original_window)}
        assert original_tabs[selected_tab] and not original_tabs[inactive_tab]
        assert other_tab in {tab for _, tab, _, _ in client.list_workspaces(other_window)}

        targets = (
            (inactive_tab, f" --tab={inactive_tab}", "inactive-tab"),
            (other_tab, f" --tab={other_tab}", "other-window"),
            (selected_tab, "", "selected-tab"),
        )
        expected = {tab: ("none", (), ()) for tab, _, _ in targets}

        def check_all() -> None:
            for tab, _, marker in targets:
                actual = sidebar(client, tab)
                assert actual == expected[tab], (marker, actual, expected[tab])
            assert client.current_window() == original_window
            assert client.current_workspace() == selected_tab

        check_all()
        for tab, option, marker in targets:
            write(client, option, marker)
            expected[tab] = (f"0.25 {marker}", (f"route={marker}",), (f"[info] {marker}",))
            check_all()

        for tab, option, marker in targets:
            populated = expected[tab]
            clear(client, option)
            expected[tab] = ("none", (), ())
            check_all()
            write(client, option, marker)
            expected[tab] = populated
            check_all()

    print("PASS: sidebar writes and clears affect only the named or selected tab")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
