#!/usr/bin/env bash
# Run the socket E2E runner on a test Mac from a dedicated checkout.
#
# Each test Mac keeps ~/work/e2e, apart from any clone someone develops in:
#
#   ~/work/e2e/term-mesh.git   bare repository; receives pushes, never edited
#   ~/work/e2e/ghostty.git     full ghostty clone for `submodule --reference`
#   ~/work/e2e/slot-1          worktree at a fixed path, switched per run
#   ~/work/e2e/dd/slot-1       its DerivedData
#   ~/work/e2e/runs/<run-id>   log and metadata of each run
#   ~/work/e2e/lock            the e2e run lock (a directory)
#
# The slot path never changes because Xcode records absolute source paths: a
# new path rebuilds the app from scratch (72 s on an M1 Pro) where the same
# path rebuilds only what changed.
#
# The commit under test is pushed straight to the Mac, so a branch does not
# have to reach GitHub first, and the run records the exact SHA it tested.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  scripts/e2e-remote.sh setup  <host>
  scripts/e2e-remote.sh run    <host> [--rev <rev> | --dirty] [--prebuilt] [--hold <min>] [--no-awake] [--env KEY=VALUE ...] [-- <runner args>]
  scripts/e2e-remote.sh split  <host>,<host>[,...] [--rev <rev> | --dirty] [--prebuilt] [--hold <min>] [--no-awake] [-- <runner args>]
  scripts/e2e-remote.sh status <host>
  scripts/e2e-remote.sh unlock <host> <run-id>
  scripts/e2e-remote.sh clean  <host> [--days <n>]

run      Push the commit, take the Mac's e2e run lock, switch slot-1 to the commit,
         and run scripts/run-tests-v2.sh there with <runner args>.
         --rev    commit to test (default: HEAD)
         --dirty  test HEAD plus uncommitted changes to tracked files
                  (`git stash create`; untracked files are not included)
         --prebuilt  build the app, CLI and daemon on this Mac from the
                  current checkout and send them, so the test Mac only runs
                  tests. Works for HEAD (clean) or --dirty.
         --hold   minutes after which another run may treat the e2e run lock as
                  stale (default: 120)
         --no-awake  do not wrap the runner in scripts/awake-run.sh. By
                  default it keeps the display on while the runner runs: the
                  app is not drawn on a locked or dark screen, so runs failed
                  midway. The display is left on after the run, since
                  turning it off locks the test Mac even with its screen
                  lock off. A run refuses to start on a locked screen
                  (exit 75).
                  (--awake is still accepted and changes nothing.)
         Keychain check: exit 76 before the runner or 77 after it if the
         test Mac does not return a successful response.
         --env    export KEY=VALUE to the runner on the test Mac; repeat
                  for more. Only TERMMESH_E2E_*, TERMMESH_PEER_* and
                  TERMMESH_SPLIT_* keys are accepted. When it is not given, TERMMESH_E2E_CANDIDATE_SHA
                  is set to the tested commit, so a staged remote fixture
                  builds the same commit.

split    Run one suite across several test Macs at once: the i-th of n hosts
         runs the runner with --shard i/n. With --prebuilt the build happens
         once here and goes to every host. Each host's output goes to its
         own log; the exit status is non-zero when any host failed. Add
         --keep-going to the runner args to see every failure.
