# Daemon PTY reader

`term-meshd` reads the PTY of each daemon-owned pane with two threads. This
page describes the two threads and the order rules that the reader keeps.
The code is in `daemon/term-meshd/src/peer/surface.rs`.

## Threads

```
PTY master ──read──▶ pump thread ──pipe──▶ reader thread ──▶ screen, replay, broadcast
                                     ▲
                       wake pipe ────┘  (park request, compression kick, runtime shutdown)
```

- The pump thread reads the PTY master and writes the bytes to a pipe. It
  holds the bytes until it has 32 KiB, or until the PTY stays empty for
  50 microseconds. Then it writes them to the pipe in one write.
- The reader thread reads the pipe. For each read it runs the query filter,
  writes the query answers to the PTY, feeds the screen model, adds the bytes
  to the replay buffer, and sends them to the broadcast channel.
- The reader thread also polls a wake pipe. Another thread uses the wake pipe
  to stop the reader (park) or to restart the idle compression timer.

The pump keeps reading the PTY while the reader processes the bytes before
them. The pipe limits how far the pump reads ahead. When the pipe is full,
the pump stops, and the child stops when the PTY is full. Memory use stays
bounded.

Each PTY surface has two threads and three pipes while its reader runs. All
pipe ends are close-on-exec. No child and no replacement image gets them.

With the PTY master, a surface holds seven fds. A soft limit of 256 open
files, the common macOS default, stops at about 35 surfaces. For this
reason, the daemon raises its soft limit to the smallest of the hard limit,
10240 and `kern.maxfilesperproc` on macOS. It does this at start and before
its first PTY, so tests get it too. If the raise fails, the daemon logs a
warning and keeps its limit. Pane shells and agent children get the limit
that the daemon started with. The tests are
`the_surface_cap_fits_under_a_soft_open_file_limit_of_256` and
`a_child_gets_the_open_file_limit_the_daemon_started_with`.

If the pump does not start, for example because the daemon has no free file
descriptor, the reader thread reads the PTY itself. The bytes and their order
do not change. The daemon logs a warning.

The reader thread stops when the tokio runtime that started it shuts down. A
task on that runtime sets a stop flag and writes to the wake pipe when the
runtime drops it. The reader then stops the pump and releases the surface.
The surface closes the PTY and signals the child, as it did when the runtime
cancelled the old reader task. The test
`a_reader_stops_when_its_runtime_shuts_down` holds this.

## Order rules

The tests in `surface.rs` hold each rule.

| Rule | What the reader does | Test |
|---|---|---|
| I1 | It feeds a chunk to the screen model before it sends the chunk to the broadcast channel. A subscriber that receives a chunk can read a snapshot that contains it. | `a_subscriber_never_sees_a_chunk_the_screen_lacks` |
| I2 | It advances the byte sequence by the length of the filtered bytes, the bytes that it feeds and sends. | existing screen and replay tests |
| I3 | It writes the answers to the queries in one batch after it processes that batch, in the order of the queries. A batch is one read from the pipe. | `query_answers_follow_the_order_of_the_queries` |
| I4 | On a park request it stops the pump, processes every byte that the pump read, and then gives its filter to the park state. After a park, the child's new output is only in the PTY. | `a_stopped_pump_hands_back_every_byte_it_read`, `parks_in_a_flood_keep_every_byte_and_broadcast_it_first`, `a_called_off_handoff_reads_on_without_a_gap` |
| I5 | Before a park and after the end of file, it sends the broadcast batch that waits for more bytes. | `parks_in_a_flood_keep_every_byte_and_broadcast_it_first`, `the_end_of_file_delivers_every_byte_then_ends_the_surface` |
| I6 | At the end of the PTY, the pump writes the bytes that it holds and closes the pipe. The reader processes them, reports the output finished, and then reaps the child. On macOS, an EIO while the child runs is the gap between fork and exec, not the end. | `a_pump_passes_on_the_end_of_its_source_after_the_last_byte`, `the_end_of_file_delivers_every_byte_then_ends_the_surface` |
| I7 | If no viewer subscribes, the broadcast send fails, and the reader continues. | `a_reader_with_no_subscriber_reads_on` |

Before the pump, the reader wrote the answers to the queries in one PTY read
before the next read. Now a batch can hold many PTY reads, and the answers
wait until the reader processes the batch. The order of the answers does not
change.

## Park and handoff

`daemon.replace` parks every reader before it writes the handoff file (see
[`daemon-live-replace.md`](daemon-live-replace.md)). A park request sets a
flag and writes one byte to the wake pipe. The reader sees the flag between
two reads. It stops the pump, reads the pipe until the pump closes it, and
processes those bytes. Then it parks. If the handoff stops, each reader
starts again with a new pump.

## Limits

- The linger adds up to 50 microseconds before the reader gets a short
  output, for example the echo of one key.
- When output fills the PTY, a query answer can wait until the reader
  processes the batch that holds the query.
