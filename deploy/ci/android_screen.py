"""Says whether a raw Android screenshot (adb exec-out screencap) shows a page or a blank window.

Exit code 0: a page. 1: blank. 2: not a readable screenshot.
"""
import struct
import sys
from collections import Counter

RGBA_8888 = 1
MIN_COLOURS = 24
MAX_SHARE = 0.995


def is_page(data):
    if len(data) < 16:
        raise ValueError("no picture")
    width, height, pixel_format = struct.unpack_from("<III", data)
    header = len(data) - width * height * 4  # 12 bytes on old Android versions, 16 on newer ones
    if pixel_format != RGBA_8888 or header not in (12, 16):
        raise ValueError(f"unexpected picture: {width}x{height}, format {pixel_format}, {len(data)} bytes")

    # Leave out the status bar and the navigation bar, which Android draws itself.
    colours = Counter()
    for y in range(height // 10, height - height // 10, 4):
        start = header + y * width * 4
        colours.update(struct.iter_unpack("<I", data[start:start + width * 4]))
    share = colours.most_common(1)[0][1] / sum(colours.values())
    print(f"{len(colours)} colours, the main one covers {share:.1%}")
    return len(colours) >= MIN_COLOURS and share <= MAX_SHARE


if __name__ == "__main__":
    try:
        with open(sys.argv[1], "rb") as picture:
            sys.exit(0 if is_page(picture.read()) else 1)
    except (OSError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(2)
