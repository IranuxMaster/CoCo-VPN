#!/usr/bin/env python3
"""The steps of .github/workflows/release.yml that decide something. Standard library, git, gh and the Android build tools.

  release.py preflight                  may this commit be released? Writes the job outputs.
  release.py assemble INPUT OUTPUT      checks the built files, signs the APK, writes SHA256SUMS.txt and the notes
  release.py draft OUTPUT               creates the draft release and reads it back

How a release is made: docs/ai/RELEASE.md. This script only creates drafts. It never edits, replaces or publishes a
release, and it stops when one exists for the tag. Values come from the environment (see release.yml); the signing key's
password is passed on by variable name and never printed.
"""
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
APP_ID = "site.iranux.cocovpn"
UPSTREAM_VERSION_CODE = 2171  # what every build before 0.1 carried
UNFINISHED = "<!-- unfinished -->"
KEY_VARIABLES = ("ANDROID_RELEASE_KEYSTORE_BASE64", "ANDROID_RELEASE_KEYSTORE_KEY_ALIAS",
                 "ANDROID_RELEASE_KEYSTORE_KEY_PASS")
# Started by hand on the commit before a release; each must have passed there
REQUIRED_RUNS = {"from-source.yml": "the build without prebuilt packages"}
REQUIRED_ANDROID_RUNS = {"android-emulator.yml": "the Android emulator test"}
# Start by themselves, depending on the changed paths. No run is fine, because the release runs the same checks itself.
OTHER_RUNS = ("linux-tests.yml", "windows-build.yml", "android-build.yml")


class Refused(Exception):
    pass


def run(*command, **options):
    return subprocess.run(command, check=True, text=True, stdout=subprocess.PIPE, cwd=ROOT, **options).stdout


def git(*arguments):
    return run("git", *arguments).strip()


def api(path):
    """GET from the GitHub API. None when it does not exist."""
    result = subprocess.run(["gh", "api", path], text=True, capture_output=True)
    if result.returncode:
        if "HTTP 404" in result.stderr:
            return None
        raise Refused(f"GitHub did not answer {path}: {result.stderr.strip()}")
    return json.loads(result.stdout)


def read_version(cmake):
    """(version, Android version code) from the text of CMakeLists.txt."""
    version = re.search(r"set\(AMNEZIAVPN_VERSION (\S+) CACHE", cmake)
    code = re.search(r"set\(APP_ANDROID_VERSION_CODE (\d+)\)", cmake)
    if not version or not code:
        raise Refused("CMakeLists.txt: the version or the Android version code was not found")
    if not re.fullmatch(r"\d+(\.\d+){3}", version[1]):
        raise Refused(f"CMakeLists.txt: the version must be four numbers, not {version[1]}")
    return version[1], int(code[1])


def numbers(version):
    return tuple(int(part) for part in version.split("."))


def releases_of(repository, tag):
    found, page = [], 1
    while True:
        batch = api(f"repos/{repository}/releases?per_page=100&page={page}")
        if batch is None:
            raise Refused("the list of releases could not be read")
        found += [release for release in batch if release["tag_name"] == tag]
        if len(batch) < 100:
            return found
        page += 1


def runs_problem(repository, sha, workflow, purpose=None):
    """What is wrong with the newest run of a workflow on the commit; None when all is well."""
    answer = api(f"repos/{repository}/actions/workflows/{workflow}/runs?head_sha={sha}&per_page=100")
    # A pull request's run tests a merge with main, not the commit itself
    runs = [one for one in (answer or {}).get("workflow_runs", []) if one["event"] != "pull_request"]
    if not runs:
        return f"{workflow} ({purpose}) has not run on this commit: start it by hand" if purpose else None
    newest = max(runs, key=lambda one: one["run_number"])
    state = newest["conclusion"] or newest["status"]
    return None if state == "success" else f"{workflow} on this commit: {state} ({newest['html_url']})"


