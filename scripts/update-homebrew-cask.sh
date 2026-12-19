#!/usr/bin/env bash
# update-homebrew-cask.sh — update x-mesh/homebrew-tap Casks/term-mesh.rb
# (stable) or Casks/term-mesh@preview.rb (preview)
#
# Usage:
#   ./scripts/update-homebrew-cask.sh <version> <dmg-path-or-url>
#
# Examples:
#   ./scripts/update-homebrew-cask.sh 0.98.0 ./term-mesh-macos-0.98.0.dmg
#   ./scripts/update-homebrew-cask.sh 0.98.0 \
#     https://github.com/x-mesh/term-mesh/releases/download/v0.98.0/term-mesh-macos-0.98.0.dmg
#
# Environment:
#   TAP_REPO       default: x-mesh/homebrew-tap
#   TAP_DIR        default: $HOME/.cache/term-mesh/homebrew-tap (clone target)
#   DRY_RUN        if set, skip git push
#   CASK_CHANNEL   stable (default) or preview
#
# The two casks install the same bundle, so each declares conflicts_with on the
# other. A stable release also moves the preview cask to the stable version
# when preview is older, in the same commit: preview users must never sit below
# stable, and a separate push could leave the preview cask behind while the
# release receipt, which reads only the stable cask, reports success.
set -euo pipefail

VERSION="${1:-}"
DMG_SRC="${2:-}"

if [[ -z "$VERSION" || -z "$DMG_SRC" ]]; then
  echo "Usage: $0 <version> <dmg-path-or-url>" >&2
  exit 1
fi

TAP_REPO="${TAP_REPO:-x-mesh/homebrew-tap}"
TAP_DIR="${TAP_DIR:-$HOME/.cache/term-mesh/homebrew-tap}"
TAP_OWNER="${TAP_REPO%%/*}"
CASK_CHANNEL="${CASK_CHANNEL:-stable}"
STABLE_TOKEN="term-mesh"
PREVIEW_TOKEN="term-mesh@preview"

case "$CASK_CHANNEL" in
  stable)
    TOKEN="$STABLE_TOKEN"
    OTHER_TOKEN="$PREVIEW_TOKEN"
    VERSION_PATTERN='^[0-9]+\.[0-9]+\.[0-9]+$'
    ;;
  preview)
    TOKEN="$PREVIEW_TOKEN"
    OTHER_TOKEN="$STABLE_TOKEN"
    VERSION_PATTERN='^[0-9]+\.[0-9]+\.[0-9]+-preview\.[0-9]+$'
    ;;
  *)
    echo "ERROR: CASK_CHANNEL must be stable or preview, got '$CASK_CHANNEL'" >&2
    exit 1
    ;;
esac

if [[ ! "$VERSION" =~ $VERSION_PATTERN ]]; then
  echo "ERROR: version '$VERSION' does not match the $CASK_CHANNEL channel" >&2
  exit 1
fi

# Exit 0 when $1 is a newer version than $2, 1 when it is not, 2 when either
# does not parse. A preview sorts below the release it previews:
# 0.315.0-preview.3 < 0.315.0 < 0.316.0-preview.1.
version_newer() {
  /usr/bin/python3 - "$1" "$2" <<'PY'
import re
import sys

def key(value):
    match = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)(?:-preview\.(\d+))?", value)
    if not match:
        sys.exit(2)
    major, minor, patch, preview = match.groups()
    return (int(major), int(minor), int(patch), preview is None, int(preview or 0))

sys.exit(0 if key(sys.argv[1]) > key(sys.argv[2]) else 1)
PY
}

