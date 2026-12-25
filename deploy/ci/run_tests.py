#!/usr/bin/env python3
"""Runs every CTest test of a Linux build against the server linux-fixtures.sh prepared.

    run_tests.py BUILD_DIR    (COCO_CI_DIR as for linux-fixtures.sh, COCO_TEST_DNSTT_CLIENT, QT_ROOT_DIR)

Stricter than ctest, where a test that skips its cases counts as passed: a skip, a number of cases other than the one
in tests.manifest, a test that is not listed there, or a secret of this run (secret_values.py) in the output or in the
app's own log is a failure. All tests run, then the result is one exit code. The output of a test is printed when it
has ended, because only then are all of its secrets known.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import time
import xml.etree.ElementTree as ET
from pathlib import Path

import make_test_data
import secret_values

HERE = Path(__file__).resolve().parent
TEST_TIMEOUT = 45 * 60


def read_manifest() -> list:
    """[(group, test, cases, kinds of secrets it makes)] in the order of the file."""
    result, group = [], ""
    for line in (HERE / "tests.manifest").read_text().splitlines():
        heading = re.match(r"# group (\w+):", line)
        if heading:
            group = heading.group(1)
        elif line and not line.startswith("#"):
            name, cases, *kinds = line.split()
            result.append((group, name, int(cases), kinds[0].split(",") if kinds else []))
    return result


def ctest_commands(build_dir: Path) -> dict:
    listing = subprocess.run(["ctest", "--test-dir", str(build_dir), "--show-only=json-v1"],
                             check=True, capture_output=True, text=True).stdout
    return {test["name"]: test.get("command", []) for test in json.loads(listing)["tests"]}


def print_checked(text: str, values: secret_values.SecretValues) -> set:
    """Prints text without secrets and returns the kinds of secrets that were in it. The log is public."""
    text, kinds = values.cut(text)
    # "::" at the start of a line would be a command to GitHub
    print(re.sub(r"^(?=[ \t]*::)", " .", text, flags=re.M), flush=True)
    return kinds


def check_app_logs(log_dir: Path, values: secret_values.SecretValues) -> tuple:
    """What the app wrote to its own log files: (size, kinds of secrets in it). Never printed."""
    text = "\n".join(path.read_text(errors="replace") for path in log_dir.rglob("*.log"))
    return len(text.strip()), values.cut(text)[1]


def run_test(name: str, command: list, cases: int, env: dict, work_dir: Path, values: secret_values.SecretValues,
             made_kinds: list = ()) -> str:
    """Runs one test and returns what is wrong with it, or an empty string."""
    report = work_dir / f"{name}.xml"
    report.unlink(missing_ok=True)
    log_dir = Path(env["XDG_DATA_HOME"])
    shutil.rmtree(log_dir, ignore_errors=True)
    log_dir.mkdir()
    known = {kind: values.count(kind) for kind in made_kinds}

    with secret_values.ContainerWatcher(values):
        process = subprocess.run(["timeout", "--kill-after=30", str(TEST_TIMEOUT), *command,
                                  "-o", "-,txt", "-o", f"{report},junitxml"],
                                 env=env, cwd=work_dir, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                 text=True, errors="replace")
    secret_values.add_folder(values, Path(env["COCO_TEST_EXPORT_DIR"]))
    code = process.returncode

    print(f"::group::{name}", flush=True)
    printed = print_checked(process.stdout, values)
    print("::endgroup::", flush=True)
    log_size, logged = check_app_logs(log_dir, values)
    if made_kinds:
        found = ", ".join(f"{values.count(kind) - known[kind]} {kind}" for kind in made_kinds)
        print(f"Looked for this run's secrets, among them from this test: {found}. "
              f"Read {len(process.stdout)} characters of output and {log_size} of the app's log.", flush=True)

    problems = []
    if code != 0:
        problems.append(f"exit code {code}" + (" (timeout)" if code in (124, 137) else ""))
    problems += [f"{kind} in the output" for kind in sorted(printed)]
    problems += [f"{kind} in the app's log" for kind in sorted(logged)]
    # Without these two the check for secrets would pass because it had nothing to look for or to look at.
    problems += [f"found no {kind} to check for" for kind in made_kinds if values.count(kind) == known[kind]]
    if made_kinds and not log_size:
        problems.append("the app wrote no log")
    try:
        found = ET.parse(report).getroot().iter("testcase")
        passed = 0
        for case in found:
            if case.find("skipped") is not None:
                problems.append(f"skipped {case.get('name')}")
            elif case.find("failure") is not None or case.find("error") is not None:
                problems.append(f"failed {case.get('name')}")
            else:
                passed += 1
        if passed != cases:
            problems.append(f"{passed} cases passed, tests.manifest says {cases}")
    except (OSError, ET.ParseError):
        problems.append("no report")
    return "; ".join(problems)


def empty_server():
    """Removes what the app installed, as its scripts name it."""
    subprocess.run("docker ps -aq --filter name=amnezia | xargs -r docker rm -f; sudo rm -rf /opt/amnezia",
                   shell=True, check=True, stdout=subprocess.DEVNULL)


def show_server_state(ci_dir: Path, values: secret_values.SecretValues):
    print("::group::State of the server after the failure", flush=True)
    print_checked(subprocess.run(
        f"docker ps -a; docker network ls; sudo ss -lunp; sudo tail -n 60 '{ci_dir}/unbound.log'",
        shell=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace").stdout, values)
    print("::endgroup::", flush=True)


class Service:
    """The app's background service, as root, for ConnectionTest."""

    def __init__(self, build_dir: Path, env: dict):
        self.binary = next((build_dir / "service/server").glob("*VPN-service"))  # the name depends on the branding
        self.env = env
        self.process = None

    def running(self) -> bool:
        return subprocess.run(["sudo", "pgrep", "-x", "-f", str(self.binary)], stdout=subprocess.DEVNULL).returncode == 0

    def __enter__(self):
        self.process = subprocess.Popen(["sudo", "env", f"LD_LIBRARY_PATH={self.env['LD_LIBRARY_PATH']}",
                                         "QT_QPA_PLATFORM=offscreen", str(self.binary)],
                                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(3)
        return self

    def __exit__(self, *_):
        subprocess.run(["sudo", "pkill", "-x", "-f", str(self.binary)])
        self.process.wait(timeout=30)


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    build_dir = Path(sys.argv[1]).resolve()
    ci_dir = Path(os.environ["COCO_CI_DIR"]).resolve()
    work_dir = ci_dir / "work"
    export_dir = ci_dir / "exports"
    for folder in (work_dir, export_dir):
        folder.mkdir(mode=0o700, exist_ok=True)

    env = dict(os.environ)
    env.update(line.split("=", 1) for line in (ci_dir / "env").read_text().splitlines())
    env.update({
        "QT_QPA_PLATFORM": "offscreen",
        "QTEST_FUNCTION_TIMEOUT": "7200000",
        "LD_LIBRARY_PATH": f"{build_dir}/client/tests:{os.environ['QT_ROOT_DIR']}/lib",
        "COCO_TEST_EXPORT_DIR": str(export_dir),
        "BACKUP_PATH": str(ci_dir / "backup.json"),
        # Where the app keeps its log, which TestCoreController turns on
        "XDG_DATA_HOME": str(work_dir / "app-data"),
        "COCO_TEST_APP_LOG": "1",
    })
    values = secret_values.SecretValues()
    values.add("ssh-password", env["SELF_HOSTED_SERVER_PASSWORD"])

    manifest = read_manifest()
    commands = ctest_commands(build_dir)
    results = {name: "not in deploy/ci/tests.manifest" for name in commands.keys() - {test[1] for test in manifest}}
    keys_ready = False
    for group, name, cases, made_kinds in manifest:
        started = time.monotonic()
        problem = ""
        if not commands.get(name):
            problem = "not built"
        elif group == "server" and not made_kinds:
            problem = "tests.manifest does not say which secrets it makes"
        elif group == "server":
            empty_server()
            problem = run_test(name, commands[name], cases, env, work_dir, values, made_kinds)
            if problem:
                show_server_state(ci_dir, values)
        else:
            if group in ("data", "service") and not keys_ready:
                try:
                    env.update(make_test_data.make(export_dir))
                    keys_ready = True
                except (OSError, ValueError) as error:
                    problem = f"no test keys: {type(error).__name__}"
            if not problem and group == "service":
                with Service(build_dir, env) as service:
                    before = service.running()
                    problem = run_test(name, commands[name], cases, env, work_dir, values)
                    if not (before and service.running()):
                        problem = "; ".join(filter(None, [problem, "the service did not keep running"]))
            elif not problem:
                problem = run_test(name, commands[name], cases, env, work_dir, values)
        results[name] = problem
        print(f"{'FAIL' if problem else 'ok  '} {name} ({time.monotonic() - started:.0f} s) {problem}", flush=True)

    failed = [name for name, problem in results.items() if problem]
    table = ["| Test | Result |", "|---|---|"]
    table += [f"| {name} | {problem or 'passed'} |" for name, problem in results.items()]
    table.append(f"\n{len(results) - len(failed)} of {len(results)} tests passed, no case skipped in those.")
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as summary:
            summary.write("\n".join(table) + "\n")
    print("\n".join(table))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
