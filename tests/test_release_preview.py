#!/usr/bin/env python3
"""Preview channel release: version numbering, receipts, and distribution scripts.

The preview path shares receipts and scripts with the stable release, so these
tests also pin what stable must keep doing: strict X.Y.Z versions, a stable
cask that only moves preview forward, and Linux assets only for stable tags.
"""

import base64
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
SPEC = importlib.util.spec_from_file_location("term_mesh_release_preview", ROOT / "scripts/release_preview.py")
preview = importlib.util.module_from_spec(SPEC)
assert SPEC and SPEC.loader
SPEC.loader.exec_module(preview)
release = preview.R


def git(*args, cwd):
    subprocess.run(("git", *args), cwd=cwd, check=True, capture_output=True, text=True)


class PreviewVersionTests(unittest.TestCase):
    def test_next_number_counts_tags_and_planned_receipts_of_the_same_base(self):
        tags = [
            "refs/tags/v0.315.0-preview.1",
            "refs/tags/v0.315.0-preview.3",
            "refs/tags/v0.316.0-preview.9",
        ]
        self.assertEqual(preview.next_preview_number("0.315.0", tags, ["0.315.0-preview.4"]), 5)
        self.assertEqual(preview.next_preview_number("0.317.0", tags, []), 1)

    def test_base_must_be_newer_than_the_latest_stable_tag(self):
        preview.require_unreleased_base("0.315.0", "v0.314.0")
        for base in ("0.314.0", "0.313.9"):
            with self.assertRaises(release.ReleaseError):
                preview.require_unreleased_base(base, "v0.314.0")

    def test_stable_commands_still_reject_preview_versions(self):
        self.assertEqual(preview.preview_version("v0.315.0-preview.2"), "0.315.0-preview.2")
        with self.assertRaises(release.ReleaseError):
            preview.preview_version("0.315.0")
        with self.assertRaises(release.ReleaseError):
            release.normalize_version("0.315.0-preview.2")

    def test_the_tag_goes_public_only_after_the_dmg_exists(self):
        order = preview.PREVIEW_STEP_ORDER
        self.assertLess(order.index("dmg"), order.index("tag"))
        self.assertLess(order.index("tag"), order.index("github_release"))
        body = (ROOT / "scripts/release_preview.py").read_text()
        self.assertLess(body.index('completed(state, "dmg")'), body.index('completed(state, "tag")'))

    def test_latest_stable_tag_skips_preview_tags(self):
        with unittest.mock.patch.object(release, "git", return_value="v0.314.0") as fake:
            self.assertEqual(release.latest_stable_tag(), "v0.314.0")
        args = fake.call_args.args
        self.assertIn("--exclude", args)
        self.assertEqual(args[args.index("--exclude") + 1], "v*-preview*")


class PreviewReceiptTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        patcher = unittest.mock.patch.dict(os.environ, {"TERMMESH_RELEASE_STATE_DIR": self.dir.name})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.addCleanup(self.dir.cleanup)

    def state(self):
        return {
            "schema": 1,
            "channel": "preview",
            "step_order": preview.PREVIEW_STEP_ORDER,
            "version": "0.315.0-preview.1",
            "steps": {name: {"status": "pending"} for name in preview.PREVIEW_STEP_ORDER},
        }

    def test_a_preview_receipt_keeps_its_own_steps(self):
        release.save_state(self.state())
        loaded = preview.load("0.315.0-preview.1")
        self.assertEqual(list(loaded["steps"]), preview.PREVIEW_STEP_ORDER)
        self.assertNotIn("develop_to_main", loaded["steps"])

    def test_a_failure_lands_on_the_running_preview_step(self):
        state = self.state()
        release.save_state(state)
        release.begin(state, "dmg")
        release.record_failure("0.315.0-preview.1", "boom")
        self.assertEqual(preview.load("0.315.0-preview.1")["steps"]["dmg"]["status"], "failed")

    def test_reset_drops_only_a_receipt_that_has_not_started(self):
        release.save_state({**self.state(), "base_version": "0.315.0"})
        args = unittest.mock.Mock(base="0.315.0", reset=True)
        with unittest.mock.patch.object(release, "fetch"), \
             unittest.mock.patch.object(release, "remote_sha", return_value="d" * 40), \
             unittest.mock.patch.object(release, "latest_stable_tag", return_value="v0.314.0"), \
             unittest.mock.patch.object(release, "git", return_value="deadbeef"), \
             unittest.mock.patch.object(preview, "remote_preview_tags", return_value=[]):
            replanned = preview.plan(args)
            self.assertEqual(replanned["candidate_develop_sha"], "d" * 40)
            self.assertEqual(replanned["version"], "0.315.0-preview.1")
            release.begin(replanned, "preview_commit")
            with self.assertRaises(release.ReleaseError):
                preview.plan(args)
            args.reset = False
            self.assertEqual(preview.plan(args)["version"], "0.315.0-preview.1")

    def test_a_stable_receipt_is_not_loaded_as_a_preview(self):
        state = {**self.state(), "channel": None}
        release.save_state(state)
        with self.assertRaises(release.ReleaseError):
            preview.load("0.315.0-preview.1")


