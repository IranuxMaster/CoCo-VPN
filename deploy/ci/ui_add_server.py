#!/usr/bin/env python3
"""Adds a server in the real app the way a user does, and checks the questions about its identity.

    ui_add_server.py BUILD_DIR    (after linux-fixtures.sh; COCO_CI_DIR and QT_ROOT_DIR as for run_tests.py)

Runs the built client on a virtual screen, finds texts on it by OCR and clicks them. The server is this machine: an
SSH server of this script's own, whose host key can be changed and whose log shows whether the app tried to sign in.
Pictures of every step go to $COCO_CI_DIR/ui; the page with the password is left out.

The output is printed at the end, because only then are all secrets of the run known. A secret in it, or in what the app
itself wrote, is a failure (secret_values.py). Not checked: the pictures, and a secret that OCR misread.
"""
import base64
import contextlib
import csv
import difflib
import io
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import secret_values
from run_tests import print_checked

DISPLAY = ":97"
PORT = 2223
WIDTH, HEIGHT = 600, 800  # the size the app has on Windows
# How the screen is prepared for OCR: enlarged, with more contrast for gray texts on black
GRAY_TEXT = ["-level", "5%,45%", "-negate"]
# and with every surface, such as a light button, turned into the same white
FLAT = ["(", "+clone", "-statistic", "Median", "25x25", ")", "-compose", "difference", "-composite",
        "-evaluate", "multiply", "3", "-negate"]
# What the quick installation makes, so what the check for secrets has to find
MADE_KINDS = ("wireguard-private-key", "wireguard-preshared-key")
READINGS = {"plain": (3, []), "gray": (3, GRAY_TEXT), "small": (2, GRAY_TEXT), "flat": (3, FLAT)}


def run(*command, **options) -> str:
    return subprocess.run(command, check=True, capture_output=True, text=True, **options).stdout


def letters(text: str) -> str:
    """Only what OCR reads reliably: no case, spaces or punctuation, and one letter for those that look alike."""
    text = re.sub(r"[^a-z0-9]", "", text.lower())
    return text.translate(str.maketrans("01l5", "oiis"))