unlock   Remove the e2e run lock for <run-id>, after checking that run has ended.
clean    Delete runs and refs/e2e/* older than <n> days (default: 7).
EOF
}

ROOT="work/e2e"   # relative to the remote home
SLOT="slot-1"     # run-tests-v2.sh shares one bundle id per Mac: one slot

die() { echo "e2e-remote: $*" >&2; exit 1; }

remote() {
  local host="$1"
  shift
  # ssh joins its arguments with spaces into one remote command line, so an
  # argument holding spaces (the runner args) would split and shift the rest.
  ssh -o BatchMode=yes -o ConnectTimeout=10 "$host" "$(printf '%q ' "$@")"
}

cmd_setup() {
  local host="$1"
  local ghostty_url
  ghostty_url=$(git config -f .gitmodules --get submodule.ghostty.url)
  remote "$host" bash -s -- "$ROOT" "$ghostty_url" <<'REMOTE'
set -euo pipefail
root="$HOME/$1"; ghostty_url="$2"
mkdir -p "$root/runs" "$root/dd"
if [ ! -d "$root/term-mesh.git" ]; then
  git init -q --bare "$root/term-mesh.git"
  echo "created $root/term-mesh.git"
fi
if [ ! -d "$root/ghostty.git" ]; then
  git clone -q --bare "$ghostty_url" "$root/ghostty.git"
  echo "created $root/ghostty.git"
fi
echo "ready: $root"
REMOTE
}

# The GhosttyKit build the commit pins must already be in the Mac's cache;
# the runner stops without it. Copy this Mac's build when the test Mac lacks
# it. libghostty-vt is fetched by the runner itself; a SHA that CI has not
# published yet is copied here the same way.
# The file a complete cache of each kind holds last; a directory without it
# is a copy or a build that stopped early.
cache_marker() {
  case "$1" in
    ghosttykit) echo "GhosttyKit.xcframework/macos-arm64_x86_64/ghostty-internal.a" ;;
    libghostty-vt) echo "aarch64-macos/lib/libghostty-vt.a" ;;
  esac
}

sync_caches() {
  local host="$1" ghostty_sha="$2" kind
  for kind in ghosttykit libghostty-vt; do
    local dir=".cache/term-mesh/$kind/$ghostty_sha" marker
    marker=$(cache_marker "$kind")
    if remote "$host" test -f "$dir/$marker"; then
      continue
    fi
    if [ -f "$HOME/$dir/$marker" ]; then
      echo "== copy $kind $ghostty_sha to $host =="
      # The copy lands under a name of its own and replaces the cache only
      # when complete: a copy cut short is never taken for the cache, and two
      # runs copying at once do not delete each other's copy.
      local partial
      partial="$dir.partial.$(hostname -s).$$"
      remote "$host" mkdir -p ".cache/term-mesh/$kind"
      # A copy cut short leaves its directory behind under a name no later
      # run reuses. One untouched for a day belongs to no running copy.
      remote "$host" find ".cache/term-mesh/$kind" -maxdepth 1 -type d \
        -name '*.partial.*' -mtime +0 -exec rm -rf {} +
      rsync -a "$HOME/$dir/" "$host:$partial/"
      # Another run may finish its copy first; then its cache stands and
      # this copy is dropped. Only a cache without its last file is removed.
      remote "$host" bash -c '
        if [ ! -f "$1/$3" ]; then
          rm -rf "$1"
          mv "$2" "$1" 2>/dev/null || true
        fi
        # mv moves into a directory that another run put there meanwhile.
        rm -rf "$2" "$1/${2##*/}"
        [ -f "$1/$3" ]
      ' _ "$dir" "$partial" "$marker"
    elif [ "$kind" = ghosttykit ]; then
      die "no GhosttyKit for ghostty $ghostty_sha here or on $host; run ./scripts/setup.sh at that commit first"
    fi
  done
}