class BumpVersionTests(unittest.TestCase):
    def run_bump(self, version):
        work = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, work)
        shutil.copytree(ROOT / "scripts", work / "scripts")
        for name in preview.VERSION_FILES:
            (work / name).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / name, work / name)
        proc = subprocess.run(
            ("bash", "scripts/bump-version.sh", version),
            cwd=work, capture_output=True, text=True,
        )
        return proc, work

    def test_a_preview_version_reaches_xcode_and_both_cargo_packages(self):
        proc, work = self.run_bump("9.9.0-preview.1")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        pbx = (work / "GhosttyTabs.xcodeproj/project.pbxproj").read_text()
        self.assertGreaterEqual(pbx.count("MARKETING_VERSION = 9.9.0-preview.1;"), 4)
        for name in ("daemon/term-meshd/Cargo.toml", "daemon/term-mesh-cli/Cargo.toml"):
            self.assertIn('version = "9.9.0-preview.1"', (work / name).read_text())
        self.assertEqual((work / "daemon/Cargo.lock").read_text().count('version = "9.9.0-preview.1"'), 2)

    def test_other_suffixes_are_refused(self):
        proc, _ = self.run_bump("9.9.0-beta.1")
        self.assertNotEqual(proc.returncode, 0)


class HomebrewCaskTests(unittest.TestCase):
    """Runs the real cask script against a local bare tap with pushes disabled."""

    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        seed = self.root / "seed"
        (seed / "Casks").mkdir(parents=True)
        (seed / "Casks/term-mesh.rb").write_text('cask "term-mesh" do\n  version "0.314.0"\nend\n')
        git("init", "-q", "-b", "main", cwd=seed)
        git("add", "-A", cwd=seed)
        git("-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "seed", cwd=seed)
        git("clone", "-q", "--bare", str(seed), str(self.root / "tap.git"), cwd=self.root)
        self.tap = self.root / "tap"
        git("clone", "-q", str(self.root / "tap.git"), str(self.tap), cwd=self.root)
        self.dmg = self.root / "fake.dmg"
        self.dmg.write_text("fake dmg")

    def cask(self, version, channel):
        env = {**os.environ, "TAP_DIR": str(self.tap), "DRY_RUN": "1", "SMOKE_TEST": "0",
               "CASK_CHANNEL": channel}
        proc = subprocess.run(
            ("bash", "scripts/update-homebrew-cask.sh", version, str(self.dmg)),
            cwd=ROOT, env=env, capture_output=True, text=True,
        )
        if proc.returncode == 0:
            # DRY_RUN commits without pushing; publish so the next run's reset keeps it.
            git("push", "-q", "origin", "main", cwd=self.tap)
        return proc

    def version_of(self, token):
        body = (self.tap / f"Casks/{token}.rb").read_text()
        return body.split('version "', 1)[1].split('"', 1)[0]

    def test_each_cask_conflicts_with_the_other_channel(self):
        self.assertEqual(self.cask("0.315.0", "stable").returncode, 0)
        self.assertEqual(self.cask("0.316.0-preview.1", "preview").returncode, 0)
        stable = (self.tap / "Casks/term-mesh.rb").read_text()
        preview_cask = (self.tap / "Casks/term-mesh@preview.rb").read_text()
        self.assertIn('conflicts_with cask: "x-mesh/tap/term-mesh@preview"', stable)
        self.assertIn('cask "term-mesh@preview" do', preview_cask)
        self.assertIn('conflicts_with cask: "x-mesh/tap/term-mesh"\n', preview_cask)
        self.assertIn("strategy :github_latest", stable)
        self.assertNotIn("livecheck", preview_cask)

    def test_stable_moves_an_older_preview_and_leaves_a_newer_one(self):
        self.cask("0.316.0-preview.1", "preview")
        self.assertEqual(self.cask("0.315.1", "stable").returncode, 0)
        self.assertEqual(self.version_of("term-mesh@preview"), "0.316.0-preview.1")
        self.assertEqual(self.cask("0.316.0", "stable").returncode, 0)
        self.assertEqual(self.version_of("term-mesh@preview"), "0.316.0")
        self.assertEqual(self.version_of("term-mesh"), "0.316.0")

    def test_an_unreadable_preview_version_stops_the_stable_release(self):
        self.assertEqual(self.cask("0.316.0-preview.1", "preview").returncode, 0)
        preview_cask = self.tap / "Casks/term-mesh@preview.rb"
        preview_cask.write_text(preview_cask.read_text().replace('version "0.316.0-preview.1"', "version :latest"))
        git("-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qam", "break", cwd=self.tap)
        git("push", "-q", "origin", "main", cwd=self.tap)
        proc = self.cask("0.317.0", "stable")
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("cannot read the preview cask version", proc.stderr)
        published = subprocess.run(
            ("git", "--git-dir", str(self.root / "tap.git"), "show", "main:Casks/term-mesh.rb"),
            capture_output=True, text=True, check=True,
        ).stdout
        self.assertIn('version "0.314.0"', published)

    def test_an_upgrade_quits_the_app_and_leaves_the_daemon_running(self):
        # The relaunched app replaces term-meshd in place and keeps its shells.
        self.assertEqual(self.cask("0.315.0", "stable").returncode, 0)
        self.assertEqual(self.cask("0.316.0-preview.1", "preview").returncode, 0)
        for token in ("term-mesh", "term-mesh@preview"):
            body = (self.tap / f"Casks/{token}.rb").read_text()
            self.assertIn('quit:         "com.termmesh.app"\n', body)
            self.assertIn('args:         ["-x", "term-mesh"]', body)
            code = "\n".join(line for line in body.splitlines() if not line.lstrip().startswith("#"))
            self.assertNotIn("term-meshd", code)
            proc = subprocess.run(("ruby", "-c", str(self.tap / f"Casks/{token}.rb")), capture_output=True, text=True)
            self.assertEqual(proc.returncode, 0, proc.stderr)

    def run_cask_hooks(self, token, home, running, marker_age):
        """Load the rendered cask in a stub DSL, then run its early_script and postflight."""
        harness = r'''
require "fileutils"
require "json"
class Result
  def success?; true; end
end
class Dsl
  attr_reader :uninstall_args, :postflight_block, :calls
  def initialize; @calls = []; end
  def appdir; "/Apps"; end
  def uninstall(**args); @uninstall_args = args; end
  def postflight(&blk); @postflight_block = blk; end
  def system_command(cmd, args: [], **_opts); @calls << [cmd, *args]; Result.new; end
  def method_missing(*_args); nil; end
  def respond_to_missing?(*_args); true; end
end
HOMEBREW_PREFIX = "/opt/homebrew"
$dsl = Dsl.new
def cask(_token, &blk); $dsl.instance_eval(&blk); end
load ARGV[0]
script = $dsl.uninstall_args.fetch(:early_script)
shell = script[:args][1].sub("/usr/bin/pgrep -xq term-mesh", ARGV[1] == "1" ? "true" : "false")
system(script[:executable], "-c", shell) or abort "early_script failed"
marker = File.expand_path("~/Library/Caches/term-mesh/brew-cask-upgrade")
written = File.exist?(marker)
age = Float(ARGV[2])
if age >= 0
  FileUtils.mkdir_p(File.dirname(marker))
  FileUtils.touch(marker, mtime: Time.now - age)
end
$dsl.instance_eval(&$dsl.postflight_block)
puts JSON.dump({"quit" => $dsl.uninstall_args[:quit], "written" => written,
                "left" => File.exist?(marker), "calls" => $dsl.calls})
'''
        proc = subprocess.run(
            ("ruby", "-e", harness, str(self.tap / f"Casks/{token}.rb"), "1" if running else "0", str(marker_age)),
            env={**os.environ, "HOME": str(home)}, capture_output=True, text=True,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return json.loads(proc.stdout)

    def test_an_upgrade_relaunches_only_an_app_it_quit(self):
        # Same marker path the app reads: BrewSelfUpdater.caskUpgradeMarkerPath.
        swift = (ROOT / "Sources/BrewUpdate/BrewSelfUpdater.swift").read_text()
        self.assertIn('"/Library/Caches/term-mesh/brew-cask-upgrade"', swift)
        self.assertEqual(self.cask("0.315.0", "stable").returncode, 0)
        self.assertEqual(self.cask("0.316.0-preview.1", "preview").returncode, 0)
        xattr = ["/usr/bin/xattr", "-dr", "com.apple.quarantine", "/Apps/term-mesh.app"]
        relaunch = ["/usr/bin/open", "/Apps/term-mesh.app"]
        for token in ("term-mesh", "term-mesh@preview"):
            with self.subTest(token=token):
                home = self.root / f"home-{token}"
                quit = self.run_cask_hooks(token, home / "running", running=True, marker_age=-1)
                self.assertEqual(quit["quit"], "com.termmesh.app")
                self.assertTrue(quit["written"])
                self.assertFalse(quit["left"])
                self.assertEqual(quit["calls"], [xattr, relaunch])
                idle = self.run_cask_hooks(token, home / "idle", running=False, marker_age=-1)
                self.assertFalse(idle["written"])
                self.assertEqual(idle["calls"], [xattr])
                stale = self.run_cask_hooks(token, home / "stale", running=False, marker_age=3600)
                self.assertFalse(stale["left"])
                self.assertEqual(stale["calls"], [xattr])

    def test_stable_does_not_create_a_preview_cask(self):
        self.assertEqual(self.cask("0.315.0", "stable").returncode, 0)
        self.assertFalse((self.tap / "Casks/term-mesh@preview.rb").exists())

    def test_a_version_from_the_other_channel_is_refused(self):
        self.assertNotEqual(self.cask("0.316.0", "preview").returncode, 0)
        self.assertNotEqual(self.cask("0.316.0-preview.1", "stable").returncode, 0)


class ReleaseNotesAssetTests(unittest.TestCase):
    """The notes go up as `release-notes.md` too: the app downloads that asset
    because the unauthenticated REST API answers 403 once the per-IP budget
    is spent."""

    def publish(self, release_exists: bool) -> tuple[list[str], dict[str, str]]:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts").mkdir()
            shutil.copy(ROOT / "scripts/publish-github-release.sh", root / "scripts")
            (root / "scripts/check-ghostty-kit.sh").write_text("#!/bin/sh\nexit 0\n")
            bin_dir = root / "bin"
            bin_dir.mkdir()
            uploads = root / "uploads"
            uploads.mkdir()
            (bin_dir / "git").write_text("#!/bin/sh\necho \"abc refs/tags/v0.1.0-preview.1\"\n")
            # Logs each call and keeps a copy of every file handed to gh.
            (bin_dir / "gh").write_text(
                "#!/bin/sh\n"
                f"echo \"$*\" >> {root}/gh.log\n"
                # The closing `release view --json url` reads the release it made.
                "case \"$*\" in *--json*) exit 0;; esac\n"
                f"if [ \"$1 $2\" = \"release view\" ]; then exit {0 if release_exists else 1}; fi\n"
                f"for a in \"$@\"; do [ -f \"$a\" ] && cp \"$a\" {uploads}/; done\n"
                "exit 0\n"
            )
            for name in ("git", "gh"):
                (bin_dir / name).chmod(0o755)
            (root / "scripts/check-ghostty-kit.sh").chmod(0o755)
            dmg = root / "term-mesh-macos-0.1.0-preview.1.dmg"
            dmg.write_text("dmg")
            notes = root / "notes.md"
            notes.write_text("### Fixed\n\n- a fix\n")
            result = subprocess.run(
                ["bash", str(root / "scripts/publish-github-release.sh"), "0.1.0-preview.1", str(dmg)],
                cwd=root, capture_output=True, text=True,
                env={**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}",
                     "PRERELEASE": "1", "RELEASE_NOTES_FILE": str(notes)},
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            calls = (root / "gh.log").read_text().splitlines()
            files = {path.name: path.read_text() for path in uploads.iterdir()}
            return calls, files

    def test_a_new_release_attaches_the_notes(self):
        calls, files = self.publish(release_exists=False)
        create = next(call for call in calls if call.startswith("release create"))
        self.assertTrue(create.endswith("release-notes.md"), create)
        self.assertEqual(files["release-notes.md"], "### Fixed\n\n- a fix\n")

    def test_an_existing_release_replaces_the_notes(self):
        calls, files = self.publish(release_exists=True)
        upload = next(call for call in calls if call.startswith("release upload"))
        self.assertIn("--clobber", upload)
        self.assertTrue(upload.endswith("release-notes.md"), upload)
        self.assertEqual(files["release-notes.md"], "### Fixed\n\n- a fix\n")

    def test_both_releases_require_the_notes_asset(self):
        self.assertEqual(release.RELEASE_NOTES_ASSET, "release-notes.md")
        stable = (ROOT / "scripts/release.py").read_text()
        verify = stable.split('if not completed(state, "verify"):', 1)[1].split("deadline", 1)[0]
        self.assertIn("RELEASE_NOTES_ASSET", verify)
        body = (ROOT / "scripts/release_preview.py").read_text()
        step = body.split('if not R.completed(state, "github_release"):', 1)[1].split("R.mark", 1)[0]
        self.assertIn("R.RELEASE_NOTES_ASSET", step)


class LinuxWorkflowTests(unittest.TestCase):
    def test_preview_tags_do_not_build_linux_assets(self):
        body = (ROOT / ".github/workflows/release-linux.yml").read_text()
        tags = body.split("tags:", 1)[1].split("workflow_dispatch", 1)[0]
        self.assertIn('- "v*"', tags)
        self.assertIn('- "!v*-preview*"', tags)


if __name__ == "__main__":
    unittest.main()
