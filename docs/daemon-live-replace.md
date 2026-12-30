# Replace the daemon in place

`term-meshd` can become a different `term-meshd` binary and keep its shells
and its agent surfaces. An ordinary restart ends each shell, because the
daemon owns each PTY.

## What stays

- Each shell keeps its process ID and continues to run.
- Each pane keeps its screen, its scrollback, and its replay buffer.
- Output that a shell writes during the replacement is not lost. The kernel
  holds it until the new image reads the PTY again.
- Each agent surface keeps its child process and its replay buffer. Input
  that the daemon accepted and did not write goes to the new image. Output
  that has no final newline yet also goes to the new image.
- Each workspace keeps its split layout, its tabs, and its divider positions.
- The daemon keeps its process ID and its host instance ID. A viewer that
  connects again continues from the sequence number that it holds.

## What does not stay

- Each viewer connection closes. The viewer connects again.
- After the daemon stops its readers, an agent surface refuses input until
  the new image starts. The viewer receives `surface input queue full` and
  can send the input again.
- The mobile exposure registry and other state that only memory holds start
  empty, as they do after a restart.

## Use

```sh
tm-agent daemon replace /absolute/path/to/term-meshd
```

The command prints the process ID, the two versions, and the number of
surfaces that the new image holds. If the daemon refuses, the command prints
the reason, and the daemon continues without change.

The command finds the daemon in the same way as other `tm-agent` commands.
If `TERMMESH_DAEMON_SOCKET` names a socket, the command uses only that socket.
If that daemon does not answer, the command fails. It does not try a
different daemon.

The control-socket method is `daemon.replace` with `{"binary": "<path>"}`.
The daemon answers only when it refuses. After a replacement,
`daemon.status` reports `adopted_surfaces` and a new `image_started_at_ms`.
The process ID does not change, so the command compares
`image_started_at_ms` to tell the new image from the old one.

## When the daemon refuses

The daemon refuses when a replacement can lose something:

- The new binary cannot read the handoff of this daemon.
- A headless agent is in a turn, or a headless agent is not a `claude`
  agent.
- The monitor holds a stopped process.
- A pair review runs, or a sync operation is in flight.
- The daemon received a stop request.
- A surface reader does not stop in 2 seconds. For an agent surface, a
  child that does not read its stdin also causes this.
- The screen engine is `vt100` (`TERMMESH_PEER_SCREEN_ENGINE`).
- The daemon has no peer server (`TERMMESH_PEER_SOCKET` is not set).

An agent session does not stop a replacement. The session database keeps
each session, its tracked process groups, and its tasks, and the new image
loads them at start. The replacement does not stop the session processes.
The new image watches the worktree of each session again. Input that
`POST /api/agents/{id}/input` queued and that nothing read yet is lost,
because only the old image holds it in memory.

A parked headless agent does not stop a replacement, because it has no
process. The daemon gives the new image the teams whose agents are all
parked. The new image reads each team from its metadata directory and keeps
every agent parked. `headless.unpark_agent` then resumes an agent as the old
image would. If the new image cannot read a team, it logs the error and does
not take the team over.

A `claude` agent between turns does not stop a replacement either. An agent
is in a turn from a message to its stream-json `result` event. When no other
reason refuses the replacement, `daemon.replace` parks each agent between
turns. The new image takes the team over and unparks these agents. It uses
the app socket that the team was created with. An agent that the user parked
stays parked. If the replacement does not happen, the daemon unparks the
agents that it parked, and they continue in the same image.

The daemon gives a `claude` agent one message at a time. If a turn runs when
`headless.send` arrives, the daemon holds the message. It writes the message
when the `result` event of the turn arrives, and the message starts the next
turn. Held messages keep their order. `claude` puts a message that arrives
during a turn into that turn, or it puts several messages into one later
turn. Then one `result` event answers more than one message, and the daemon
cannot know when the agent is idle.

An agent holds at most 64 messages or 4 MiB. If a message goes past either
limit, `headless.send` refuses it with an error. If the daemon cannot write
a held message, the turn ends, and the daemon drops the messages that it
still holds. The daemon writes this loss to the error log and to the output
of the agent (`headless.read`).

A message that must reach the running turn uses `"join_turn": true` in
`headless.send`, or `tm-agent send --join-turn`. The daemon writes it
immediately. `claude` adds it to the running turn at the next tool call, or
starts a new turn with it after the `result` event. The daemon marks a turn
as open again when `claude` sends a `system` `init` event. After a turn
that a message joined, the agent is idle only when it sends nothing for
3 seconds after the last `result` event. A joined message does not stop
the turn.

An agent stops the replacement while it is in a turn or holds messages.
After a turn that no message joined, the agent stops it until its last
`result` event arrives. After a turn that a message joined, the agent stops
it for 3 more seconds without output. The daemon does not stop a turn, and
`daemon.replace` has no option to force it. A held message also refuses
`headless.park_agent` and the auto-recycle of the agent, because the
message exists only in this process. Other agents (`codex`, `gemini`,
`kiro`) also stop the replacement, because they have no session to resume.

`daemon.status` reports the current refusal reason in `replace_blocker`. The
value is `null` when nothing in the list above holds the daemon, except the
handoff check, which only `daemon.replace` runs. Idle agents do not count,
so the app retries the update when the last agent is idle.

## When the app updates the daemon

The app updates an older daemon in place when the daemon runs shells. The
app first adopts the running daemon. Then it calls `daemon.replace` on a
queue of its own, so starts, stops, and restarts do not wait for it.

