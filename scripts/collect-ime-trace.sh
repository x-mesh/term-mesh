#!/usr/bin/env bash
# Collects an IME trace from a running term-mesh for the report that Korean
# typed right after a 한/영 switch arrives as loose jamo.
#
# The app records only while the marker exists (see Sources/IMETrace.swift).
# Keys that type text are written as `char`, and text only as counts by kind,
# so the trace does not contain what was typed.
#
# Usage: scripts/collect-ime-trace.sh [output-dir]   (default: ~/Desktop)
set -euo pipefail

cache_dir="$HOME/Library/Caches/term-mesh"
marker="$cache_dir/ime-trace.on"
log="$cache_dir/ime-trace.log"
out_dir="${1:-$HOME/Desktop}"
stamp="$(date +%Y%m%d-%H%M%S)"
work="$(mktemp -d)"
bundle="term-mesh-ime-trace-$stamp"
mkdir -p "$work/$bundle"

cleanup() {
  if [[ "${marker_owned:-0}" == "1" ]]; then
    rm -f "$marker"
  fi
  rm -rf "$work"
}
trap cleanup EXIT

if ! pgrep -xq term-mesh; then
  echo "term-mesh가 실행 중이 아닙니다. 앱을 먼저 실행한 뒤 다시 시도해 주세요." >&2
  exit 1
fi

mkdir -p "$cache_dir"
if [[ -e "$marker" ]]; then
  echo "이미 다른 진단 세션이 marker를 사용 중입니다. 먼저 해당 세션을 끝내 주세요." >&2
  exit 1
fi
touch "$marker"
marker_owned=1

cat <<'EOF'
IME 기록을 시작했습니다. 입력한 글자 내용은 기록하지 않습니다.

1. term-mesh 터미널 창을 클릭합니다.
2. 영문을 몇 글자 입력한 뒤 평소처럼 한/영을 전환하고 바로 한글을 입력합니다.
3. 자소가 분리될 때까지 2번을 몇 번 반복합니다.
4. 이 창으로 돌아와 Enter를 누릅니다.
EOF
read -r _

printf '평소 한/영 전환 방법을 적어 주세요 (예: Caps Lock, 한/영 키, Ctrl+Space, 오른쪽 Command): '
read -r method || method=""
rm -f "$marker"

if [[ -s "$log" ]]; then
  cp "$log" "$work/$bundle/ime-trace.log"
else
  echo "경고: 기록이 비어 있습니다. 설치된 term-mesh가 이 기능을 포함하지 않는 버전일 수 있습니다." >&2
fi

{
  echo "collected: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "switch method (reported): $method"
  echo
  echo "## macOS"
  sw_vers
  echo "arch: $(uname -m)"
  echo
  echo "## term-mesh"
  for app in /Applications/term-mesh.app "$HOME/Applications/term-mesh.app"; do
    if [[ -d "$app" ]]; then
      echo "$app $(defaults read "$app/Contents/Info" CFBundleShortVersionString 2>/dev/null || echo '?')"
    fi
  done
  echo
  echo "## input sources (com.apple.HIToolbox)"
  defaults read com.apple.HIToolbox 2>&1 || true
  echo
  echo "## input source switch shortcuts (symbolic hotkeys 60, 61)"
  hotkeys="$work/symbolichotkeys.plist"
  if defaults export com.apple.symbolichotkeys "$hotkeys" 2>/dev/null; then
    for id in 60 61; do
      echo "-- $id"
      plutil -extract "AppleSymbolicHotKeys.$id" json -o - "$hotkeys" 2>/dev/null || echo "not set"
      echo
    done
  else
    echo "unavailable"
  fi
  echo
  echo "## input source indicator flag"
  defaults read /Library/Preferences/FeatureFlags/Domain/UIKit.plist 2>/dev/null || echo "not set"
  echo
  echo "## third-party input methods"
  ls "/Library/Input Methods" "$HOME/Library/Input Methods" 2>/dev/null || true
  echo
  echo "## key remappers"
  [[ -d /Applications/Karabiner-Elements.app ]] && echo "Karabiner-Elements installed"
  pgrep -li 'karabiner|BetterTouchTool|Hammerspoon' 2>/dev/null || echo "no running remapper found"
  echo
  echo "## keyboards"
  hidutil list --matching '{"PrimaryUsagePage":1,"PrimaryUsage":6}' 2>/dev/null || echo "unavailable"
} > "$work/$bundle/environment.txt"

mkdir -p "$out_dir"
archive="$out_dir/$bundle.tar.gz"
tar -czf "$archive" -C "$work" "$bundle"
echo
echo "기록을 끝냈습니다. 아래 파일을 전달해 주세요."
echo "$archive"
