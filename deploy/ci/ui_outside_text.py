#!/usr/bin/env python3
"""Checks in the real app that a server's name is shown as text, whatever it holds.

    ui_outside_text.py BUILD_DIR    (COCO_CI_DIR and QT_ROOT_DIR as for run_tests.py)

Two keys are added whose server names hold an image tag and a link. The image's address is a listener of this script:
the app must show the tags as they are and must not contact that address. Pictures go to $COCO_CI_DIR/ui-text.
"""
import base64
import json
import os
import shutil
import socket
import subprocess
import sys
import threading
import time
from pathlib import Path

from ui_add_server import DISPLAY, HEIGHT, WIDTH, App, Screen


class Listener:
    """Counts connections to a port of this machine and closes them."""

    def __init__(self):
        self.count = 0
        self.socket = socket.create_server(("127.0.0.1", 0))
        self.port = self.socket.getsockname()[1]
        threading.Thread(target=self.accept, daemon=True).start()
        socket.create_connection(("127.0.0.1", self.port)).close()
        time.sleep(0.5)
        assert self.count == 1, "The listener does not notice a connection"
        self.count = 0

    def accept(self):
        while True:
            self.socket.accept()[0].close()
            self.count += 1


def key(name: str, host: str) -> str:
    """A key as another CoCo makes it. It holds no usable connection."""
    server = {"description": name, "hostName": host, "defaultContainer": "amnezia-xray",
              "containers": [{"container": "amnezia-xray", "xray": {"last_config": "{}"}}]}
    return "vpn://" + base64.urlsafe_b64encode(json.dumps(server).encode()).decode().rstrip("=")


def check(app: App, screen: Screen, listener: Listener, text: str, picture: str):
    print(f"- {picture}", flush=True)
    contacted = "The app contacted the address in a server's name"
    screen.save(picture)
    try:
        screen.wait(text, 10)  # at once: a message leaves the screen after a few seconds
    except AssertionError as error:
        raise AssertionError(f"{contacted}. {error}" if listener.count else str(error)) from error
    time.sleep(3)
    assert app.process.poll() is None, "The app ended"
    assert listener.count == 0, contacted
    print("  no connection to the address in the name", flush=True)


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    build_dir = Path(sys.argv[1]).resolve()
    ci_dir = Path(os.environ["COCO_CI_DIR"]).resolve()
    work, pictures = ci_dir / "ui-text-work", ci_dir / "ui-text"
    for folder in (work, pictures):
        shutil.rmtree(folder, ignore_errors=True)
        folder.mkdir(mode=0o700)
    os.environ["DISPLAY"] = DISPLAY
    helpers = [subprocess.Popen(["Xvfb", DISPLAY, "-screen", "0", "1000x900x24"], stderr=subprocess.DEVNULL)]
    time.sleep(2)
    helpers.append(subprocess.Popen(["openbox"], stderr=subprocess.DEVNULL))
    time.sleep(1)
    screen, app = Screen(pictures), None
    try:
        listener = Listener()
        image = f'<img src="http://127.0.0.1:{listener.port}/name" width="40" height="40">'
        host = f'<img src="http://127.0.0.1:{listener.port}/host" width="40" height="40">'

        app = App(build_dir, work, screen, "--import", key(image, host))
        check(app, screen, listener, "img src", "image-on-home-page")
        app.stop()
        app = App(build_dir, work, screen, "--import", key('<a href="x">link</a> two', "192.0.2.1"))
        check(app, screen, listener, "a href", "link-on-home-page")

        for _ in range(3):  # settings: the third picture in the bar at the bottom (PageStart.qml)
            screen.click_at(96 + (WIDTH - 192) * 2.5 / 4, HEIGHT - 32)
            time.sleep(1)
            if screen.shows("Backup"):
                break
        screen.click("Servers")
        check(app, screen, listener, "img src", "server-list")
        screen.click("192.0.2.1")
        screen.click("Management")
        check(app, screen, listener, "a href", "server-page")
        screen.click("Remove server from application")
        screen.click("Continue")
        check(app, screen, listener, "a href", "message-after-removing")
        print("ok   server names are shown as text")
        return 0
    except (AssertionError, subprocess.CalledProcessError) as error:
        print(f"FAIL {error if isinstance(error, AssertionError) else error.cmd[0] + ' failed'}", flush=True)
        if screen.window:
            screen.save("failure")
        return 1
    finally:
        if app:
            app.stop()
        for helper in reversed(helpers):
            helper.terminate()
        for picture in pictures.glob("now*.png"):
            picture.unlink()


if __name__ == "__main__":
    sys.exit(main())
