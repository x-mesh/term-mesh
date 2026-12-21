# /release — resumable term-mesh release

Release term-mesh through `scripts/release.py`. The script is the execution source of truth: it stores durable receipts in the repository Git common directory, pins candidate SHAs, enforces ordering, and resumes completed steps without repeating them. Do not reimplement its Git/GitHub/artifact workflow in shell commands.

## Arguments

User provided: `$ARGUMENTS`

Accepted forms:

- empty or `<version>`: plan a release; default is the next minor version
- `status <version>`: show durable state
- `resume <version>`: inspect state, then continue after the appropriate approval
- `preview [<base>]`, `preview status <version>`, `preview resume <version>`: preview channel; see [Preview channel](#preview-channel)

## Workflow

1. Run the plan without remote mutation:

   ```bash
   python3 scripts/release.py plan [<version>] --json
   ```

2. Use `latest_tag` and `git log <latest-tag>..origin/develop --no-merges` to draft one changelog section. Include only user-visible changes and contributor credits. The section must start with `## [X.Y.Z] - YYYY-MM-DD`. Start from the entries already under `## [Unreleased]` in `CHANGELOG.md` on `origin/develop` and keep each one word for word: `prepare` moves them into the new section and refuses notes that leave one out. Write it to a temporary file.

3. Run the daemon test suite on the pinned develop SHA. A test that fails on `develop` blocks the release until it is understood: the relay E2E below exercises one path and does not cover the rest of the daemon. Run it on mac-sub2 in a release worktree of its own, detached at the pinned SHA, after the first relay E2E run of step 4 on lane B; see the schedule there. Do not check out `/Users/jinwoo/work/term-mesh` itself: another session may be working in it. Each test Mac runs one topology at a time.

   ```bash
   ssh mac-sub2 'cd /Users/jinwoo/work/term-mesh && git fetch origin && \
     git worktree add --detach /Users/jinwoo/work/release-<version> <pinned-sha> && \
     cd /Users/jinwoo/work/release-<version> && \
     test "$(git rev-parse HEAD)" = "<pinned-sha>" && \
     git diff --quiet --ignore-submodules HEAD && \
     test -z "$(git status --porcelain -- daemon Proto)" && \
     ./scripts/sync-submodules.sh && \
     ./scripts/fetch-libghostty-vt.sh >/dev/null && \
     cd daemon && cargo test --workspace --doc --locked && \
     cargo nextest run --workspace --locked'
   ssh mac-sub2 'cd /Users/jinwoo/work/term-mesh && git worktree remove --force /Users/jinwoo/work/release-<version>'
   ```

   The `test` and `git diff --quiet` checks run before any repository script and stop the chain: `HEAD` must equal the pinned SHA, no tracked file may differ, and `daemon` and `Proto` must have no untracked files. Without that the result does not describe the pinned SHA. `--locked` keeps `Cargo.lock` unchanged so the checkout stays clean for the E2E. The tests run under cargo-nextest (`cargo install --locked cargo-nextest` once on mac-sub2): it took 100 s where `cargo test --test-threads=4` took 133 s. nextest does not run doctests, so `cargo test --doc` runs them first. `daemon/.config/nextest.toml` sets the rest. It caps the run at 4 threads: at the runner's default parallelism (its CPU count, 10) PTY tests with wall-clock deadlines fail even though they pass alone, and which ones fail changes from run to run. At 4 threads the whole workspace passed three times in a row. Do not raise it to make the suite faster. It also turns fail-fast off, so one failing test does not hide the failures after it.

   Report the pinned SHA with the total passed and failed counts. If cargo fails before running tests (compile error, lockfile mismatch), that is a defect: stop.

   Any failing test stops the release until the user decides. Name every failing test with its panic message (nextest prints it under the test's `stderr`). Then rerun only those tests, three times each, on the same SHA. nextest names each failure as `FAIL [...] <binary-id> <test name>`, for example `term-meshd::bin/term-meshd monitor::tests::...`. Pass both back as a filter, with `-j 1` so each test runs truly alone:

   ```bash
   cargo nextest run --workspace --locked -j 1 -E 'binary_id(term-meshd::bin/term-meshd) & test(=<test name>)'
   cargo nextest run --workspace --locked -j 1 -E 'binary_id(term-meshd::cas_integrity) & test(=<test name>)'
   ```

   Classify each test. A test is intermittent only if it passes in all three reruns and its full-run panic was a timeout (`... before timeout`, `did not ... within`). Everything else is a defect, including any test that fails even once alone, a test whose full-run panic was an assertion on state or data (interference between tests), and any case you cannot place. A defect is fixed in a separate PR, then plan again so the pinned SHA moves. The user may release with intermittent tests. Never rerun the whole suite until it goes green.

4. Run the relay E2E suite against the pinned develop SHA. It runs every test that needs a staged remote fixture, which a plain suite run skips, through `scripts/e2e-remote.sh` (the test Mac's lock, a slot detached at the SHA, the display kept on).

   Run the checks of steps 3 and 4 on two lanes at the same time, then run the groups that need both Macs:

   | Lane | Host | Runs, in order |
   |------|------|----------------|
   | A | mac-sub | the split churn below, then the daemon update E2E below |
   | B | mac-sub2 (runner) and `root@jw11` | relay groups `linux`, `localhost`, `scrollback`, then the step 3 daemon tests |
   | After A and B | mac-sub2 (runner) and mac-sub (`--mac-peer`) | relay groups `gui`, `backpressure` |

   The `gui` and `backpressure` groups lock `--mac-peer`. When lane A holds that lock, the suite skips both groups and reports them as `locked`; it does not wait. Start them only after both lanes finish:

   ```bash
   # lane B, in parallel with lane A; the step 3 daemon tests follow on mac-sub2
   ./scripts/e2e-relay-suite.sh --runner mac-sub2 --mac-peer mac-sub --rev <pinned-sha> \
     --groups linux,localhost,scrollback \
     --receipt-dir /Users/jinwoo/.cache/term-mesh/release-receipts/<version>
   # after lanes A and B
   ./scripts/e2e-relay-suite.sh --runner mac-sub2 --mac-peer mac-sub --rev <pinned-sha> \
     --groups gui,backpressure \
     --receipt-dir /Users/jinwoo/.cache/term-mesh/release-receipts/<version>
   scp mac-sub2:/Users/jinwoo/.cache/term-mesh/release-receipts/<version>/relay.json <receipt-path>
   ```

   Do not put a second check on a lane's host while it runs. If one lane fails, the other lane keeps its result: rerun only the failed check on the same SHA.

   Two tests in it are the required gates. A SKIP of either is a failure.
   - `test_remote_project_restart_reattach.py` (linux group, Linux peer `root@jw11`) must run create → app restart/adopt → host disconnect/reconnect. It holds exact leader attachment and nonzero relay bytes for 15 seconds past each recovery boundary, and writes `relay.json`.
   - `test_peer_output_backpressure_recovery.py` (backpressure group) runs the isolated E2E app and candidate daemon on `--mac-peer` in a unique temporary fixture. The GUI app serves the profile socket and claims its paired daemon as session owner, and Project leaders run on the staged Mac daemon. The Debug peer server delays GUI loopback socket writes for the first second of output. The gate requires a queue watermark, output completion, and 15 seconds of exact remote Project leader stability, and writes `backpressure.json`.

   The other tests in the suite report regressions in remote Project, remote leader, and relay restore paths. Report any failure among them to the user, who decides whether it blocks the release. The script derives the fixture environment: do not set `TERMMESH_E2E_REMOTE_LEADER_HOST`, `_DIR` or `_HOST_PROFILE_JSON` by hand, and do not add `TERMMESH_E2E_REMOTE_FAKE_CLAUDE=1` (it answers only the lifecycle proof prompt). The Linux peer needs `~/.local/bin/claude` logged in. The suite holds `--mac-peer`'s lock while the gui and backpressure groups run, and its localhost group needs the runner to accept `ssh localhost` with its key. If the runner cannot reach the Linux peer, run the linux group from the other test Mac with `--runner`.

   Run the split churn fuzz test at its full length on the same SHA. The regular suite runs
   it at 40 cycles per workspace with a new seed each time; the release runs 220. Its first
   line ends with `(rerun: ...)`, the seed, workspace and cycle settings of that run: set all three
   to rerun a failure before you classify it. The seed alone reruns only the default 40 cycles.

   Run it on lane A:

   ```bash
   ./scripts/e2e-remote.sh run mac-sub --rev <pinned-sha> --env TERMMESH_SPLIT_2PANE_CYCLES=220 \
     -- tests_v2/test_split_cmd_d_ctrl_d_two_pane_frame_guard.py
   ```

   The runner retries a failed attempt with a new seed, so `exit=0` can hide a failure. Count the `RUN` lines in the log and report every failed attempt with its `(rerun: ...)` settings. A failed attempt blocks a stable or a preview release until you find its cause. A rerun of the same seed can pass, because a timing failure does not follow the seed. The runner copies the app debug log of each failed attempt before it retries, and prints `SAVED app debug log of failed attempt <n>: <path>`. Read that file on the test Mac, and measure the failing step until the cause is clear. If it prints `NOT SAVED`, rerun the seed and measure the failing step.

   Then run the daemon update E2E on lane A, on the same SHA. Each test relaunches the app with a different `CFBundleShortVersionString`, as an update does, and checks what happens to the daemon and its shells. The step 3 daemon tests cover a replacement the daemon does by itself (`live_upgrade.rs`); only these tests cover the app's choice to replace, keep or stop a running daemon on update. On 2026-12-20 that choice stopped a daemon and ended its 27 shells.

   ```bash
   ./scripts/e2e-remote.sh run mac-sub --rev <pinned-sha> -- --keep-going \
     tests_v2/test_daemon_update_keeps_split_shells.py \
     tests_v2/test_daemon_update_keeps_every_window_shell.py \
     tests_v2/test_daemon_replace_keeps_used_declared_shell_counted.py \
     tests_v2/test_daemon_update_refused_keeps_running_daemon.py
   ```

   All four must pass. A FAIL or a SKIP of any of them blocks a stable or a preview release until you find its cause. The runner retries a failed attempt up to three times, so a `passed` summary can hide a failure: count the `RUN` lines of each test and report every failed attempt. `--keep-going` runs the other tests after a failure, so one run reports all four.

5. Show the version, pinned develop SHA, changelog, relay receipt, and prepare effects: merge `develop→main`, create/push the release branch, and open the release PR. Ask one explicit confirmation. On approval:

   ```bash
   python3 scripts/release.py prepare <version> --notes-file <temp-file> --relay-e2e-receipt <receipt-path> --yes --json
   ```

6. Report gates and the release PR receipt. Show publish effects: squash merge, exact merge-SHA tag, Release build, dSYM, DMG, GitHub/Linux assets, Homebrew cask, develop resync, and cleanup. Ask one explicit confirmation. On approval:

   ```bash
   python3 scripts/release.py publish <version> --yes --json
   ```

7. On failure, report the JSON error and last completed receipt. Do not improvise raw Git recovery. Fix the stated blocker, then rerun:

   ```bash
   python3 scripts/release.py resume <version> --yes --json
   ```

8. Completion requires `state: complete`, matching `main`/`develop`/tag SHAs, the pinned relay E2E receipt, and all required assets in the `verify` receipt. The release summary must also state the step 3 daemon test result and the daemon update E2E result for the pinned SHA, or that the user waived them; `scripts/release.py` records neither.

9. `cleanup` runs last and reclaims the release checkouts under `~/.cache/term-mesh/release-worktrees` plus the local `chore/release-v*` branches. It is destructive: `git worktree remove --force` discards whatever is in the tree, and `git branch -D` is required because the squash merge leaves the branch unreachable from `main`.

   It claims a version only when that version's own release is settled — the current one, or an older one whose tag shipped, whose lock is free, and whose receipt has `verify` completed. An abandoned or still-running release keeps its checkout, and a branch is deleted only when its tip still equals the commit its own `release_metadata` receipt recorded.

   Because it runs after the release is provably complete, cleanup never fails it: anything it could not reclaim is printed to stderr and recorded in the receipt as `failed_worktrees` / `failed_branches`. Check those before assuming the disk was freed.

   `--keep-worktrees` on publish or resume leaves every claimed checkout in place. For this version's own checkouts the opt-out persists: it drops a `.keep-<name>` sidecar beside each one that later releases honor, listed in the receipt as `kept`. Older checkouts are only deferred to the next release (`deferred`), so keeping one debugging tree does not pin the whole cache. `git worktree lock` is the permanent opt-out for any checkout; delete the sidecar or unlock to hand it back.

## Status

```bash
python3 scripts/release.py status <version> --json
```

`status`, `publish`, and `resume` read the remote before they read the receipt.
A stage the remote already finished is adopted with its evidence and listed in
`reconciled`. A stage that stopped mid-run is listed in `interrupted`; it is not
work in flight. Read these four fields before you act:

- `reconciled`: stages adopted from remote state, with the fact that proved each
- `interrupted`: stages that stopped mid-run and will start again
- `mismatched`: remote state that contradicts the receipt. Resolve each one before resume.
- `unread_remote_facts`: facts `gh` or `git` could not read. Reconciliation skipped them, so a stage can look pending when it is not.

Reconciliation never adopts `release_build`, `dsym`, or `dmg`. Homebrew
publishes the DMG checksum, so a DMG with no local receipt is rebuilt from the
pinned release commit and replaces the published asset.

Never edit receipts manually. Use `plan <version> --reset` only before remote mutation when the pinned candidate must intentionally be replaced, and explain why first.

## Preview channel

A preview ships the current `origin/develop` to users of the `term-mesh@preview` cask. Run it through `scripts/release_preview.py`. It shares receipts, locks, and build checks with `scripts/release.py`.

A preview has these properties:

- The version is `X.Y.Z-preview.N`. `X.Y.Z` is the next stable version (default: the next minor). `N` counts up from the tags and receipts of that base.
- The script adds one commit on top of the pinned develop SHA. The commit sets the Xcode and Cargo versions to the preview version. Only the tag points at it, so `develop` and `main` keep plain `X.Y.Z` versions. The tag is pushed after the DMG is built, because a public tag cannot be moved.
- The GitHub Release is a prerelease with the DMG only. `release-linux.yml` skips `v*-preview*` tags, and `releases/latest` keeps pointing at stable.
- Only `Casks/term-mesh@preview.rb` moves. `CHANGELOG.md`, `main`, and `develop` do not change.
- A stable release also moves the preview cask to the stable version when preview is older. Preview users never sit below stable.

Steps:

1. Plan without remote mutation:

   ```bash
   python3 scripts/release_preview.py plan [<base>] --json
   ```

   If a preview of that base is unfinished, plan returns it instead of a new number. Add `--reset` to replace its pinned SHA. Reset refuses after a step has started.

2. Write short user-facing notes for the prerelease body to a temporary file. Do not edit `CHANGELOG.md`. The stable release lists these changes later.

3. Run the same daemon test suite, relay E2E, split churn and daemon update E2E as a stable release, on the pinned develop SHA. The relay E2E receipt is required when the change set since the latest stable tag touches the relay paths.

4. Show the version, the pinned SHA, and the notes, and get approval. Then publish:

   ```bash
   python3 scripts/release_preview.py publish <version> --notes-file <temp-file> [--relay-e2e-receipt <receipt-path>] --yes --json
   ```

5. On failure, fix the blocker and rerun the same `publish` command. The receipt keeps the notes. `status`:

   ```bash
   python3 scripts/release_preview.py status <version> --json
   ```

Completion requires `state: complete`. The `verify` receipt must show a published prerelease and a `latest_stable` that is not the preview tag.