# Resolve DMG to a local file and compute sha256
if [[ "$DMG_SRC" =~ ^https?:// ]]; then
  TMP_DMG=$(mktemp -t term-mesh-dmg.XXXXXX.dmg)
  trap 'rm -f "$TMP_DMG"' EXIT
  echo "==> Downloading DMG: $DMG_SRC"
  curl -fL --progress-bar -o "$TMP_DMG" "$DMG_SRC"
  DMG_PATH="$TMP_DMG"
else
  DMG_PATH="$DMG_SRC"
fi

if [[ ! -f "$DMG_PATH" ]]; then
  echo "ERROR: DMG not found at $DMG_PATH" >&2
  exit 1
fi

SHA256=$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')
echo "==> version: $VERSION"
echo "==> sha256:  $SHA256"

# Ensure tap clone
mkdir -p "$(dirname "$TAP_DIR")"
if [[ ! -d "$TAP_DIR/.git" ]]; then
  echo "==> Cloning $TAP_REPO -> $TAP_DIR"
  git clone "git@github.com:${TAP_REPO}.git" "$TAP_DIR"
else
  echo "==> Refreshing $TAP_DIR"
  git -C "$TAP_DIR" fetch origin
  git -C "$TAP_DIR" checkout main
  git -C "$TAP_DIR" reset --hard origin/main
fi

CASK_DIR="$TAP_DIR/Casks"
mkdir -p "$CASK_DIR"

# render_cask <token> <conflicting-token>
render_cask() {
  local token="$1"
  local conflicting="$2"
  local livecheck_block=""
  # github_latest skips prereleases, so it only describes the stable cask.
  if [[ "$token" == "$STABLE_TOKEN" ]]; then
    livecheck_block=$'\n  livecheck do\n    url :url\n    strategy :github_latest\n  end\n'
  fi
  cat >"$CASK_DIR/$token.rb" <<EOF
cask "${token}" do
  version "${VERSION}"
  sha256 "${SHA256}"

  url "https://github.com/x-mesh/term-mesh/releases/download/v#{version}/term-mesh-macos-#{version}.dmg"
  name "term-mesh"
  desc "Terminal emulator with tabs, splits, and agent orchestration"
  homepage "https://github.com/x-mesh/term-mesh"
${livecheck_block}
  conflicts_with cask: "${TAP_OWNER}/tap/${conflicting}"
  depends_on macos: :ventura

  app "term-mesh.app"
  binary "#{appdir}/term-mesh.app/Contents/Resources/bin/tm-agent"
  binary "#{appdir}/term-mesh.app/Contents/Resources/bin/term-mesh-run"

  # Fresh installs never run the uninstall stanza below, so a hand-installed
  # copy could still be holding the bundle when brew moves the new one in.
  # pkill matches on process name only, so unlike AppleScript it can never
  # put up a GUI prompt — see the uninstall comment for why that matters.
  #
  # Leave term-meshd running. It owns the PTYs of daemon panes, so killing it
  # ends every shell and agent in them. The relaunched app finds the older
  # daemon and replaces it in place with the bundled binary
  # (\`daemon.replace\`, docs/daemon-live-replace.md), which keeps the shells.
  # A daemon too old for that keeps running until its shells end.
  #
  # Scope it to the bundle this install actually replaces. Matching on process
  # name alone means an unguarded preflight kills every running term-mesh on
  # the machine, including one launched from outside appdir that this install
  # never touches. That is what lets an isolated \`--appdir\` install — the
  # release smoke test — run beside a live app instead of taking it down.
  preflight do
    if File.exist?("#{appdir}/term-mesh.app")
      quit = system_command "/usr/bin/pkill",
                            args:         ["-x", "term-mesh"],
                            must_succeed: false
      sleep 2 if quit.success?
    end
  end

  # Relaunch the app when the uninstall stanza below quit it for this upgrade,
  # as the in-app update does. Its early_script leaves the marker only when
  # the app was running, and the app keeps its Projects for the relaunch when
  # it finds the marker at quit (BrewSelfUpdater.caskUpgradeMarkerPath). Older
  # markers were left by \`brew uninstall\` or a failed upgrade.
  postflight do
    system_command "/usr/bin/xattr",
                   args: ["-dr", "com.apple.quarantine", "#{appdir}/term-mesh.app"],
                   sudo: false
    marker = File.expand_path("~/Library/Caches/term-mesh/brew-cask-upgrade")
    if File.exist?(marker)
      fresh = Time.now - File.mtime(marker) < 600
      File.delete(marker)
      if fresh
        system_command "/usr/bin/open",
                       args:         ["#{appdir}/term-mesh.app"],
                       must_succeed: false
      end
    end
  end

  # Quit a running term-mesh before brew replaces the bundle. macOS
  # technically allows replacing a running .app via rename, but brew-cask
  # sometimes silently no-ops the move when the app holds an active
  # LaunchServices registration — leaving the user on the old version with a
  # "successfully installed" message.
  #
  # This belongs in \`uninstall quit:\`, which brew runs on upgrade while the
  # old bundle is still in place, so the bundle id resolves and the app exits
  # gracefully before the move.
  #
  # Do NOT do this from \`preflight\` with a name-based AppleScript
  # (\`tell application "term-mesh" to quit\`): on upgrade, preflight runs
  # *after* brew has already removed /Applications/term-mesh.app, macOS cannot
  # resolve the name, and it puts up a blocking "choose application" chooser.
  # The upgrade then hangs until a human dismisses it — \`must_succeed: false\`
  # does not help, because the call never returns at all.
  #
  # brew runs this stanza from the cask that is already installed, so a
  # daemon kill here outlives its removal by one upgrade. Do not add one back:
  # see the preflight comment. For the same reason the relaunch marker below
  # starts working one upgrade after the release that adds it.
  #
  # early_script runs before quit. It marks that brew is quitting a running
  # app, so the app saves for a relaunch and the postflight above relaunches
  # it. \`brew uninstall\` writes the marker too; nothing relaunches then.
  uninstall early_script: {
              executable:   "/bin/sh",
              args:         ["-c", 'if /usr/bin/pgrep -xq term-mesh; then /bin/mkdir -p "\$HOME/Library/Caches/term-mesh" && /usr/bin/touch "\$HOME/Library/Caches/term-mesh/brew-cask-upgrade"; fi; exit 0'],
              must_succeed: false,
            },
            quit:         "com.termmesh.app"

  zap trash: [
    "~/.term-mesh",
    "~/Library/Application Support/term-mesh",
    "~/Library/Caches/com.termmesh.app",
    "~/Library/Preferences/com.termmesh.app.plist",
    "~/Library/Saved Application State/com.termmesh.app.savedState",
  ]

  caveats <<~CAVEATS
    term-mesh is distributed without Apple notarization.
    This cask automatically removes the quarantine attribute so the app
    launches without a Gatekeeper warning. If you prefer to verify the
    Gatekeeper flow manually, run the following after install:

      xattr -dr com.apple.quarantine #{appdir}/term-mesh.app

    The bundled CLI helpers (tm-agent, term-mesh-run) are symlinked to
    #{HOMEBREW_PREFIX}/bin.
  CAVEATS
end
EOF
}

CASK_PATHS=("Casks/$TOKEN.rb")
render_cask "$TOKEN" "$OTHER_TOKEN"

PREVIEW_CASK="$CASK_DIR/$PREVIEW_TOKEN.rb"
if [[ "$CASK_CHANNEL" == "stable" && -f "$PREVIEW_CASK" ]]; then
  PREVIEW_VERSION=$(sed -n 's/^  version "\(.*\)"$/\1/p' "$PREVIEW_CASK" | head -1)
  set +e
  version_newer "$VERSION" "$PREVIEW_VERSION"
  NEWER=$?
  set -e
  case "$NEWER" in
    0)
      echo "==> Preview cask $PREVIEW_VERSION is older than $VERSION — moving it to $VERSION"
      render_cask "$PREVIEW_TOKEN" "$STABLE_TOKEN"
      CASK_PATHS+=("Casks/$PREVIEW_TOKEN.rb")
      ;;
    1)
      echo "==> Preview cask $PREVIEW_VERSION is not older than $VERSION — leaving it"
      ;;
    *)
      echo "ERROR: cannot read the preview cask version ('$PREVIEW_VERSION') in $PREVIEW_CASK" >&2
      exit 1
      ;;
  esac