class Server:
    """An sshd with its own host key and a log in which every sign-in attempt shows."""

    def __init__(self, folder: Path, user: str):
        self.folder = folder
        self.user = user
        self.process = None
        self.log = folder / "sshd.log"

    def start(self) -> str:
        """Starts with a new host key and returns its fingerprint."""
        self.stop()
        key = self.folder / "host_key"
        for old in (key, key.with_suffix(".pub")):
            old.unlink(missing_ok=True)
        run("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(key))
        config = self.folder / "sshd_config"
        config.write_text(f"Port {PORT}\nListenAddress 127.0.0.1\nHostKey {key}\nPidFile none\nAllowUsers {self.user}\n"
                          "PasswordAuthentication yes\nKbdInteractiveAuthentication no\nUsePAM no\nStrictModes no\n"
                          "MaxStartups 100:30:200\nMaxSessions 100\nLogLevel DEBUG1\n")
        self.process = subprocess.Popen(["sudo", "/usr/sbin/sshd", "-D", "-f", str(config), "-E", str(self.log)],
                                        start_new_session=True)
        time.sleep(1)
        return run("ssh-keygen", "-lf", f"{key}.pub").split()[1].removeprefix("SHA256:")

    def stop(self):
        if self.process:
            run("sudo", "pkill", "-f", f"[s]shd -D -f {self.folder}/sshd_config")
            self.process.wait(timeout=10)
            self.process = None

    def lines(self, text: str) -> int:
        return run("sudo", "cat", str(self.log)).count(text) if self.log.exists() else 0

    def sign_in_attempts(self) -> int:
        return self.lines("userauth-request for user")

    def connections(self) -> int:
        return self.lines("Connection from ")


class Screen:
    def __init__(self, folder: Path):
        self.folder = folder
        self.window = ""
        self.shots = 0

    def key(self, *args, **options):
        run("xdotool", *args, **options)

    def grab(self, path: Path):
        run("import", "-window", self.window, str(path))

    def words(self) -> list:
        """[(text, x, y, line)] in window coordinates. Read in several ways: each finds texts that the others miss."""
        shot = self.folder / "now.png"
        self.grab(shot)
        with ThreadPoolExecutor() as pool:
            return [word for words in pool.map(lambda name: self.read(shot, name), READINGS) for word in words]

    def read(self, shot: Path, name: str) -> list:
        scale, contrast = READINGS[name]
        big = self.folder / f"now-{name}.png"
        run("convert", str(shot), "-colorspace", "Gray", *contrast, "-resize", f"{scale * 100}%", str(big))
        table = run("tesseract", str(big), "-", "--psm", "11", "tsv", env={**os.environ, "OMP_THREAD_LIMIT": "1"})
        found = []
        for row in csv.DictReader(table.splitlines(), delimiter="\t", quoting=csv.QUOTE_NONE):
            if (row["text"] or "").strip():
                x = (int(row["left"]) + int(row["width"]) / 2) / scale
                y = (int(row["top"]) + int(row["height"]) / 2) / scale
                found.append((row["text"], x, y, (name, row["block_num"], row["par_num"], row["line_num"])))
        return found

    @staticmethod
    def matches(words: list, phrase: str, alone: bool = False) -> list:
        """The places (x, y) of the phrase, top to bottom. It must stand on one line; alone: with nothing else on it."""
        lines, places = {}, []
        for word in words:
            lines.setdefault(word[3], []).append(word)
        count, wanted = len(phrase.split()), letters(phrase)
        for line in lines.values():
            if alone and len(line) != count:
                continue
            for start in range(len(line) - count + 1):
                part = line[start:start + count]
                if difflib.SequenceMatcher(None, letters("".join(w[0] for w in part)), wanted).ratio() >= 0.9:
                    places.append((sum(w[1] for w in part) / count, sum(w[2] for w in part) / count))
        return sorted(places, key=lambda place: place[1])

    @staticmethod
    def contains(words: list, text: str, likeness: float = 0.9) -> bool:
        """Whether the text is on screen, also when it is broken into lines."""
        wanted = letters(text)
        for reading in READINGS:
            screen = letters("".join(w[0] for w in words if w[3][0] == reading))
            for start in range(max(1, len(screen) - len(wanted) + 1)):
                matcher = difflib.SequenceMatcher(None, screen[start:start + len(wanted)], wanted, autojunk=False)
                if matcher.quick_ratio() >= likeness and matcher.ratio() >= likeness:
                    return True
        return False

    def until(self, look, text: str, seconds: float):
        end = time.monotonic() + seconds
        while True:
            words = self.words()
            found = look(words)
            if found:
                print(f"  sees \"{text}\"", flush=True)
                return found
            if time.monotonic() > end:
                raise AssertionError(f"\"{text}\" did not appear. On screen: " + " ".join(w[0] for w in words))
            time.sleep(0.5)

    def find(self, phrase: str, alone: bool) -> tuple:
        """Waits for the phrase and returns the lowest place where it stands: that is where buttons are."""
        only_alone = time.monotonic() + (10 if alone else 0)  # later also next to an icon that OCR took for a letter

        def look(words: list) -> list:
            found = self.matches(words, phrase, alone=True)
            return found or (self.matches(words, phrase) if time.monotonic() >= only_alone else [])

        return self.until(look, phrase, 30)[-1]

    def wait(self, text: str, seconds: float = 30):
        self.until(lambda words: self.contains(words, text), text, seconds)

    def shows(self, text: str) -> bool:
        return self.contains(self.words(), text)

    def shows_code(self, fingerprint: str) -> bool:
        """Whether this fingerprint, not just any, is on screen. OCR misreads a few of its 43 letters."""
        return self.contains(self.words(), fingerprint, 0.8)

    def click_at(self, x: float, y: float):
        self.key("mousemove", "--window", self.window, str(round(x)), str(round(y)), "click", "1")
        self.key("mousemove", "--window", self.window, "2", "2")  # the pointer would hide text from OCR
        time.sleep(0.7)

    def click(self, phrase: str, alone: bool = True):
        # Once more after the page has settled: it may still be sliding in.
        self.find(phrase, alone)
        time.sleep(0.5)
        self.click_at(*self.find(phrase, alone))

    def save(self, name: str):
        self.shots += 1
        self.grab(self.folder / f"{self.shots:02}-{name}.png")


class App:
    def __init__(self, build_dir: Path, folder: Path, screen: Screen, *arguments: str):
        """Started again with the same folder, it finds its settings."""
        self.screen = screen
        home = folder / "home"
        home.mkdir(exist_ok=True)
        runtime = folder / "runtime"
        runtime.mkdir(mode=0o700, exist_ok=True)
        binary = next(f for f in (build_dir / "client").glob("*VPN") if f.is_file())  # the name depends on the branding
        env = {**os.environ, "DISPLAY": DISPLAY, "HOME": str(home), "XDG_RUNTIME_DIR": str(runtime),
               "LANG": "en_US.UTF-8", "QT_QPA_PLATFORM": "xcb", "QT_QUICK_BACKEND": "software",
               "QT_FORCE_STDERR_LOGGING": "1",
               "LD_LIBRARY_PATH": f"{build_dir}/client:{os.environ['QT_ROOT_DIR']}/lib"}
        for name in ("XDG_CONFIG_HOME", "XDG_DATA_HOME", "SELF_HOSTED_SERVER_PASSWORD"):
            env.pop(name, None)
        self.log = open(folder / "app.log", "w")
        self.process = subprocess.Popen([str(binary), *arguments], env=env, stdout=self.log, stderr=subprocess.STDOUT)
        self.screen.window = self.find_window()
        screen.key("windowsize", "--sync", screen.window, str(WIDTH), str(HEIGHT))
        screen.key("windowmove", screen.window, "0", "0")
        screen.key("windowactivate", "--sync", screen.window)
        time.sleep(2)

    def find_window(self) -> str:
        for _ in range(60):
            if self.process.poll() is not None:
                raise AssertionError(f"The app ended with code {self.process.returncode}")
            found = subprocess.run(["xdotool", "search", "--onlyvisible", "--name", "CoCo VPN"],
                                   capture_output=True, text=True).stdout.split()
            if found:
                return found[-1]
            time.sleep(1)
        raise AssertionError("The app's window did not appear")

    def stop(self):
        self.process.send_signal(signal.SIGTERM)
        try:
            self.process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.process.kill()


class Walk:
    """The steps, in the order a user takes them."""

    def __init__(self, screen: Screen, server: Server, password: str):
        self.screen = screen
        self.server = server
        self.password = password

    def step(self, text: str):
        print(f"- {text}", flush=True)

    def refused(self, attempts: int):
        assert self.server.sign_in_attempts() == attempts, "The app tried to sign in to a server that is not confirmed"
        print("  no sign-in attempt in the server's log", flush=True)

    def enter_credentials(self):
        """No picture is taken from here until the page is left."""
        screen = self.screen
        screen.wait("Configure your server")
        assert not screen.shows("Don't have a server"), "A link to the website is offered, but it is off in this build"
        for label, value in (("Server IP address", f"127.0.0.1:{PORT}"), ("SSH Username", self.server.user),
                             ("Password or SSH private key", self.password)):
            screen.click(label, alone=False)
            # Through a pipe: arguments of a process are visible to others.
            screen.key("type", "--delay", "20", "--file", "-", input=value)
        screen.click("Continue")

    def tab(self, number: int, expected: str):
        """Home, share, settings, plus: pictures without a text, in the bar at the bottom (PageStart.qml)."""
        for _ in range(3):
            self.screen.click_at(96 + (WIDTH - 192) * (number + 0.5) / 4, HEIGHT - 32)
            time.sleep(1)
            if self.screen.shows(expected):
                return
        self.screen.wait(expected, 1)

    def add_server(self, code: str):
        screen, server = self.screen, self.server
        self.step("Start, choose the user's own server and enter its address and password")
        screen.save("start")
        screen.click("Let's get started")
        screen.wait("Self-hosted VPN")
        for text in ("Buy a server from webpack", "I have nothing"):
            assert not screen.shows(text), f"\"{text}\" is offered, but it is off in this build"
        screen.save("ways-to-connect")
        screen.click("Self-hosted VPN")
        self.enter_credentials()

        self.step("The app asks about the server before it signs in")
        screen.wait("Is this your server")
        screen.wait("If you just created this server")
        assert server.connections() > 0, "The app did not contact the server"
        assert screen.shows_code(code), "The code on screen is not the server's"
        print("  the code on screen is the server's", flush=True)
        screen.save("question")
        self.refused(0)

        self.step("Cancel: nothing happens; Continue asks again")
        screen.click("Cancel")
        self.refused(0)
        screen.click("Continue")
        screen.wait("Is this your server")

        self.step("Add this server: the app signs in and the installation goes on")
        screen.click("Add this server")
        screen.wait("Choose Installation Type", 60)
        assert server.sign_in_attempts() > 0, "The server's log shows no sign-in"
        screen.save("accepted")
        screen.click("Continue")
        screen.wait("Installing")
        screen.save("installing")
        screen.wait("Split tunneling disabled", 15 * 60)  # on the home page
        containers = run("docker", "ps", "--filter", "name=amnezia", "--format", "{{.Names}}").split()
        assert containers, "No container was installed"
        print(f"  installed: {', '.join(containers)}", flush=True)
        screen.save("installed")

    def server_settings(self):
        screen = self.screen
        self.tab(2, "Backup")
        screen.click("Servers")
        screen.click("127.0.0.1", alone=False)
        screen.click("Management")
        screen.wait("Server identity")

    def changed_key(self, old: str, new: str):
        screen, server = self.screen, self.server
        attempts = server.sign_in_attempts()

        self.step("The server has another key now. Adding it again is refused, without a way to accept the key")
        self.tab(3, "Self-hosted VPN")
        screen.click("Self-hosted VPN")
        self.enter_credentials()
        screen.wait("open its settings, choose Server identity")
        assert not screen.shows("Yes, I reinstalled this server"), "A changed key can be accepted while adding a server"
        screen.save("changed-when-adding")
        self.refused(attempts)
        screen.click("Close")

        self.step("An ordinary action on the saved server is refused too")
        self.server_settings()
        screen.save("server-settings")
        screen.click("Check the server for previously", alone=False)
        screen.wait("open its settings, choose Server identity")
        screen.save("changed-in-an-action")
        self.refused(attempts)
        screen.click("Close")

        self.step("Server identity shows both codes; replacing takes two steps")
        screen.click("Server identity")
        screen.wait("Did you reinstall or rebuild this server")
        assert screen.shows_code(old) and screen.shows_code(new), "The saved and the new code should be on screen"
        print("  both codes are on screen", flush=True)
        screen.save("changed-in-settings")
        screen.click("Yes, I reinstalled this server")
        screen.wait("Replace the saved code")
        screen.save("replace")
        time.sleep(1)
        self.refused(attempts)
        screen.click("Replace")
        screen.wait("Server identity saved", 10)
        screen.save("replaced")

        self.step("The same action works again")
        time.sleep(4)  # the message covers the page
        screen.click("Check the server for previously", alone=False)
        for _ in range(60):
            if server.sign_in_attempts() > attempts:
                break
            time.sleep(1)
        assert server.sign_in_attempts() > attempts, "The app did not sign in with the new key"
        print("  the app signs in again", flush=True)
        time.sleep(5)
        screen.save("action-works")


def check_secrets(output: str, app_log: Path, values: secret_values.SecretValues) -> list:
    """Prints the output without secrets and returns what is wrong. The app's log is never printed."""
    problems = [f"{kind} in the output" for kind in sorted(print_checked(output, values))]
    log = app_log.read_text(errors="replace") if app_log.exists() else ""
    problems += [f"{kind} in the app's log" for kind in sorted(values.cut(log)[1])]
    if not log.strip():
        problems.append("the app wrote no log")
    problems += [f"found no {kind} to check for" for kind in MADE_KINDS if not values.count(kind)]
    found = ", ".join(f"{values.count(kind)} {kind}" for kind in MADE_KINDS)
    print(f"Looked for this run's secrets, among them {found}. "
          f"Read {len(output)} characters of output and {len(log)} of the app's log.", flush=True)
    return problems


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    if os.environ.get("GITHUB_ACTIONS") != "true":
        print("This script installs containers on the machine it runs on; it only runs on a CI runner.", file=sys.stderr)
        return 1
    ci_dir = Path(os.environ["COCO_CI_DIR"]).resolve()
    values = dict(line.split("=", 1) for line in (ci_dir / "env").read_text().splitlines())
    work = ci_dir / "ui-work"
    pictures = ci_dir / "ui"
    for folder in (work, pictures):
        shutil.rmtree(folder, ignore_errors=True)
        folder.mkdir(mode=0o700)
    os.environ["DISPLAY"] = DISPLAY

    secrets = secret_values.SecretValues()
    secrets.add("ssh-password", values["SELF_HOSTED_SERVER_PASSWORD"])
    output = io.StringIO()
    code = 1
    try:
        with contextlib.redirect_stdout(output), secret_values.ContainerWatcher(secrets):
            code = walk_through(Path(sys.argv[1]).resolve(), values, work, pictures)
    finally:
        problems = check_secrets(output.getvalue(), work / "app.log", secrets)
        for problem in problems:
            print(f"FAIL {problem}", flush=True)
    return 1 if problems else code


def walk_through(build_dir: Path, values: dict, work: Path, pictures: Path) -> int:
    helpers = [subprocess.Popen(["Xvfb", DISPLAY, "-screen", "0", "1000x900x24"], stderr=subprocess.DEVNULL)]
    time.sleep(2)
    helpers.append(subprocess.Popen(["openbox"], stderr=subprocess.DEVNULL))
    time.sleep(1)
    screen = Screen(pictures)
    server = Server(work, values["SELF_HOSTED_SERVER_USER_NAME"])
    app = None
    try:
        first = server.start()
        app = App(build_dir, work, screen)
        walk = Walk(screen, server, values["SELF_HOSTED_SERVER_PASSWORD"])
        walk.add_server(first)
        walk.changed_key(first, server.start())
        print("ok   the server was added, a changed key was refused and replaced only in the server's settings")
        return 0
    except (AssertionError, subprocess.CalledProcessError) as error:
        # Never the arguments or the input of a command that failed.
        print(f"FAIL {error if isinstance(error, AssertionError) else error.cmd[0] + ' failed'}", flush=True)
        if screen.window and not screen.shows("Configure your server"):
            screen.save("failure")
            # Artifacts need a download; the log is at hand.
            small = subprocess.run(["convert", str(max(pictures.glob("*-failure.png"))), "-colors", "16", "png8:-"],
                                   check=True, capture_output=True).stdout
            print(f"picture (base64, png): {base64.b64encode(small).decode()}")
        return 1
    finally:
        if app:
            app.stop()
        server.stop()
        for helper in reversed(helpers):
            helper.terminate()
        for picture in pictures.glob("now*.png"):
            picture.unlink()


if __name__ == "__main__":
    sys.exit(main())
