#!/usr/bin/env python3
"""Can the Android app's QR code reader (zxing-cpp) read the codes this app makes, held as a person holds a phone?

  qr_codes_test.py CODES      CODES is the output of qr_codes.cpp; needs numpy and zxing-cpp from PyPI

The pictures are computed: turned, seen from the side, out of focus, with noise and uneven light. This tests the library
with the options of CameraActivity.kt. It does not test the app or a real camera.
"""
import sys

import numpy
import zxingcpp

WIDTH, HEIGHT = 1920, 1080  # what CameraActivity.kt asks the camera for; one without this size gives the nearest

# How the code is held: part of the picture's height it fills, degrees, slant, rounds of blurring
VIEWS = {
    "straight": (0.85, 0, 0, 0), "turned": (0.75, 12, 0, 0), "turned halfway": (0.65, 45, 0, 0),
    "upside down": (0.85, 180, 0, 0), "from the side": (0.85, 0, 0.3, 0), "turned, from the side": (0.8, 8, 0.1, 0),
    "out of focus": (0.85, 0, 0, 2), "far away": (0.5, 3, 0, 0),
}


def picture(modules, fill, degrees, slant, blur, light_on_dark=False):
    size = len(modules)
    padded = numpy.pad(modules, 1).astype(numpy.float32)
    angle, module = numpy.radians(degrees), HEIGHT * fill / (size + 8)
    rows, columns = numpy.mgrid[0:HEIGHT, 0:WIDTH].astype(numpy.float32)
    dark = numpy.zeros((HEIGHT, WIDTH), numpy.float32)
    for right in (0.25, 0.75):  # a camera's pixel covers an area too
        for down in (0.25, 0.75):
            x, y = columns + right - WIDTH / 2, rows + down - HEIGHT / 2
            depth = module * (1 + slant * x / WIDTH)
            column = numpy.floor((x * numpy.cos(angle) + y * numpy.sin(angle)) / depth + size / 2).astype(int) + 1
            row = numpy.floor((y * numpy.cos(angle) - x * numpy.sin(angle)) / depth + size / 2).astype(int) + 1
            dark += padded[row.clip(0, size + 1), column.clip(0, size + 1)] / 4
    light = (210 - 160 * (1 - dark if light_on_dark else dark)) * (0.7 + 0.3 * columns / WIDTH)
    for _ in range(blur):
        wide = numpy.pad(light, 1, "edge")
        light = sum(wide[i:HEIGHT + i, j:WIDTH + j] for i in range(3) for j in range(3)) / 9
    noise = 6 * numpy.random.default_rng(1984).standard_normal((HEIGHT, WIDTH))
    return (light + noise).clip(0, 255).astype(numpy.uint8)


def read(image):
    found = zxingcpp.read_barcodes(image, formats=zxingcpp.BarcodeFormat.QRCode, text_mode=zxingcpp.TextMode.Plain)
    return found[0].text if found else None


def main(path):
    with open(path, encoding="utf-8") as file:
        codes = [line.rstrip("\n").split("\t") for line in file]
    if len(codes) != 7 or max(int(size) for _, _, size, _ in codes) != 177:  # 177: the densest QR code there is
        sys.exit("::error::the list of codes is not the expected one")
    failed = 0
    for name, text, size, bits in codes:
        modules = numpy.array(list(bits), dtype=int).reshape(int(size), int(size))
        expected = bytes.fromhex(text).decode()
        pictures = {view: picture(modules, *how) for view, how in VIEWS.items()}
        pictures["light on dark"] = picture(modules, *VIEWS["straight"], light_on_dark=True)
        unread = [view for view, image in pictures.items() if read(image) != expected]
        failed += len(unread)
        print(f"{name} ({size} x {size}): {len(pictures) - len(unread)} of {len(pictures)} pictures read"
              + "".join(f"\n::error::{name}, {view}: not read, or read wrongly" for view in unread))
    if read(numpy.full((HEIGHT, WIDTH), 128, numpy.uint8)) is not None:
        sys.exit("::error::a code was found in an empty picture")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main(sys.argv[1]) if len(sys.argv) == 2 else sys.exit(__doc__)