fi

# Stage first so new files (e.g. initial Casks/term-mesh.rb) are visible
# to the change check — `git diff` alone ignores untracked paths.
git -C "$TAP_DIR" add "${CASK_PATHS[@]}"

if git -C "$TAP_DIR" diff --cached --quiet --exit-code -- "${CASK_PATHS[@]}"; then
  echo "==> No cask changes — nothing to commit"
  exit 0
fi

git -C "$TAP_DIR" -c user.name="term-mesh release bot" \
                   -c user.email="noreply@x-mesh.dev" \
  commit -m "${TOKEN} ${VERSION}"

if [[ -n "${DRY_RUN:-}" ]]; then
  echo "==> DRY_RUN set — skipping push"
  git -C "$TAP_DIR" --no-pager log -1
  exit 0
fi

echo "==> Pushing to ${TAP_REPO}@main"
git -C "$TAP_DIR" push origin main

echo ""
echo "================================================"
echo "  Homebrew cask updated"
echo "  Version: ${VERSION}"
echo "  sha256:  ${SHA256}"
echo "  Install: brew install --cask ${TAP_OWNER}/tap/${TOKEN}"
echo "================================================"

# Post-publish smoke test: confirm that installing this cask produces the
# version we just shipped. This catches the failure mode where publish + cask
# push both succeed but brew install silently leaves the user on the old
# version (see preflight block above for the race we hit on 0.100.0).
#
# The default path verifies the published *artifact* and touches nothing on
# this machine. `brew install` cannot be made safe to run here: it replaces the
# bundle in /Applications, rewrites a machine-wide Caskroom receipt, and its
# preflight quits a running term-mesh — the maintainer's own session. Isolating
# it behind `--appdir` does not fix the receipt, which a later `brew upgrade`
# would then follow into a throwaway directory.
#
# This used to install whenever `pgrep` found no running app, so a missed match
# cost the maintainer their session. Process detection is no longer in the
# blast path at all: installing is opt-in.
#
#   SMOKE_TEST=0      skip entirely
#   SMOKE_TEST=full   really install — replaces /Applications/term-mesh.app and
#                     quits a running app. Use a test machine.
#   otherwise         verify the artifact only; changes nothing locally
if [[ "${SMOKE_TEST:-1}" != "0" ]]; then
  echo ""
  # Homebrew 7 refuses to load a cask from a tap the user has not trusted, so
  # on a release Mac that never trusted this channel's cask the wait loop
  # below spun out, the sha256 check read an empty value and skipped itself,
  # and `brew fetch` failed (0.316.0-preview.1). Older brew has no `trust`.
  # The default check changes nothing locally, so a cask trusted only for it
  # is untrusted again on exit. SMOKE_TEST=full installs the cask, which
  # trusts it anyway, so that trust stays.
  CASK_REF="${TAP_OWNER}/tap/${TOKEN}"
  if brew trust --help >/dev/null 2>&1; then
    # A failed lookup must stop the script: read as "not trusted", it would
    # untrust a cask the user had trusted before.
    CASK_TRUSTED=$(brew trust --json v1 | /usr/bin/python3 -c 'import json,sys; print("yes" if sys.argv[1] in json.load(sys.stdin)["casks"] else "no")' "$CASK_REF")
    if [[ "$CASK_TRUSTED" == "no" ]]; then
      brew trust --cask "$CASK_REF" >/dev/null
      if [[ "${SMOKE_TEST:-1}" != "full" ]]; then
        trap 'rm -f "${TMP_DMG:-}"; brew untrust --cask "$CASK_REF" >/dev/null || echo "WARNING: could not untrust $CASK_REF" >&2' EXIT
      fi
    elif [[ "$CASK_TRUSTED" != "yes" ]]; then
      echo "ERROR: could not read Homebrew's trust list" >&2
      exit 1
    fi
  fi
  # The cask was pushed seconds ago; `brew update` can still serve the previous
  # revision, and then the checks below fail on a release that is actually
  # fine. Wait for the tap to report the version we just published.
  for _ in 1 2 3 4 5 6; do
    brew update >/dev/null 2>&1 || true
    if brew info --cask "${TAP_OWNER}/tap/${TOKEN}" 2>/dev/null | head -1 | grep -q "$VERSION"; then
      break
    fi
    sleep 5
  done

  echo "==> Smoke test: verifying the published artifact"

  # 1. The DMG the cask points at carries this version. The sha256 checked
  #    below ties the cask to this exact file, so the bundle inside it is what
  #    a user receives.
  MOUNT_POINT=$(mktemp -d -t term-mesh-smoke)
  if ! hdiutil attach "$DMG_PATH" -nobrowse -readonly -quiet -mountpoint "$MOUNT_POINT"; then
    echo "ERROR: smoke test could not mount $DMG_PATH" >&2
    rmdir "$MOUNT_POINT" 2>/dev/null || true
    exit 2
  fi
  ACTUAL=$(/usr/bin/defaults read "$MOUNT_POINT/term-mesh.app/Contents/Info" \
    CFBundleShortVersionString 2>/dev/null || echo "<missing>")
  hdiutil detach "$MOUNT_POINT" -quiet || true
  rmdir "$MOUNT_POINT" 2>/dev/null || true

  if [[ "$ACTUAL" != "$VERSION" ]]; then
    echo "ERROR: smoke test failed — DMG bundle reports $ACTUAL, expected $VERSION" >&2
    echo "       The cask points at a DMG that does not carry this version." >&2
    exit 2
  fi

  # 2. The cask the tap serves is the one holding that file's hash.
  TAP_SHA=$(brew info --cask --json=v2 "${TAP_OWNER}/tap/${TOKEN}" 2>/dev/null \
    | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["casks"][0].get("sha256",""))' \
    2>/dev/null || echo "")
  if [[ -n "$TAP_SHA" && "$TAP_SHA" != "$SHA256" ]]; then
    echo "ERROR: smoke test failed — tap serves sha256 $TAP_SHA, published DMG is $SHA256" >&2
    exit 2
  fi

  # 3. brew can load the cask and actually retrieve what it publishes. `fetch`
  #    runs the same download and checksum path as `install` and stops before
  #    anything is staged, so a missing release asset, an unreachable URL, or a
  #    sha256 that does not match the uploaded file all fail right here —
  #    without staging a bundle or writing a receipt.
  if ! brew fetch --cask "${TAP_OWNER}/tap/${TOKEN}" >/dev/null; then
    echo "ERROR: smoke test failed — brew could not fetch the published cask" >&2
    echo "       The release asset is missing, unreachable, or its sha256 does" >&2
    echo "       not match the file GitHub is serving." >&2
    exit 2
  fi

  echo "==> Smoke test OK: DMG reports $ACTUAL, tap sha256 matches, brew fetch succeeds"

  if [[ "${SMOKE_TEST:-1}" == "full" ]]; then
    echo ""
    # Match the bundle's own executable path, not the bare name: `pgrep -f
    # term-mesh` also matches this script, every tm-agent, and any editor with
    # the word in its command line.
    RUNNING_PIDS=$(pgrep -f '/term-mesh\.app/Contents/MacOS/term-mesh' 2>/dev/null || true)
    if [[ -n "$RUNNING_PIDS" ]]; then
      echo "==> SMOKE_TEST=full: quitting running term-mesh (pid $(echo "$RUNNING_PIDS" | tr '\n' ' '))"
    fi
    echo "==> SMOKE_TEST=full: installing over /Applications/term-mesh.app"
    # conflicts_with refuses the install while the other channel's cask is there.
    brew uninstall --cask --force "$STABLE_TOKEN" >/dev/null 2>&1 || true
    brew uninstall --cask --force "$PREVIEW_TOKEN" >/dev/null 2>&1 || true
    if ! brew install --cask "${TAP_OWNER}/tap/${TOKEN}"; then
      echo "ERROR: smoke test brew install failed" >&2
      exit 2
    fi
    ACTUAL=$(/usr/bin/defaults read /Applications/term-mesh.app/Contents/Info CFBundleShortVersionString 2>/dev/null || echo "<missing>")
    if [[ "$ACTUAL" != "$VERSION" ]]; then
      echo "ERROR: smoke test failed — installed=$ACTUAL expected=$VERSION" >&2
      # Single quotes: backticks inside a double-quoted string are command
      # substitution, so this line used to *run* `brew install` (with no
      # arguments) and print its usage error on top of the real failure.
      echo '       The cask was published but `brew install` did not produce the expected version.' >&2
      echo "       Usually a stale tap: 'brew update' then reinstall." >&2
      exit 2
    fi
    echo "==> Smoke test OK: /Applications/term-mesh.app reports $ACTUAL"
  fi
fi