def problems_of(env, version, code):
    """Everything that stands against releasing this commit."""
    repository, sha, tag = env["GITHUB_REPOSITORY"], env["GITHUB_SHA"], f"v{version}"
    with_android = env["PLATFORMS"] == "both"
    found = []

    if env["GITHUB_REF"] != f"refs/tags/{tag}":
        found.append(f"start the workflow on the tag {tag}, which is the version in CMakeLists.txt; "
                     f"this run is on {env['GITHUB_REF']}")
    if subprocess.run(["git", "merge-base", "--is-ancestor", sha, "origin/main"], cwd=ROOT).returncode:
        found.append("the commit is not on main")

    if code <= UPSTREAM_VERSION_CODE:
        found.append(f"the Android version code {code} must be above {UPSTREAM_VERSION_CODE}")
    for other in git("tag", "--list", "v*").split():
        if other == tag or not re.fullmatch(r"v\d+(\.\d+){3}", other):
            continue
        old_version, old_code = read_version(git("show", f"{other}:CMakeLists.txt"))
        if numbers(version) <= numbers(old_version):
            found.append(f"the version {version} must be above {old_version} (tag {other})")
        if code <= old_code:
            found.append(f"the Android version code {code} must be above {old_code} (tag {other})")

    notes = ROOT / "docs" / "releases" / f"{tag}.md"
    if not notes.is_file():
        found.append(f"docs/releases/{tag}.md is missing")
    elif UNFINISHED in notes.read_text(encoding="utf-8"):
        found.append(f"docs/releases/{tag}.md is still marked as unfinished")

    if with_android:
        missing = [name for name in KEY_VARIABLES if env.get(f"HAS_{name}") != "true"]
        if missing:
            found.append("the Android release key is not set up, so no APK can be released. Missing repository secrets: "
                         + ", ".join(missing) + ". For a release without Android choose the platform windows")

    required = {**REQUIRED_RUNS, **(REQUIRED_ANDROID_RUNS if with_android else {})}
    checks = [(workflow, purpose) for workflow, purpose in required.items()] + [(name, None) for name in OTHER_RUNS]
    found += filter(None, (runs_problem(repository, sha, *check) for check in checks))

    if releases_of(repository, tag):  # drafts are only visible to the job that creates one, which looks again
        found.append(f"a release for {tag} exists")
    return found


