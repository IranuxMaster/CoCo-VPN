#!/usr/bin/env python3
"""Tests of release.py: what it refuses, and that it can only create a draft. Run by release.yml, or by hand.

A small git repository and made-up answers of the GitHub API stand in for the real ones; gh is never called.
"""
import contextlib
import io
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import release

CMAKE = "    set(AMNEZIAVPN_VERSION {} CACHE STRING \"Client app version\")\nset(APP_ANDROID_VERSION_CODE {})\n"
GREEN = {"from-source.yml": "success", "android-emulator.yml": "success", "linux-tests.yml": "success"}


class ReleaseTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name, "repository")
        self.root.mkdir()
        self.patch("ROOT", self.root)
        self.git("init", "-q", "-b", "main")
        self.commit("0.0.9.0", 2171 + 1)
        self.git("tag", "v0.0.9.0")
        self.write_notes("Notes")
        self.commit("0.1.0.0", 2173)
        self.git("tag", "v0.1.0.0")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.runs, self.releases, self.commands = dict(GREEN), [], []
        self.event = "workflow_dispatch"
        self.patch("api", self.api)
        self.env = {"GITHUB_REPOSITORY": "o/r", "GITHUB_SHA": self.git("rev-parse", "HEAD"), "PLATFORMS": "both",
                    "GITHUB_REF": "refs/tags/v0.1.0.0", "GITHUB_EVENT_NAME": "workflow_dispatch", "DRY_RUN": "false",
                    "GITHUB_OUTPUT": str(Path(folder.name, "output")), "GITHUB_SERVER_URL": "https://example.org",
                    "GITHUB_STEP_SUMMARY": str(Path(folder.name, "summary")), "GITHUB_RUN_ID": "7", "REAL": "true",
                    **{f"HAS_{name}": "true" for name in release.KEY_VARIABLES}}

    def patch(self, name, value):
        patcher = mock.patch.object(release, name, value)
        patcher.start()
        self.addCleanup(patcher.stop)

    def git(self, *arguments):
        return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.org", *arguments], cwd=self.root,
                              check=True, text=True, stdout=subprocess.PIPE).stdout.strip()

    def commit(self, version, code):
        (self.root / "CMakeLists.txt").write_text(CMAKE.format(version, code))
        self.git("add", ".")
        self.git("commit", "-q", "-m", version)

    def write_notes(self, text):
        path = self.root / "docs" / "releases" / "v0.1.0.0.md"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def api(self, path):
        if "/releases?" in path:
            return self.releases
        if "/commits/tags/" in path:
            return {"sha": self.env["GITHUB_SHA"]}
        self.assertIn(f"head_sha={self.env['GITHUB_SHA']}", path)
        state = self.runs.get(path.split("/workflows/")[1].split("/")[0])
        return state and {"workflow_runs": [
            {"event": self.event, "run_number": 2, "conclusion": state, "status": "completed", "html_url": "new"},
            {"event": self.event, "run_number": 1, "conclusion": "failure", "status": "completed", "html_url": "old"}]}

    def preflight(self):
        """(exit code, everything it said)"""
        with contextlib.redirect_stdout(io.StringIO()) as said:
            code = release.preflight(self.env)
        return code, said.getvalue()

    def assertRefused(self, text):
        code, said = self.preflight()
        self.assertEqual(code, 1)
        self.assertIn(text, said)
        self.assertEqual(said.count("::error::"), 1, said)
        self.assertFalse(Path(self.env["GITHUB_OUTPUT"]).exists())

    def test_everything_in_order(self):
        self.assertEqual(self.preflight(), (0, ""))
        self.assertIn("real=true", Path(self.env["GITHUB_OUTPUT"]).read_text())

    def test_started_on_a_branch(self):
        self.env["GITHUB_REF"] = "refs/heads/main"
        self.assertRefused("start the workflow on the tag v0.1.0.0")

    def test_commit_not_on_main(self):
        self.git("update-ref", "refs/remotes/origin/main", "v0.0.9.0")
        self.assertRefused("not on main")

    def test_version_code_did_not_rise(self):
        (self.root / "CMakeLists.txt").write_text(CMAKE.format("0.1.0.0", 2172))
        self.assertRefused("must be above 2172 (tag v0.0.9.0)")

    def test_version_did_not_rise(self):
        self.git("tag", "v0.1.0.1")
        (self.root / "CMakeLists.txt").write_text(CMAKE.format("0.1.0.1", 2174))
        self.commit("0.1.0.1", 2174)
        self.git("tag", "-f", "v0.1.0.1")
        (self.root / "CMakeLists.txt").write_text(CMAKE.format("0.1.0.0", 2175))
        self.assertRefused("must be above 0.1.0.1")

    def test_three_part_version(self):
        (self.root / "CMakeLists.txt").write_text(CMAKE.format("0.1.0", 2175))
        self.assertRaises(release.Refused, release.preflight, self.env)

    def test_notes(self):
        self.write_notes(f"{release.UNFINISHED}\nNotes")
        self.assertRefused("still marked as unfinished")
        (self.root / "docs" / "releases" / "v0.1.0.0.md").unlink()
        self.assertRefused("v0.1.0.0.md is missing")

    def test_missing_key_is_named(self):
        self.env["HAS_ANDROID_RELEASE_KEYSTORE_BASE64"] = "false"
        self.assertRefused("Missing repository secrets: ANDROID_RELEASE_KEYSTORE_BASE64. ")
        self.env["PLATFORMS"] = "windows"
        self.assertEqual(self.preflight()[0], 0)

    def test_checks_on_the_commit(self):
        for workflow, state in (("from-source.yml", None), ("from-source.yml", "failure"), ("android-emulator.yml", None),
                                ("linux-tests.yml", "failure"), ("windows-build.yml", "cancelled")):
            with self.subTest(workflow=workflow, state=state):
                self.runs = {**GREEN, workflow: state}
                self.assertRefused(workflow)

    def test_pull_request_runs_do_not_count(self):
        self.event = "pull_request"
        code, said = self.preflight()
        self.assertEqual((code, said.count("start it by hand")), (1, 2))

    def test_existing_release(self):
        self.releases = [{"tag_name": "v0.1.0.0"}]
        self.assertRefused("a release for v0.1.0.0 exists")

    def test_rehearsal_only_warns(self):
        self.runs = {}
        for event, dry_run in (("workflow_dispatch", "true"), ("pull_request", ""), ("pull_request", "false"), ("push", "")):
            with self.subTest(event=event, dry_run=dry_run):
                self.env.update(GITHUB_EVENT_NAME=event, DRY_RUN=dry_run)
                code, said = self.preflight()
                self.assertEqual(code, 0)
                self.assertIn("::warning::", said)
                self.assertNotIn("real=true", Path(self.env["GITHUB_OUTPUT"]).read_text())

    def test_certificates(self):
        report = "Signer #1 certificate DN: {}\nSigner #1 certificate SHA-256 digest: " + "ab" * 32 + "\n"
        self.assertEqual(release.check_certificates(report.format("CN=CoCo VPN"), True), "ab" * 32)
        for name in ("CN=CoCo VPN test build", "CN=CoCo VPN rehearsal"):
            self.assertRaises(release.Refused, release.check_certificates, report.format(name), True)
        self.assertRaises(release.Refused, release.check_certificates, "", True)

    def assemble_windows(self):
        self.env["PLATFORMS"] = "windows"
        built, target = self.root.parent / "built", self.root.parent / "release"
        built.mkdir()
        (built / "CoCoVPN_0.1.0.0_windows_x64.exe").write_bytes(b"installer")
        with contextlib.redirect_stdout(io.StringIO()):
            release.assemble(self.env, built, target)
        return target

    def test_windows_only_files(self):
        target = self.assemble_windows()
        self.assertEqual(sorted(path.name for path in target.iterdir()),
                         ["CoCoVPN_0.1.0.0_windows_x64.exe", "SHA256SUMS.txt"])
        subprocess.run(["sha256sum", "--check", "--quiet", "SHA256SUMS.txt"], cwd=target, check=True)
        self.assertIn("no Android file", release.notes_file(target).read_text())

    def create(self, answer):
        """Runs the draft step; answer is the release GitHub shows afterwards, without its files."""
        target = self.assemble_windows()

        def gh(*command, **_):
            self.commands.append(command)
            assets = [{"name": path.name, "size": path.stat().st_size} for path in target.iterdir()]
            self.releases = [{"tag_name": "v0.1.0.0", "assets": assets, **answer}]
            return ""
        self.patch("run", gh)
        with contextlib.redirect_stdout(io.StringIO()):
            return release.draft(self.env, target)

    def test_creates_one_draft(self):
        self.assertEqual(self.create({"draft": True, "prerelease": True}), 0)
        (command,) = self.commands
        self.assertEqual(command[:4], ("gh", "release", "create", "v0.1.0.0"))
        self.assertLessEqual({"--draft", "--prerelease", "--verify-tag"}, set(command))

    def test_notices_a_release_that_is_no_draft(self):
        self.assertRaises(release.Refused, self.create, {"draft": False, "prerelease": True})

    def test_leaves_an_existing_release_alone(self):
        self.releases = [{"tag_name": "v0.1.0.0"}]
        self.assertRaises(release.Refused, self.create, {"draft": True, "prerelease": True})
        self.assertEqual(self.commands, [])

    def test_moved_tag(self):
        built = self.env["GITHUB_SHA"]
        self.patch("api", lambda path: {"sha": "0" * 40} if "/commits/" in path else [])
        self.assertRaises(release.Refused, self.create, {"draft": True, "prerelease": True})
        self.assertEqual((self.commands, self.env["GITHUB_SHA"]), ([], built))


if __name__ == "__main__":
    unittest.main()
