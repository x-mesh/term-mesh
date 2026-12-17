#!/usr/bin/env python3
"""Resumable preview-channel release for the term-mesh@preview cask.

A preview is develop plus one commit that sets every version to
X.Y.Z-preview.N. Only the tag points at that commit: develop and main never
carry a suffixed version, because the stable release reads MARKETING_VERSION
as X.Y.Z and its version scripts match only that shape. The suffix has to be
committed rather than passed to the build, because the app replaces any daemon
whose CARGO_PKG_VERSION differs from its own marketing version.

The steps reuse scripts/release.py receipts, locks, and build checks. They
publish a GitHub prerelease with the DMG only and move only the preview cask;
CHANGELOG.md, main, and develop are not touched.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import tempfile
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
import release as R  # noqa: E402

PREVIEW_STEP_ORDER = [
    "preview_commit",
    "release_build",
    "dsym",
    "dmg",
    "tag",
    "github_release",
    "homebrew",
    "verify",
    "cleanup",
]
PREVIEW_TOKEN = "term-mesh@preview"
PREVIEW_VERSION = re.compile(r"([0-9]+\.[0-9]+\.[0-9]+)-preview\.([0-9]+)")
VERSION_FILES = [
    "GhosttyTabs.xcodeproj/project.pbxproj",
    "daemon/Cargo.lock",
    "daemon/term-mesh-cli/Cargo.toml",
    "daemon/term-meshd/Cargo.toml",
]


def preview_version(value: str) -> str:
    value = value.removeprefix("v")
    if not PREVIEW_VERSION.fullmatch(value):
        raise R.ReleaseError(f"invalid preview version: {value} (expected X.Y.Z-preview.N)")
    return value


def version_key(value: str) -> tuple[int, ...]:
    return tuple(int(part) for part in R.normalize_version(value).split("."))


def require_unreleased_base(base: str, latest_tag: str) -> None:
    """A preview leads up to a version that stable has not shipped yet."""
    if version_key(base) <= version_key(latest_tag):
        raise R.ReleaseError(
            f"preview base {base} is not newer than the latest stable release {latest_tag}"
        )


def next_preview_number(base: str, tags: list[str], receipts: list[str]) -> int:
    """One past every preview of base already tagged or already planned.

    Receipts count because a planned preview has no tag until it publishes; a
    second plan must not hand out the same number.
    """
    taken = [0]
    for name in [*tags, *receipts]:
        match = PREVIEW_VERSION.fullmatch(name.removeprefix("refs/tags/").removeprefix("v"))
        if match and match.group(1) == base:
            taken.append(int(match.group(2)))
    return max(taken) + 1


def remote_preview_tags(base: str) -> list[str]:
    output = R.git("ls-remote", "--tags", "--refs", "origin", f"refs/tags/v{base}-preview.*")
    return [line.split()[1] for line in output.splitlines() if line.strip()]


def preview_receipts(base: str) -> list[dict[str, Any]]:
    found = []
    for path in sorted(R.state_dir().glob(f"v{base}-preview.*.json")):
        try:
            found.append(json.loads(path.read_text()))
        except (OSError, json.JSONDecodeError):
            continue
    return found


def unfinished(state: dict[str, Any]) -> list[str]:
    return [name for name in state["step_order"] if not R.completed(state, name)]


def plan(args: argparse.Namespace) -> dict[str, Any]:
    R.fetch()
    develop_sha = R.remote_sha("develop")
    latest_tag = R.latest_stable_tag()
    base = R.normalize_version(args.base or R.next_minor(R.current_version()))
    require_unreleased_base(base, latest_tag)
    receipts = preview_receipts(base)
    # A preview that stopped part way resumes instead of taking a new number:
    # its tag may already be public.
    for receipt in list(receipts):
        if receipt.get("channel") != "preview":
            continue
        existing = R.load_state(receipt["version"])
        if not unfinished(existing):
            continue
        if not args.reset:
            return existing
        if any(step["status"] != "pending" for step in existing["steps"].values()):
            raise R.ReleaseError(
                f"cannot reset v{existing['version']}: it has started; publish it to finish"
            )
        R.state_path(existing["version"]).unlink()
        receipts.remove(receipt)
    wip = R.git("log", "--format=%s", f"{latest_tag}..{develop_sha}", "--no-merges")
    wip = [line for line in wip.splitlines() if re.search(r"(^|[ (:])WIP([ (:]|$)", line, re.I)]
    if wip:
        raise R.ReleaseError(f"WIP commits would ship: {wip}")
    unreleased = R.git("log", "--format=%H", f"{latest_tag}..{develop_sha}").splitlines()
    if not unreleased:
        raise R.ReleaseError(f"no commits to preview after {latest_tag}")
    number = next_preview_number(
        base, remote_preview_tags(base), [receipt["version"] for receipt in receipts]
    )
    version = f"{base}-preview.{number}"
    state = {
        "schema": 1,
        "channel": "preview",
        "step_order": PREVIEW_STEP_ORDER,
        "version": version,
        "base_version": base,
        "created_at": R.utc_now(),
        "candidate_develop_sha": develop_sha,
        "candidate_main_sha": R.remote_sha("main"),
        "latest_tag": latest_tag,
        "unreleased_commit_count": len(unreleased),
        "notes": None,
        "steps": {name: {"status": "pending"} for name in PREVIEW_STEP_ORDER},
    }
    R.save_state(state)
    return state


def load(version: str) -> dict[str, Any]:
    state = R.load_state(preview_version(version))
    if state.get("channel") != "preview":
        raise R.ReleaseError(f"v{version} is not a preview receipt")
    return state


# Steps that read or write the checkout. verify and cleanup only talk to GitHub.
WORKTREE_STEPS = {"preview_commit", "release_build", "dsym", "dmg", "github_release", "homebrew"}


def source_worktree(state: dict[str, Any]) -> Path:
    """Detached checkout of the pinned develop SHA plus, at most, the version commit.

    Once the version commit is recorded, a missing checkout is recreated at
    that commit, never at develop: a build of develop would carry the stable
    version under a preview tag.
    """
    path = R.RELEASE_WORKTREES / f"v{state['version']}-source"
    develop_sha = state["candidate_develop_sha"]
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        ref = (
            state["steps"]["preview_commit"]["commit"]
            if R.completed(state, "preview_commit")
            else develop_sha
        )
        R.run("git", "worktree", "add", "--detach", str(path), ref)
        if ref != develop_sha:
            R.run("./scripts/setup.sh", cwd=path)
        return path
    head = R.git("-C", str(path), "rev-parse", "HEAD")
    if head == develop_sha:
        return path
    parent = R.git("-C", str(path), "rev-parse", "HEAD^")
    subject = R.git("-C", str(path), "log", "-1", "--format=%s")
    if parent != develop_sha or subject != commit_subject(state["version"]):
        raise R.ReleaseError(f"preview worktree contains unexpected commits: {path} at {head}")
    return path


def commit_subject(version: str) -> str:
    return f"chore(preview): term-mesh@{version}"


def publish(args: argparse.Namespace) -> dict[str, Any]:
    R.ensure_approved(args)
    state = load(args.version)
    if R.relay_e2e_required_for_paths(R.candidate_changed_paths(state)):
        R.require_relay_e2e_receipt(state, args.relay_e2e_receipt)
    if args.notes_file:
        state["notes"] = Path(args.notes_file).read_text()
        R.save_state(state)
    if not state.get("notes"):
        raise R.ReleaseError("publish requires --notes-file once; notes are then stored for resume")
    version = state["version"]
    tag = f"v{version}"
    wt = source_worktree(state) if WORKTREE_STEPS & set(unfinished(state)) else None

    if not R.completed(state, "preview_commit"):
        R.begin(state, "preview_commit")
        R.run("./scripts/setup.sh", cwd=wt)
        if R.git("-C", str(wt), "rev-parse", "HEAD") == state["candidate_develop_sha"]:
            R.run("./scripts/bump-version.sh", version, cwd=wt)
            count = int(R.run("grep", "-c", f"MARKETING_VERSION = {version};",
                              "GhosttyTabs.xcodeproj/project.pbxproj", cwd=wt))
            if count < 4:
                raise R.ReleaseError("Xcode marketing version verification failed")
            R.git("-C", str(wt), "add", "--", *VERSION_FILES)
            R.git("-C", str(wt), "commit", "-m", commit_subject(version))
        commit = R.git("-C", str(wt), "rev-parse", "HEAD")
        R.mark(state, "preview_commit", commit=commit, worktree=str(wt))
    commit = state["steps"]["preview_commit"]["commit"]

    if not R.completed(state, "release_build"):
        R.begin(state, "release_build")
        derived = Path("/tmp") / f"term-mesh-release-{version}"
        product = derived / "Build/Products/Release/term-mesh.app"
        dsym = Path(str(product) + ".dSYM")
        if (
            not R.valid_release_product(product, dsym, version, commit)
            or R.missing_daemon_binaries(wt)
        ):
            R.run("make", "prod", "SENTRY_UPLOAD_DSYM=0", f"PROD_DERIVED_DATA={derived}", cwd=wt)
        if not R.valid_release_product(product, dsym, version, commit):
            raise R.ReleaseError("Release app or dSYM failed version/UUID verification")
        still_missing = R.missing_daemon_binaries(wt)
        if still_missing:
            raise R.ReleaseError("make prod left daemon binaries unbuilt: " + ", ".join(still_missing))
        R.mark(state, "release_build", app=str(product), dsym=str(dsym), derived_data=str(derived))

    if not R.completed(state, "dsym"):
        R.begin(state, "dsym")
        dsym = state["steps"]["release_build"]["dsym"]
        R.run("./scripts/upload-dsym.sh", dsym, cwd=wt)
        R.mark(state, "dsym", path=dsym)

    if not R.completed(state, "dmg"):
        R.begin(state, "dmg")
        derived = state["steps"]["release_build"]["derived_data"]
        R.run("make", "dmg-package", f"PROD_DERIVED_DATA={derived}", cwd=wt)
        dmg = wt / f"term-mesh-macos-{version}.dmg"
        if not dmg.exists():
            raise R.ReleaseError(f"DMG missing: {dmg}")
        R.mark(state, "dmg", path=str(dmg), sha256=R.run("shasum", "-a", "256", str(dmg)).split()[0])
    dmg = state["steps"]["dmg"]["path"]

    # The tag goes public only after the DMG exists: a pushed tag cannot be
    # moved, and v0.247.0 published one before its macOS build failed.
    if not R.completed(state, "tag"):
        R.begin(state, "tag")
        R.fetch()
        if R.git("tag", "-l", tag) and R.git("rev-list", "-n1", tag) != commit:
            raise R.ReleaseError(f"{tag} points at the wrong commit")
        if not R.git("tag", "-l", tag):
            R.run("git", "tag", "-a", tag, commit, "-m", f"term-mesh {tag}")
        remote_tag = R.git("ls-remote", "origin", f"refs/tags/{tag}^{{}}")
        if remote_tag and remote_tag.split()[0] != commit:
            raise R.ReleaseError(f"origin/{tag} points at the wrong commit")
        if not remote_tag:
            R.run("git", "push", "origin", f"refs/tags/{tag}")
        R.mark(state, "tag", tag=tag, commit=commit)

    if not R.completed(state, "github_release"):
        R.begin(state, "github_release")
        with tempfile.NamedTemporaryFile("w", suffix=".md", delete=False) as notes:
            notes.write(state["notes"])
        try:
            R.run(
                "./scripts/publish-github-release.sh", version, dmg, cwd=wt,
                env={"PRERELEASE": "1", "RELEASE_NOTES_FILE": notes.name},
            )
        finally:
            Path(notes.name).unlink(missing_ok=True)
        assets = R.release_assets(tag)
        missing = [name for name in (Path(dmg).name, R.RELEASE_NOTES_ASSET) if name not in assets]
        if missing:
            raise R.ReleaseError(f"{missing} not attached to {tag}: {assets}")
        R.mark(state, "github_release", url=f"https://github.com/{R.REPO}/releases/tag/{tag}",
               assets=assets)

    if not R.completed(state, "homebrew"):
        R.begin(state, "homebrew")
        expected = (version, state["steps"]["dmg"]["sha256"])
        if R.homebrew_cask_reading(PREVIEW_TOKEN)[0] != expected:
            R.run("./scripts/update-homebrew-cask.sh", version, dmg, cwd=wt,
                  env={"CASK_CHANNEL": "preview"})
        if R.homebrew_cask_reading(PREVIEW_TOKEN)[0] != expected:
            raise R.ReleaseError("preview cask does not match the published DMG")
        R.mark(state, "homebrew", token=PREVIEW_TOKEN, version=version, sha256=expected[1])

    if not R.completed(state, "verify"):
        R.begin(state, "verify")
        release, error = R.github_release_reading(tag)
        if error or release is None:
            raise R.ReleaseError(f"could not read GitHub Release {tag}: {error or 'not found'}")
        if release["isDraft"] or not release["isPrerelease"]:
            raise R.ReleaseError(f"{tag} must be a published prerelease: {release['url']}")
        latest, error = R.gh_json_optional("api", f"repos/{R.REPO}/releases/latest")
        if error:
            raise R.ReleaseError(f"could not read releases/latest: {error}")
        if latest and latest.get("tag_name") == tag:
            raise R.ReleaseError(f"releases/latest points at the preview {tag}")
        R.mark(state, "verify", release_url=release["url"],
               assets=sorted(item["name"] for item in release["assets"]),
               latest_stable=(latest or {}).get("tag_name"))

    if not R.completed(state, "cleanup"):
        R.begin(state, "cleanup")
        path = R.RELEASE_WORKTREES / f"v{version}-source"
        if args.keep_worktrees:
            R.mark(state, "cleanup", skipped="--keep-worktrees", kept=[str(path)])
        else:
            R.mark(state, "cleanup", worktree=str(path), outcome=R.remove_worktree(path))
    return state


def emit(state: dict[str, Any], *, command: str) -> None:
    pending = unfinished(state)
    print(json.dumps({
        "schema": 1,
        "channel": "preview",
        "state": "complete" if not pending else "ready",
        "command": command,
        "version": state["version"],
        "base_version": state["base_version"],
        "candidate_develop_sha": state["candidate_develop_sha"],
        "latest_tag": state["latest_tag"],
        "completed": [name for name in state["step_order"] if R.completed(state, name)],
        "pending": pending,
        "next_action": pending[0] if pending else None,
        "resume_command": None if not pending else
            f"python3 scripts/release_preview.py publish {state['version']} --yes --json",
        "receipts": state["steps"],
    }, indent=2, ensure_ascii=False))


def parser() -> argparse.ArgumentParser:
    result = argparse.ArgumentParser(description=__doc__)
    subs = result.add_subparsers(dest="command", required=True)
    p = subs.add_parser("plan")
    p.add_argument("base", nargs="?", help="stable version the preview leads up to (default: next minor)")
    p.add_argument("--reset", action="store_true",
                   help="drop an unfinished preview receipt that has not started, then plan again")
    p.add_argument("--json", action="store_true")
    pub = subs.add_parser("publish")
    pub.add_argument("version")
    pub.add_argument("--yes", action="store_true")
    pub.add_argument("--json", action="store_true")
    pub.add_argument("--notes-file")
    pub.add_argument("--relay-e2e-receipt")
    pub.add_argument("--keep-worktrees", action="store_true")
    s = subs.add_parser("status")
    s.add_argument("version")
    s.add_argument("--json", action="store_true")
    return result


def main() -> int:
    args = parser().parse_args()
    acquired = False
    try:
        requested = "auto" if args.command == "plan" else preview_version(args.version)
        with R.release_lock(requested):
            acquired = True
            if args.command == "plan":
                state = plan(args)
            elif args.command == "publish":
                state = publish(args)
            else:
                state = load(args.version)
        emit(state, command=args.command)
        return 0
    except R.ReleaseError as exc:
        if acquired and getattr(args, "version", None):
            R.record_failure(preview_version(args.version), str(exc))
        print(json.dumps({"schema": 1, "state": "blocked", "error": str(exc)}, ensure_ascii=False),
              file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