cmd_run() {
  local host="$1"
  shift
  local rev="HEAD" dirty=0 hold=120 awake=1 prebuilt=0 built=""
  local env_pairs=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --rev) rev="${2:?--rev needs a value}"; shift 2 ;;
      --env)
        case "${2:?--env needs KEY=VALUE}" in
          TERMMESH_E2E_*=*|TERMMESH_PEER_*=*|TERMMESH_SPLIT_*=*) ;;
          *) die "--env accepts TERMMESH_E2E_*, TERMMESH_PEER_* or TERMMESH_SPLIT_* keys: $2" ;;
        esac
        case "${2%%=*}" in *[!A-Z0-9_]*) die "--env key must be A-Z, 0-9 and _: $2" ;; esac
        env_pairs+=("$2"); shift 2 ;;
      --dirty) dirty=1; shift ;;
      --hold) hold="${2:?--hold needs minutes}"; shift 2 ;;
      --awake) awake=1; shift ;;
      --no-awake) awake=0; shift ;;
      --prebuilt) prebuilt=1; shift ;;
      # Internal, from `split`: a build of --rev already made by build_here.
      --built) built="${2:?}"; prebuilt=1; shift 2 ;;
      --) shift; break ;;
      *) die "unknown option: $1" ;;
    esac
  done
  case "$hold" in ''|*[!0-9]*) die "--hold must be whole minutes" ;; esac

  local sha
  if [ "$dirty" = 1 ]; then
    sha=$(git stash create)
    [ -n "$sha" ] || sha=$(git rev-parse HEAD)
  else
    sha=$(git rev-parse --verify "$rev^{commit}")
  fi
  local ghostty_sha run_id
  ghostty_sha=$(git rev-parse "$sha:ghostty")
  run_id="$(date +%Y%m%d-%H%M%S)-${sha:0:9}"

  if [ "$prebuilt" = 1 ] && [ -z "$built" ]; then
    check_buildable "$sha" "$dirty"
  fi

  remote "$host" test -d "$ROOT/term-mesh.git" || die "$host has no $ROOT; run: $0 setup $host"
  echo "== push ${sha:0:9} to $host as refs/e2e/$run_id =="
  git push -q "$host:$ROOT/term-mesh.git" "$sha:refs/e2e/$run_id"
  sync_caches "$host" "$ghostty_sha"
  if [ "$prebuilt" = 1 ]; then
    [ -n "$built" ] || { build_here "$sha"; built="$BUILT_DD"; }
    send_build "$host" "$run_id" "$built"
  fi

  local runner_args=""
  if [ $# -gt 0 ]; then
    runner_args=$(printf '%q ' "$@")
  fi
  local env_args="" pair has_candidate=0
  for pair in ${env_pairs[@]+"${env_pairs[@]}"}; do
    [ "${pair%%=*}" = TERMMESH_E2E_CANDIDATE_SHA ] && has_candidate=1
  done
  [ "$has_candidate" = 1 ] || env_pairs+=("TERMMESH_E2E_CANDIDATE_SHA=$sha")
  env_args=$(printf '%q ' "${env_pairs[@]}")
  local origin
  origin="$(hostname -s):$(pwd)"

  # The e2e run lock is a directory because mkdir is atomic. It is released by the
  # remote side on exit; a run killed with SIGKILL or a dropped connection
  # leaves it behind, and `unlock` removes it once that run is gone.
  remote "$host" bash -s -- "$ROOT" "$SLOT" "$run_id" "$sha" "$ghostty_sha" "$hold" "$awake" "$origin" "$runner_args" "$prebuilt" "$env_args" <<'REMOTE'
set -euo pipefail
root="$HOME/$1"; slot="$2"; run_id="$3"; sha="$4"; ghostty_sha="$5"
hold="$6"; awake="$7"; origin="$8"; runner_args="$9"; prebuilt="${10}"; env_args="${11}"
lock="$root/lock"; run_dir="$root/runs/$run_id"; slot_dir="$root/$slot"

readonly KEYCHAIN_TIMEOUT_SECONDS=8
readonly KEYCHAIN_PRECHECK_FAILED=76
readonly KEYCHAIN_POSTCHECK_FAILED=77

keychain_probe() {
  /usr/bin/perl -e '
    my $seconds = shift @ARGV;
    my $pid = fork();
    exit 1 unless defined $pid;
    if ($pid == 0) {
      exec @ARGV or exit 1;
    }
    $SIG{ALRM} = sub { kill "KILL", $pid; exit 124; };
    alarm $seconds;
    exit(waitpid($pid, 0) == $pid && $? == 0 ? 0 : 1);
  ' "$KEYCHAIN_TIMEOUT_SECONDS" "$@"
}

login_keychain_status() {
  local login login_path_pattern='^[[:space:]]*"([^"]+)"[[:space:]]*$'
  [ "$(/bin/launchctl managername)" = Aqua ] || return 1
  login=$(keychain_probe /usr/bin/security login-keychain) || return 1
  [[ "$login" =~ $login_path_pattern ]] || return 1
  keychain_probe /usr/bin/swift - "${BASH_REMATCH[1]}" <<'SWIFT'
import Darwin
import Security

guard SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { exit(1) }
var keychain: SecKeychain?
guard CommandLine.arguments.count == 2,
      SecKeychainOpen(CommandLine.arguments[1], &keychain) == errSecSuccess,
      let keychain else { exit(1) }
var status: SecKeychainStatus = 0
guard SecKeychainGetStatus(keychain, &status) == errSecSuccess else { exit(1) }
print(status & SecKeychainStatus(kSecUnlockStateStatus) == 0 ? "locked" : "unlocked")
SWIFT
}

gui_login_keychain_status() (
  local uid domain label probe_dir deadline status
  uid=$(/usr/bin/id -u) || return 1
  [ "$(/usr/bin/stat -f %u /dev/console)" = "$uid" ] || return 1
  domain="gui/$uid"
  label="com.termmesh.e2e.keychain.$(/usr/bin/uuidgen)" || return 1
  probe_dir=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/termmesh-keychain.XXXXXX") || return 1
  trap 'keychain_probe /bin/launchctl bootout "$domain/$label" >/dev/null 2>&1 || true; rm -rf "$probe_dir"' EXIT

  # asuser from SSH can fail to enter the Aqua audit session. A one-shot job
  # in the GUI bootstrap domain runs both lookups in that session.
  {
    printf 'KEYCHAIN_TIMEOUT_SECONDS=%s\n' "$KEYCHAIN_TIMEOUT_SECONDS"
    declare -f keychain_probe login_keychain_status
    echo login_keychain_status
  } > "$probe_dir/probe.sh" || return 1

  local plist="$probe_dir/probe.plist"
  /usr/bin/plutil -create xml1 "$plist" &&
    /usr/bin/plutil -insert Label -string "$label" "$plist" &&
    /usr/bin/plutil -insert RunAtLoad -bool YES "$plist" &&
    /usr/bin/plutil -insert ProgramArguments -json '["/bin/bash"]' "$plist" &&
    /usr/bin/plutil -insert ProgramArguments.1 -string "$probe_dir/probe.sh" "$plist" &&
    /usr/bin/plutil -insert StandardOutPath -string "$probe_dir/status" "$plist" &&
    /usr/bin/plutil -insert StandardErrorPath -string /dev/null "$plist" || return 1

  keychain_probe /bin/launchctl bootstrap "$domain" "$plist" || return 1
  deadline=$((SECONDS + KEYCHAIN_TIMEOUT_SECONDS))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if [ -f "$probe_dir/status" ] && IFS= read -r status < "$probe_dir/status"; then
      printf '%s\n' "$status"
      return 0
    fi
    /bin/sleep 0.2
  done
  return 1
)

check_login_keychain_lock() {
  local status
  status=$(gui_login_keychain_status 2>/dev/null) || return 0
  if [ "$status" = locked ]; then
    echo "KEYCHAIN: $(date '+%Y-%m-%d %H:%M:%S %Z') $(hostname -s) run=$run_id: login keychain is locked in the GUI session. Continuing the E2E run."
  fi
}

report_keychain_failure() {
  echo "KEYCHAIN: $(date '+%Y-%m-%d %H:%M:%S %Z') $(hostname -s) run=$run_id: $1"
  echo "KEYCHAIN: SecurityAgent PID and elapsed time:"
  /bin/ps -axo pid=,etime=,comm= | awk '
    $NF ~ /(^|\/)SecurityAgent$/ {
      printf "KEYCHAIN:   PID %s, elapsed %s\n", $1, $2;
      found = 1
    }
    END { if (!found) print "KEYCHAIN:   SecurityAgent process not found" }
  ' || true
  echo "KEYCHAIN: Enter the Keychain password via Screen Sharing."
  echo "KEYCHAIN: If that fails, an operator can run sudo kill -9 <securityd pid> on this test Mac, then authenticate to Keychain again."
}

if ! mkdir "$lock" 2>/dev/null; then
  echo "e2e-remote: $(hostname -s) e2e run lock is held by another run:" >&2
  cat "$lock/owner" 2>/dev/null >&2 || echo "  (no owner file)" >&2
  now=$(date +%s); expires=$(sed -n 's/^expires=//p' "$lock/owner" 2>/dev/null || echo 0)
  if [ "${expires:-0}" -lt "$now" ]; then
    echo "e2e-remote: the e2e run lock is past its hold time; check the run, then: scripts/e2e-remote.sh unlock <host> <run-id>" >&2
  fi
  exit 75
fi
trap 'rm -rf "$lock"' EXIT
cat > "$lock/owner" <<OWNER
run_id=$run_id
sha=$sha
origin=$origin
pid=$$
started=$(date +%s)
expires=$(( $(date +%s) + hold * 60 ))
OWNER

mkdir -p "$run_dir"
printf 'run_id=%s\nsha=%s\norigin=%s\nargs=%s\nenv=%s\n' "$run_id" "$sha" "$origin" "$runner_args" "$env_args" > "$run_dir/meta"
if ! keychain_probe /usr/bin/security list-keychains > /dev/null 2>&1; then
  report_keychain_failure "Keychain check failed before the run (timeout: ${KEYCHAIN_TIMEOUT_SECONDS}s). Build and tests skipped." \
    | tee -a "$run_dir/log" >&2
  echo "status=$KEYCHAIN_PRECHECK_FAILED" >> "$run_dir/meta"
  exit "$KEYCHAIN_PRECHECK_FAILED"
fi

check_login_keychain_lock | tee "$run_dir/keychain-preflight.log" >&2

git_dir="$root/term-mesh.git"
if [ ! -d "$slot_dir" ]; then
  git -C "$git_dir" worktree add -q --detach "$slot_dir" "$sha"
else
  git -C "$slot_dir" checkout -q --detach -f "$sha"
  # Untracked leftovers of the previous commit go; ignored build output such
  # as daemon/target stays so cargo builds incrementally.
  git -C "$slot_dir" clean -q -ffd
fi
if ! git -C "$root/ghostty.git" cat-file -e "$ghostty_sha^{commit}" 2>/dev/null; then
  git -C "$root/ghostty.git" fetch -q origin "$ghostty_sha"
fi
git -C "$slot_dir" -c protocol.file.allow=always submodule update -q --init --reference "$root/ghostty.git" ghostty
ln -sfn "$HOME/.cache/term-mesh/ghosttykit/$ghostty_sha/GhosttyKit.xcframework" "$slot_dir/GhosttyKit.xcframework"

dd="$root/dd/$slot"
rm -f "$dd/prebuilt-sha"
if [ "$prebuilt" = 1 ]; then
  # Sent into this run's own directory before the e2e run lock was taken, so a run
  # waiting for the e2e run lock never overwrote the files of the run holding it.
  products="$dd/Build/Products/Debug"
  mkdir -p "$products" "$slot_dir/daemon/target/release"
  rsync -a --delete "$run_dir/prebuilt/term-mesh DEV.app" "$products/"
  cp "$run_dir/prebuilt/term-mesh" "$products/term-mesh"
  cp "$run_dir"/prebuilt/bin/* "$slot_dir/daemon/target/release/"
  echo "$sha" > "$dd/prebuilt-sha"
  rm -rf "$run_dir/prebuilt"
  export TERMMESH_E2E_PREBUILT=1
fi

cd "$slot_dir"
export TERMMESH_E2E_DERIVED_DATA_PATH="$dd"
runner=(./scripts/run-tests-v2.sh)
if [ "$awake" = 1 ] && [ ! -x scripts/awake-run.sh ]; then
  echo "e2e-remote: ${sha:0:9} has no scripts/awake-run.sh; running without it, so the display may turn off" >&2
elif [ "$awake" = 1 ]; then
  runner=(./scripts/awake-run.sh -- ./scripts/run-tests-v2.sh)
fi
echo "== $(hostname -s) $slot at ${sha:0:9}; log: $run_dir/log =="
# The runner writes only to the log; tail streams it over ssh. When the runner
# wrote to the ssh pipe itself, a dropped connection killed it with SIGPIPE in
# the middle of a test, before its cleanup, and left its app running. Now a
# dropped connection ends tail, and the runner gets TERM, which it cleans up
# after.
set +e
: > "$run_dir/log"
# stdin is this script (bash -s); neither child may read it.
eval "set -- $env_args"
for pair in "$@"; do export "$pair"; done
eval "set -- $runner_args"
"${runner[@]}" "$@" > "$run_dir/log" 2>&1 < /dev/null &
runner_pid=$!
tail -n +1 -f "$run_dir/log" < /dev/null &
tail_pid=$!
trap 'kill -TERM "$runner_pid" 2>/dev/null' HUP INT TERM
while kill -0 "$runner_pid" 2>/dev/null; do
  if ! kill -0 "$tail_pid" 2>/dev/null; then
    kill -TERM "$runner_pid" 2>/dev/null
  fi
  sleep 2
done
wait "$runner_pid"
runner_status=$?
status=$runner_status
sleep 1
kill "$tail_pid" 2>/dev/null
wait "$tail_pid" 2>/dev/null
set -e
if ! keychain_probe /usr/bin/security list-keychains > /dev/null 2>&1; then
  report_keychain_failure "*** Keychain stopped responding during this run. Runner exit status: $runner_status. ***" \
    | tee -a "$run_dir/log" >&2
  status=$KEYCHAIN_POSTCHECK_FAILED
fi
printf 'runner_status=%s\nstatus=%s\n' "$runner_status" "$status" >> "$run_dir/meta"
echo "== $run_id finished with status $status =="
exit "$status"
REMOTE
}

# --prebuilt builds the files on disk, so they must be exactly the commit.
# Paths whose untracked files a --dirty build would compile or run but
# `git stash create` leaves out of the commit the test Mac checks out.
BUILD_PATHS=(Sources Resources daemon vendor scripts tests_v2 GhosttyTabs.xcodeproj)

check_no_untracked_inputs() {
  local untracked
  untracked=$(git ls-files --others --exclude-standard -- "${BUILD_PATHS[@]}")
  [ -z "$untracked" ] || die "--prebuilt: these untracked files would be built here but are not in the commit sent; add or remove them:
$untracked"
}

check_buildable() {
  local sha="$1" dirty="$2"
  check_no_untracked_inputs
  [ "$dirty" = 1 ] && return 0
  [ "$sha" = "$(git rev-parse HEAD)" ] || die "--prebuilt builds this checkout; it cannot build another --rev"
  # xcodebuild rewrites Package.resolved on every build, here and on the test
  # Mac alike, and the file is never committed.
  git diff --quiet HEAD -- . ':(exclude)GhosttyTabs.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved' \
    || die "--prebuilt: the checkout has uncommitted changes; commit them or add --dirty"
}

# Build the app, CLI and daemon from this checkout. The test Mac then spends
# no time compiling: an M1 Pro takes 72 s for a cold app build where an M4
# Max takes 48 s, and the build here stays warm across runs to any test Mac.
# Sets BUILT_DD.
build_here() {
  local sha="$1" key dd status scheme
  key=$(pwd | shasum | cut -c1-12)
  dd="$HOME/Library/Caches/term-mesh/e2e-prebuilt/$key"
  mkdir -p "$dd"
  echo "== build here (DerivedData $dd) =="
  ./scripts/generate-build-info.sh
  ./scripts/fetch-libghostty-vt.sh >/dev/null
  (cd daemon && cargo build --release -q) > "$dd.cargo.log" 2>&1 &
  local cargo_pid=$!
  status=0
  for scheme in term-mesh term-mesh-cli; do
    xcodebuild -project GhosttyTabs.xcodeproj -scheme "$scheme" -configuration Debug \
      -destination platform=macOS -derivedDataPath "$dd" \
      -clonedSourcePackagesDirPath "$HOME/Library/Caches/term-mesh/SourcePackages" \
      build > "$dd.$scheme.log" 2>&1 || { status=$?; break; }
  done
  wait "$cargo_pid" || { tail -n 20 "$dd.cargo.log" >&2; die "daemon build failed (log: $dd.cargo.log)"; }
  [ "$status" = 0 ] || { grep -E 'error:' "$dd.$scheme.log" | head -n 20 >&2; die "xcodebuild $scheme failed (log: $dd.$scheme.log)"; }
  # A file edited while the build ran would make the build differ from the
  # commit the test Mac checks out.
  git diff --quiet "$sha" -- . ':(exclude)GhosttyTabs.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved' \
    || die "the checkout changed during the build; run again"
  check_no_untracked_inputs
  BUILT_DD="$dd"
}

# Send a build_here result into the run's directory on <host>. The remote
# side moves it into the slot only after it holds the e2e run lock.
send_build() {
  local host="$1" run_id="$2" dd="$3"
  local products="$dd/Build/Products/Debug"
  local bins=() bin
  for bin in term-meshd term-mesh-run tm-agent term-mesh-peer-relay tm-agent-bridge term-mesh-cli; do
    [ -x "daemon/target/release/$bin" ] && bins+=("daemon/target/release/$bin")
  done
  echo "== send build to $host =="
  local dest="$ROOT/runs/$run_id/prebuilt"
  remote "$host" mkdir -p "$dest/bin"
  rsync -a -s "$products/term-mesh DEV.app" "$products/term-mesh" "$host:$dest/"
  rsync -a "${bins[@]}" "$host:$dest/bin/"
}

cmd_split() {
  local hosts_csv="$1"
  shift
  local rev="HEAD" dirty=0 prebuilt=0 pass=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --rev) rev="${2:?--rev needs a value}"; shift 2 ;;
      --dirty) dirty=1; shift ;;
      --prebuilt) prebuilt=1; shift ;;
      --hold) pass+=(--hold "${2:?--hold needs minutes}"); shift 2 ;;
      --awake) pass+=(--awake); shift ;;
      --no-awake) pass+=(--no-awake); shift ;;
      --) shift; break ;;
      *) die "unknown option: $1" ;;
    esac
  done
  local hosts=()
  IFS=',' read -r -a hosts <<< "$hosts_csv"
  local n=${#hosts[@]}
  [ "$n" -ge 2 ] || die "split needs at least two hosts, comma-separated"

  local sha
  if [ "$dirty" = 1 ]; then
    sha=$(git stash create)
    [ -n "$sha" ] || sha=$(git rev-parse HEAD)
  else
    sha=$(git rev-parse --verify "$rev^{commit}")
  fi
  if [ "$prebuilt" = 1 ]; then
    check_buildable "$sha" "$dirty"
    build_here "$sha"
    pass+=(--built "$BUILT_DD")
  fi

  local logs
  logs=$(mktemp -d "${TMPDIR:-/tmp}/e2e-split.XXXXXX")
  echo "== split ${sha:0:9} across ${hosts[*]}; logs in $logs =="
  local pids=() i=0 host
  for host in "${hosts[@]}"; do
    i=$((i + 1))
    "$0" run "$host" --rev "$sha" ${pass[@]+"${pass[@]}"} -- "$@" --shard "$i/$n" > "$logs/$host.log" 2>&1 &
    pids+=($!)
  done
  local rc=0 st
  i=0
  for host in "${hosts[@]}"; do
    st=0
    wait "${pids[$i]}" || st=$?
    i=$((i + 1))
    [ "$st" = 0 ] || rc=1
    echo "-- $host: status $st"
    grep -E '^(shard |passed:|failed:|skipped:|KEYCHAIN:|FAIL)' "$logs/$host.log" | sed 's/^/   /' || true
  done
  return "$rc"
}

cmd_status() {
  local host="$1"
  remote "$host" bash -s -- "$ROOT" "$SLOT" <<'REMOTE'
root="$HOME/$1"; slot="$2"
[ -d "$root/term-mesh.git" ] || { echo "not set up: $root"; exit 1; }
if [ -d "$root/lock" ]; then
  echo "e2e run lock: held"; sed 's/^/  /' "$root/lock/owner" 2>/dev/null
else
  echo "e2e run lock: free"
fi
if [ -d "$root/$slot" ]; then
  echo "$slot: $(git -C "$root/$slot" rev-parse --short=9 HEAD)"
fi
echo "refs/e2e: $(git -C "$root/term-mesh.git" for-each-ref refs/e2e | wc -l | tr -d ' ')"
echo "last runs:"
ls -1t "$root/runs" 2>/dev/null | head -5 | while read -r r; do
  echo "  $r $(sed -n 's/^status=//p' "$root/runs/$r/meta" 2>/dev/null || echo running?)"
done
du -sh "$root" 2>/dev/null | sed 's/^/size: /'
REMOTE
}

cmd_unlock() {
  local host="$1" run_id="${2:?unlock needs the run-id shown in the e2e run lock}"
  remote "$host" bash -s -- "$ROOT" "$run_id" <<'REMOTE'
set -euo pipefail
root="$HOME/$1"; run_id="$2"; lock="$root/lock"
[ -d "$lock" ] || { echo "e2e run lock is already free"; exit 0; }
held=$(sed -n 's/^run_id=//p' "$lock/owner" 2>/dev/null || true)
[ "$held" = "$run_id" ] || { echo "e2e run lock is held by '$held', not '$run_id'" >&2; exit 1; }
pid=$(sed -n 's/^pid=//p' "$lock/owner")
# ps, not kill -0: kill -0 fails with EPERM on another user's process, which
# would read a live run as gone.
if [ -n "$pid" ] && ps -p "$pid" >/dev/null 2>&1; then
  echo "run $run_id is still running as pid $pid; e2e run lock stays held" >&2
  exit 1
fi
rm -rf "$lock"
echo "released the e2e run lock for $run_id"
REMOTE
}

cmd_clean() {
  local host="$1"
  shift
  local days=7
  if [ "${1:-}" = "--days" ]; then days="${2:?--days needs a number}"; fi
  case "$days" in ''|*[!0-9]*) die "--days must be a whole number" ;; esac
  remote "$host" bash -s -- "$ROOT" "$days" <<'REMOTE'
set -euo pipefail
root="$HOME/$1"; days="$2"
cutoff=$(date -v-"${days}"d +%Y%m%d)
removed=0
while read -r ref; do
  stamp="${ref#refs/e2e/}"; stamp="${stamp%%-*}"
  if [ "$stamp" -lt "$cutoff" ] 2>/dev/null; then
    git -C "$root/term-mesh.git" update-ref -d "$ref"; removed=$((removed + 1))
  fi
done < <(git -C "$root/term-mesh.git" for-each-ref --format='%(refname)' refs/e2e)
find "$root/runs" -mindepth 1 -maxdepth 1 -type d -mtime +"$days" -exec rm -rf {} +
git -C "$root/term-mesh.git" gc -q --auto
echo "removed $removed refs older than $days days"
REMOTE
}

cd "$(dirname "$0")/.."
[ $# -ge 2 ] || { usage; exit 2; }
sub="$1"; shift
case "$sub" in
  setup) cmd_setup "$@" ;;
  run) cmd_run "$@" ;;
  split) cmd_split "$@" ;;
  status) cmd_status "$@" ;;
  unlock) cmd_unlock "$@" ;;
  clean) cmd_clean "$@" ;;
  -h|--help) usage ;;
  *) usage; exit 2 ;;
esac