def preflight(env):
    version, code = read_version((ROOT / "CMakeLists.txt").read_text(encoding="utf-8"))
    if env["PLATFORMS"] not in ("both", "windows"):
        raise Refused(f"unknown platforms: {env['PLATFORMS']}")
    real = env["GITHUB_EVENT_NAME"] == "workflow_dispatch" and env["DRY_RUN"] == "false"
    found = problems_of(env, version, code)
    kind = "error" if real else "warning"
    for problem in found:
        print(f"::{kind}::{problem}")
    with open(env["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as summary:
        summary.write(f"### CoCo VPN {version}, Android version code {code}\n\n"
                      + ("A draft release will be created." if real and not found else
                         "Refused." if real else "Rehearsal: no release is created.") + "\n\n"
                      + "".join(f"- {problem}\n" for problem in found))
    if real and found:
        return 1
    with open(env["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        output.write(f"version={version}\nreal={str(real).lower()}\nplatforms={env['PLATFORMS']}\n")
    return 0


def build_tool(name):
    folders = [path for path in Path(os.environ["ANDROID_HOME"], "build-tools").iterdir()
               if re.fullmatch(r"\d+\.\d+\.\d+", path.name) and (path / name).is_file()]
    if not folders:
        raise Refused(f"{name} was not found in the Android build tools")
    return str(max(folders, key=lambda path: numbers(path.name)) / name)


def sign_apk(source, target, version, code, env):
    """Replaces the build's throwaway signature by the release key's. Returns the certificate's SHA-256."""
    about = run(build_tool("aapt2"), "dump", "badging", str(source)).splitlines()[0]
    expected = f"package: name='{APP_ID}' versionCode='{code}' versionName='{version}'"
    if not about.startswith(expected):
        raise Refused(f"the APK is not the expected one: {about}")
    run(build_tool("zipalign"), "-c", "4", str(source))
    signer = build_tool("apksigner")
    run(signer, "sign", "--ks", env["KEYSTORE"], "--ks-key-alias", env["KEYSTORE_ALIAS"], "--ks-pass", "env:KEYSTORE_PASS",
        "--key-pass", "env:KEYSTORE_PASS", "--v4-signing-enabled", "false", "--out", str(target), str(source))
    return check_certificates(run(signer, "verify", "--print-certs", str(target)), env["REAL"] == "true")


def check_certificates(report, real):
    names = re.findall(r"certificate DN: (.*)", report)
    prints = re.findall(r"certificate SHA-256 digest: ([0-9a-f]{64})", report)
    if len(set(names)) != 1 or len(set(prints)) != 1:
        raise Refused(f"the APK must have exactly one signing certificate, found: {names}")
    if real and re.search(r"\btest\b|\bcheck\b|rehearsal", names[0], re.IGNORECASE):
        raise Refused(f"the APK is signed with a throwaway key ({names[0]})")
    return prints[0]


def assemble(env, source, target):
    version, code = read_version((ROOT / "CMakeLists.txt").read_text(encoding="utf-8"))
    tag = f"v{version}"
    target.mkdir(parents=True)

    def only(pattern):
        files = list(source.glob(pattern))
        if len(files) != 1:
            raise Refused(f"expected one file {pattern}, found {[path.name for path in files]}")
        return files[0]

    installer = only(f"CoCoVPN_{version}_windows_x64.exe")
    (target / installer.name).write_bytes(installer.read_bytes())
    certificate = None
    if env["PLATFORMS"] == "both":
        apk = target / f"CoCoVPN_{version}_android_arm64-v8a.apk"
        certificate = sign_apk(only(f"CoCoVPN_{version}_android_arm64-v8a_test-signed.apk"), apk, version, code, env)

    sums = "".join(f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}\n" for path in sorted(target.iterdir()))
    (target / "SHA256SUMS.txt").write_text(sums, encoding="utf-8", newline="\n")

    notes = ROOT / "docs" / "releases" / f"{tag}.md"
    text = notes.read_text(encoding="utf-8") if notes.is_file() else ""
    if env["REAL"] == "true" and (not text or UNFINISHED in text):
        raise Refused("the release notes are missing or unfinished")
    server = f"{env['GITHUB_SERVER_URL']}/{env['GITHUB_REPOSITORY']}"
    text += (f"\n---\n\nSource: tag `{tag}`, commit [`{env['GITHUB_SHA'][:12]}`]({server}/commit/{env['GITHUB_SHA']}) "
             f"(`git clone --recurse-submodules --branch {tag} {server}`). "
             f"[Build log]({server}/actions/runs/{env['GITHUB_RUN_ID']}).\n\nSHA-256:\n\n```\n{sums}```\n")
    if certificate:
        text += f"\nSHA-256 of the APK's signing certificate: `{certificate}`\n"
    else:
        text += "\nThis release has no Android file.\n"
    # Beside the folder, because everything in the folder is attached to the release
    notes_file(target).write_text(text, encoding="utf-8", newline="\n")
    print(text)
    return 0


def notes_file(target):
    return target.with_name(target.name + "-notes.md")


def create_command(repository, tag, version, notes, files):
    return ["gh", "release", "create", tag, *files, "--repo", repository, "--draft", "--prerelease", "--verify-tag",
            "--title", f"CoCo VPN {version} (beta)", "--notes-file", notes]


def draft(env, target):
    version, _ = read_version((ROOT / "CMakeLists.txt").read_text(encoding="utf-8"))
    repository, tag = env["GITHUB_REPOSITORY"], f"v{version}"
    if env["GITHUB_REF"] != f"refs/tags/{tag}":
        raise Refused(f"this run is not on the tag {tag}")
    commit = api(f"repos/{repository}/commits/tags/{tag}")
    if not commit or commit["sha"] != env["GITHUB_SHA"]:
        raise Refused(f"the tag {tag} no longer points to the commit that was built")
    if releases_of(repository, tag):
        raise Refused(f"a release for {tag} exists. This workflow does not change it. "
                      "If it is an old draft, delete it by hand and start again")

    files = sorted(target.iterdir())
    print(run(*create_command(repository, tag, version, str(notes_file(target)), [str(path) for path in files])))

    created = releases_of(repository, tag)
    if len(created) != 1 or created[0]["draft"] is not True or created[0]["prerelease"] is not True:
        raise Refused(f"the release of {tag} is not a single draft: look at it now")
    attached = {asset["name"]: asset["size"] for asset in created[0]["assets"]}
    if attached != {path.name: path.stat().st_size for path in files}:
        raise Refused(f"the draft does not hold the expected files: {attached}. Delete it by hand and start again")
    print("The draft holds: " + ", ".join(sorted(attached)))
    return 0


def main(arguments):
    try:
        if arguments == ["preflight"]:
            return preflight(os.environ)
        if len(arguments) == 3 and arguments[0] == "assemble":
            return assemble(os.environ, Path(arguments[1]).resolve(), Path(arguments[2]).resolve())
        if len(arguments) == 2 and arguments[0] == "draft":
            return draft(os.environ, Path(arguments[1]).resolve())
    except Refused as problem:
        print(f"::error::{problem}")
        return 1
    sys.exit(__doc__)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
