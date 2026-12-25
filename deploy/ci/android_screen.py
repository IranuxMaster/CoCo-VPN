"""Reads raw Android screenshots (adb exec-out screencap) for the emulator test.

page FILE    exit code 0 when the picture shows a page, 1 when the window is blank
button FILE  prints "x y", the middle of the lowest wide light button; exit code 1 when there is none
preview FILE prints a small copy of the picture as a base64 PNG, so that it can be seen from the job log alone
ring FILE    prints "x y off" or "x y on", the middle of the home page's round connect button and its state, read from
             the ring's colour; exit code 1 when there is no complete ring in either colour (also while connecting)

Exit code 2: not a readable screenshot.
"""
import base64
import math
import struct
import sys
import zlib
from collections import Counter

RGBA_8888 = 1
MIN_COLOURS = 24
MAX_SHARE = 0.995
BUTTON_COLOUR = (0xD7, 0xD8, 0xDB)  # AmneziaStyle.color.paleGray, the default of BasicButtonType
RING_COLOURS = {"off": BUTTON_COLOUR, "on": (0xFB, 0xB2, 0x6A)}  # ConnectButton.qml: paleGray, goldenApricot
RING_WIDTHS = (0.25, 0.75)  # the ring's diameter, as a share of the screen width
MIN_BUTTON_SHARE = 0.015  # of the screen height


class Screen:
    def __init__(self, data):
        if len(data) < 16:
            raise ValueError("no picture")
        self.width, self.height, pixel_format = struct.unpack_from("<III", data)
        self.header = len(data) - self.width * self.height * 4  # 12 bytes on old Android versions, 16 on newer ones
        if pixel_format != RGBA_8888 or self.header not in (12, 16):
            raise ValueError(f"unexpected picture: {self.width}x{self.height}, format {pixel_format}, {len(data)} bytes")
        self.data = data

    def row(self, y):
        start = self.header + y * self.width * 4
        return self.data[start:start + self.width * 4]

    def is_page(self):
        # Leave out the status bar and the navigation bar, which Android draws itself.
        colours = Counter()
        for y in range(self.height // 10, self.height - self.height // 10, 4):
            colours.update(struct.iter_unpack("<I", self.row(y)))
        share = colours.most_common(1)[0][1] / sum(colours.values())
        print(f"{len(colours)} colours, the main one covers {share:.1%}")
        return len(colours) >= MIN_COLOURS and share <= MAX_SHARE

    def button(self):
        # The text is in the middle, so a button row is one that has the button's colour near both ends.
        columns = [self.width * percent // 100 for percent in (12, 16, 20, 80, 84, 88)]

        def in_button(y):
            row = self.row(y)
            return all(abs(row[x * 4 + i] - BUTTON_COLOUR[i]) <= 3 for x in columns for i in range(3))

        bottom = None
        for y in range(self.height - 1, -2, -1):
            if y >= 0 and in_button(y):
                if bottom is None:
                    bottom = y
            elif bottom is not None:
                if bottom - y >= self.height * MIN_BUTTON_SHARE:
                    return self.width // 2, (bottom + y + 1) // 2
                bottom = None
        return None

    def ring(self):
        middle = self.width // 2

        def has(x, y, colour):
            pixel = self.row(y)[x * 4:x * 4 + 3]
            return len(pixel) == 3 and all(abs(pixel[i] - colour[i]) <= 8 for i in range(3))

        for state, colour in RING_COLOURS.items():
            # Where the middle column crosses the ring: the middle of each run of its colour
            crossings, start = [], None
            for y in range(self.height + 1):
                if y < self.height and has(middle, y, colour):
                    start = y if start is None else start
                elif start is not None:
                    crossings.append((start + y - 1) / 2)
                    start = None
            for top in crossings:
                for bottom in crossings:
                    radius = (bottom - top) / 2
                    if not RING_WIDTHS[0] <= 2 * radius / self.width <= RING_WIDTHS[1]:
                        continue
                    centre = (top + bottom) / 2
                    points = [(round(middle + radius * math.cos(math.radians(angle))),
                               round(centre + radius * math.sin(math.radians(angle)))) for angle in range(0, 360, 15)]
                    if all(has(x, y, colour) for x, y in points):
                        return middle, round(centre), state
        return None

    def preview(self, step=2):
        rows = b"".join(
            b"\0" + b"".join(row[x:x + 3] for x in range(0, self.width * 4, step * 4))
            for row in map(self.row, range(0, self.height, step)))

        def chunk(name, body):
            return struct.pack(">I", len(body)) + name + body + struct.pack(">I", zlib.crc32(name + body))

        size = struct.pack(">IIBBBBB", len(range(0, self.width, step)), len(range(0, self.height, step)), 8, 2, 0, 0, 0)
        return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", size) + chunk(b"IDAT", zlib.compress(rows, 9))
                + chunk(b"IEND", b""))


def main(command, path):
    with open(path, "rb") as picture:
        screen = Screen(picture.read())
    if command == "page":
        return 0 if screen.is_page() else 1
    if command == "button":
        place = screen.button()
        if place is None:
            return 1
        print(*place)
        return 0
    if command == "ring":
        ring = screen.ring()
        if ring is None:
            return 1
        print(*ring)
        return 0
    if command == "preview":
        print(base64.b64encode(screen.preview()).decode())
        return 0
    raise ValueError(f"unknown command {command}")


if __name__ == "__main__":
    try:
        sys.exit(main(*sys.argv[1:3]))
    except (OSError, TypeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(2)