If the daemon refuses and `replace_blocker` still names a reason, the app
reads `daemon.status` every 60 seconds. When `replace_blocker` is `null`, the
app calls `daemon.replace` again. If the daemon refuses while
`replace_blocker` is `null`, the app stops. The app also stops after one
refusal from a daemon that does not report `replace_blocker`, because it
cannot know if the reason clears. When the app later starts on a daemon at
its own version, Settings removes the notice. Settings shows the reason and a
Restart Now button. That restart ends the running shells and agents, and it
asks first.

The daemon card in Settings shows one update row:

| Title | When |
|---|---|
| Updating Background Service | The app replaces the daemon now. |
| Update Waiting | The daemon refused, and the app waits for the reason to clear. The row shows the reason from the daemon. |
| Update Waiting | The daemon is too old to update in place, and the app waits for its shells to end. |
| Update Not Applied | The update failed. The row shows the reason if the daemon gave one. |

Each row except Updating Background Service has a Restart Now button.

## When the Linux installer updates the daemon

`scripts/install-linux.sh` replaces a running daemon in place before it uses
`systemctl restart`. It calls `tm-agent daemon replace` with the new binary.
The daemon keeps its process ID, so systemd records no restart.

The installer restarts the service instead when one of these conditions is
true. It prints the reason.

- The service does not run.
- The release archive has no `tm-agent`.
- The unit file or `peer.env` changed. The new image keeps the environment
  and the unit settings of the old process, so only a restart applies them.
- The service runs a binary at a different path.
- The control socket of the service is not there.
- The daemon refuses, or it is older than `daemon.replace`.
- The replacement does not finish in 60 seconds. The app runs the installer
  over SSH with a limit of 180 seconds.
- The host has no `timeout` command, so the installer cannot set that limit.

The installer gives the control socket of the service to `tm-agent` in
`TERMMESH_DAEMON_SOCKET`, so the command cannot replace a different daemon.

A daemon older than `daemon.replace` refuses with
`unknown method: daemon.replace`, so the first update from such a daemon is a
restart.

## Features that an older daemon turns off

The app turns on a daemon feature only when the daemon sends the signal for
it: a `Hello` capability, `Hello.host_instance_id`, or the
`image_started_at_ms` and `replace_blocker` fields of `daemon.status`. The
app does not compare versions. `Sources/DaemonCompatibility.swift` lists each
feature, its signal, the first release with it, and what the app does when
the feature is off.

When the local daemon turns a feature off, the daemon card in Settings shows
the row **Off With This Background Service**. The row shows the number of
features that are off, and one reason for each feature. The app also writes
one line for each feature to the daemon log and the remote work log. For a
remote host, the app writes the lines to the remote work log when it
connects.

## How it works

1. The daemon writes a trial handoff file while all surfaces run.
2. The daemon runs `<binary> --check-handoff <file>`. The binary must exit
   with status 0 and print the handoff format version that this daemon
   writes. If it does not, the daemon stops here.
3. The daemon stops each PTY reader between two reads. The reader first
   stops its pump thread and processes every byte that the pump read (see
   [`daemon-pty-reader.md`](daemon-pty-reader.md)). For an agent
   surface, it stops the stdin writer between two inputs and the stdout
   reader between two reads. It examines the
   refusal conditions again, because step 2 can take time. It also compares
   the file at the binary path with the file that step 2 ran. If an update
   replaced or rewrote the file, the daemon stops here. Then it writes the
   final handoff file.
4. The daemon calls `execve` on the new binary. The PTY master descriptors
   and the three pipes of each agent surface stay open across the call. The environment stays the same, except one
   `PATH` entry: the directory of the old binary changes to the directory of
   the new binary. The app puts its bundle `Resources/bin` in `PATH`, so
   helpers come from the new bundle when the app moved.
5. The new image reads the file, deletes it, and starts a reader for each
   PTY and each agent surface. The writer of an agent surface writes the
   queued input first.

If `execve` fails, the daemon starts the readers again and continues.

The handoff file is in the peer state directory with mode `0600`. Its format
has a version number. A daemon reads its own version and each older version
from version 1, and it refuses a newer version. Version 2 adds agent surfaces
at the end of version 1. For a version 1 file, step 2 prints version 1, so a
daemon from before version 2 accepts the answer. The screen state inside it is the libghostty-vt snapshot format, which
has no compatibility guarantee between versions. Step 2 is the protection
against a format difference.

If the new image cannot read the file after `execve`, it closes the inherited
PTY descriptors and agent pipes and starts as a new daemon. The shells then
receive a hangup, as they do after a restart. The new image also sends
SIGTERM to the process group of each agent child, and SIGKILL after 2
seconds. A closed pipe does not always stop an agent child, and no daemon
can reach it after this point. The new image does the same when it has no
peer server, or when it cannot adopt one agent surface.

### If the new image cannot open the session database

The agent session database keeps agent sessions, tasks, and messages. Shells
do not need it. If the daemon cannot open the database, it writes an error to
the log and continues without the database. This applies to each daemon start,
also to a replacement.

- The shells and the agent surfaces continue to run.
- The `agent.*`, `task.*`, `message.*`, and `gc.*` methods refuse with the
  reason. The periodic disk cleanup does not run, because the database tells
  it which worktrees are in use.
- `daemon.status` reports `unavailable` and the reason in
  `subsystems.agents`.
- The daemon does not change the database file. The daemon opens the database
  again only when it starts again or when `daemon.replace` runs again.

## Limits

- A daemon older than `daemon.replace` cannot update in place. The app
  waits for its shells to end, and Settings offers a restart.
- A helper process that the daemon started and did not wait for before the
  replacement stays a zombie until the daemon exits.
- Between step 3 and step 4, the daemon continues to answer its connections.
  A pane that a viewer closes in that interval can be open again in the new
  image.
- The readers do not run between step 3 and the start of the new image. With
  four panes that each hold a 27 MiB replay buffer, a Debug build measured
  1.1 seconds on an Apple M-series Mac.
