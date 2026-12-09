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
#   ~/work/e2e/lock            the run that holds the Mac (a directory)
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
  scripts/e2e-remote.sh run    <host> [--rev <rev> | --dirty] [--prebuilt] [--hold <min>] [--awake] [-- <runner args>]
  scripts/e2e-remote.sh status <host>
  scripts/e2e-remote.sh unlock <host> <run-id>
  scripts/e2e-remote.sh clean  <host> [--days <n>]

run      Push the commit, take the Mac's lock, switch slot-1 to the commit,
         and run scripts/run-tests-v2.sh there with <runner args>.
         --rev    commit to test (default: HEAD)
         --dirty  test HEAD plus uncommitted changes to tracked files
                  (`git stash create`; untracked files are not included)
         --prebuilt  build the app, CLI and daemon on this Mac from the
                  current checkout and send them, so the test Mac only runs
                  tests. Works for HEAD (clean) or --dirty.
         --hold   minutes after which another run may treat the lock as
                  stale (default: 120)
         --awake  wrap the runner in scripts/awake-run.sh (pixel tests)
unlock   Remove the lock of <run-id>, after checking that run has ended.
clean    Delete runs and refs/e2e/* older than <n> days (default: 7).
EOF
}

ROOT="work/e2e"   # relative to the remote home
SLOT="slot-1"     # run-tests-v2.sh shares one bundle id per Mac: one slot

die() { echo "e2e-remote: $*" >&2; exit 1; }

remote() {
  local host="$1"
  shift
  ssh -o BatchMode=yes -o ConnectTimeout=10 "$host" "$@"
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
sync_caches() {
  local host="$1" ghostty_sha="$2" kind
  for kind in ghosttykit libghostty-vt; do
    local dir=".cache/term-mesh/$kind/$ghostty_sha"
    if remote "$host" test -d "$dir"; then
      continue
    fi
    if [ -d "$HOME/$dir" ]; then
      echo "== copy $kind $ghostty_sha to $host =="
      remote "$host" mkdir -p ".cache/term-mesh/$kind"
      rsync -a "$HOME/$dir" "$host:.cache/term-mesh/$kind/"
    elif [ "$kind" = ghosttykit ]; then
      die "no GhosttyKit for ghostty $ghostty_sha here or on $host; run ./scripts/setup.sh at that commit first"
    fi
  done
}

cmd_run() {
  local host="$1"
  shift
  local rev="HEAD" dirty=0 hold=120 awake=0 prebuilt=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --rev) rev="${2:?--rev needs a value}"; shift 2 ;;
      --dirty) dirty=1; shift ;;
      --hold) hold="${2:?--hold needs minutes}"; shift 2 ;;
      --awake) awake=1; shift ;;
      --prebuilt) prebuilt=1; shift ;;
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

  if [ "$prebuilt" = 1 ] && [ "$dirty" = 0 ]; then
    # The build uses the files on disk; they must be exactly the commit.
    [ "$sha" = "$(git rev-parse HEAD)" ] || die "--prebuilt builds this checkout; it cannot build --rev $rev"
    git diff --quiet HEAD -- || die "--prebuilt: the checkout has uncommitted changes; commit them or add --dirty"
  fi

  remote "$host" test -d "$ROOT/term-mesh.git" || die "$host has no $ROOT; run: $0 setup $host"
  echo "== push ${sha:0:9} to $host as refs/e2e/$run_id =="
  git push -q "$host:$ROOT/term-mesh.git" "$sha:refs/e2e/$run_id"
  sync_caches "$host" "$ghostty_sha"
  if [ "$prebuilt" = 1 ]; then
    build_and_send "$host" "$run_id"
  fi

  local runner_args=""
  if [ $# -gt 0 ]; then
    runner_args=$(printf '%q ' "$@")
  fi
  local origin
  origin="$(hostname -s):$(pwd)"

  # The lock is a directory because mkdir is atomic. It is released by the
  # remote side on exit; a run killed with SIGKILL or a dropped connection
  # leaves it behind, and `unlock` removes it once that run is gone.
  remote "$host" bash -s -- "$ROOT" "$SLOT" "$run_id" "$sha" "$ghostty_sha" "$hold" "$awake" "$origin" "$runner_args" "$prebuilt" <<'REMOTE'
set -euo pipefail
root="$HOME/$1"; slot="$2"; run_id="$3"; sha="$4"; ghostty_sha="$5"
hold="$6"; awake="$7"; origin="$8"; runner_args="$9"; prebuilt="${10}"
lock="$root/lock"; run_dir="$root/runs/$run_id"; slot_dir="$root/$slot"

if ! mkdir "$lock" 2>/dev/null; then
  echo "e2e-remote: $(hostname -s) is held by another run:" >&2
  cat "$lock/owner" 2>/dev/null >&2 || echo "  (no owner file)" >&2
  now=$(date +%s); expires=$(sed -n 's/^expires=//p' "$lock/owner" 2>/dev/null || echo 0)
  if [ "${expires:-0}" -lt "$now" ]; then
    echo "e2e-remote: that lock is past its hold time; check the run, then: scripts/e2e-remote.sh unlock <host> <run-id>" >&2
  fi
  exit 75
fi
cat > "$lock/owner" <<OWNER
run_id=$run_id
sha=$sha
origin=$origin
pid=$$
started=$(date +%s)
expires=$(( $(date +%s) + hold * 60 ))
OWNER
trap 'rm -rf "$lock"' EXIT

mkdir -p "$run_dir"
printf 'run_id=%s\nsha=%s\norigin=%s\nargs=%s\n' "$run_id" "$sha" "$origin" "$runner_args" > "$run_dir/meta"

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
  # Sent into this run's own directory before the lock was taken, so a run
  # waiting for the lock never overwrote the files of the run holding it.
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
if [ "$awake" = 1 ]; then
  runner=(./scripts/awake-run.sh --sleep-after -- ./scripts/run-tests-v2.sh)
fi
echo "== $(hostname -s) $slot at ${sha:0:9}; log: $run_dir/log =="
set +e
eval "\"\${runner[@]}\" $runner_args" 2>&1 | tee "$run_dir/log"
status=${PIPESTATUS[0]}
set -e
echo "status=$status" >> "$run_dir/meta"
echo "== $run_id finished with status $status =="
exit "$status"
REMOTE
}

# Build the app, CLI and daemon from this checkout and send them into the
# run's directory on <host>. The test Mac then spends no time compiling: an
# M1 Pro takes 72 s for a cold app build where this Mac takes 48 s, and the
# build here stays warm across runs to either test Mac.
build_and_send() {
  local host="$1" run_id="$2"
  local key dd products status
  key=$(pwd | shasum | cut -c1-12)
  dd="$HOME/Library/Caches/term-mesh/e2e-prebuilt/$key"
  products="$dd/Build/Products/Debug"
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

cmd_status() {
  local host="$1"
  remote "$host" bash -s -- "$ROOT" "$SLOT" <<'REMOTE'
root="$HOME/$1"; slot="$2"
[ -d "$root/term-mesh.git" ] || { echo "not set up: $root"; exit 1; }
if [ -d "$root/lock" ]; then
  echo "lock: held"; sed 's/^/  /' "$root/lock/owner" 2>/dev/null
else
  echo "lock: free"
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
  local host="$1" run_id="${2:?unlock needs the run-id shown in the lock}"
  remote "$host" bash -s -- "$ROOT" "$run_id" <<'REMOTE'
set -euo pipefail
root="$HOME/$1"; run_id="$2"; lock="$root/lock"
[ -d "$lock" ] || { echo "lock is already free"; exit 0; }
held=$(sed -n 's/^run_id=//p' "$lock/owner" 2>/dev/null || true)
[ "$held" = "$run_id" ] || { echo "lock is held by '$held', not '$run_id'" >&2; exit 1; }
pid=$(sed -n 's/^pid=//p' "$lock/owner")
# ps, not kill -0: kill -0 fails with EPERM on another user's process, which
# would read a live run as gone.
if [ -n "$pid" ] && ps -p "$pid" >/dev/null 2>&1; then
  echo "run $run_id is still running as pid $pid; not unlocking" >&2
  exit 1
fi
rm -rf "$lock"
echo "unlocked $run_id"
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
  status) cmd_status "$@" ;;
  unlock) cmd_unlock "$@" ;;
  clean) cmd_clean "$@" ;;
  -h|--help) usage ;;
  *) usage; exit 2 ;;
esac
