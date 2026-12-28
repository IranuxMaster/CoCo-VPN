#!/usr/bin/env python3
"""Checks which native libraries of an Android APK get into the app's screen process.

Usage: android_libraries.py APK

Two Go runtimes in one process crash it now and then, and Qt loads into the screen process everything that is linked
to the app or listed in libs.xml. So the libraries written in Go must be in the APK for the VPN service processes, but
must not be reachable from what the screen process loads.

Prints the Go libraries of the APK, one name per line. Exit code 1 when the check fails.
"""
import re
import struct
import sys
import zipfile

# What the Kotlin code loads by name, what those libraries need, and the DNS tunnel's program
EXPECTED = {"libwg-go.so", "libck-ovpn-plugin.so", "libovpn3.so", "libovpnutil.so", "librsapss.so", "libgojni.so",
            "libdnstt.so", "libzxingcpp_android.so"}
# Loaded in the screen process by AmneziaActivity.loadLibs and by the QR code scanner
SCREEN_PROCESS = {"librsapss.so", "libzxingcpp_android.so"}


def sections(data):
    """Yields (name, type, offset, size, linked section's offset) for each section of a 64-bit ELF file."""
    if data[:6] != b"\x7fELF\x02\x01":
        raise ValueError("not a 64-bit ELF file")
    table, = struct.unpack_from("<Q", data, 40)
    entry, count, names = struct.unpack_from("<HHH", data, 58)
    rows = [struct.unpack_from("<IIQQQQII", data, table + i * entry) for i in range(count)]
    for name, kind, _, _, offset, size, link, _ in rows:
        yield text(data, rows[names][4] + name), kind, offset, size, rows[link][4]


def text(data, offset):
    return data[offset:data.index(b"\0", offset)].decode()


def needed(data):
    found = set()
    for _, kind, offset, size, strings in sections(data):
        if kind == 6:  # SHT_DYNAMIC
            for tag, value in struct.iter_unpack("<QQ", data[offset:offset + size]):
                if tag == 1:  # DT_NEEDED
                    found.add(text(data, strings + value).rsplit("/", 1)[-1])
    return found


def in_libs_xml(resources, abi, name):
    """True when Qt's libs.xml lists the library, as androiddeployqt writes it: without "lib" and ".so"."""
    entry = f"{abi};{name[3:-3]}\0"
    return entry.encode() in resources or entry.encode("utf-16-le") in resources


def check(apk):
    problems, go_names = [], set()
    resources = apk.read("resources.arsc")  # holds Qt's libs.xml
    by_abi = {}
    for path in apk.namelist():
        match = re.fullmatch(r"lib/([^/]+)/([^/]+\.so)", path)
        if match:
            by_abi.setdefault(match[1], {})[match[2]] = path
    if not by_abi:
        problems.append("no native libraries in the APK")
    for abi, paths in by_abi.items():
        for name in sorted(EXPECTED - set(paths)):
            problems.append(f"{abi}: {name} is missing")
        needs, go = {}, set()
        for name, path in paths.items():
            data = apk.read(path)
            if data[:4] != b"\x7fELF":
                continue
            needs[name] = needed(data)
            if any(section == ".go.buildinfo" for section, *_ in sections(data)):
                go.add(name)
        if not {"libwg-go.so", "libck-ovpn-plugin.so"} & set(paths) <= go:
            problems.append(f"{abi}: a known Go library was not recognised")
        # Qt's libraries, its plugins and the app itself carry the ABI in their names
        listed = {name for name in needs if in_libs_xml(resources, abi, name)}
        own = {name for name in needs if name.endswith(f"_{abi}.so")}
        qt = f"libQt6Core_{abi}.so"
        if qt not in listed or not any(qt in needs[name] for name in own):
            problems.append(f"{abi}: what Qt loads could not be read")
        reached = {name: name for name in own | listed | SCREEN_PROCESS}
        waiting = list(reached)
        while waiting:
            name = waiting.pop()
            for other in needs.get(name, ()):
                if other not in reached:
                    reached[other] = f"{reached[name]} > {other}"
                    waiting.append(other)
        for name in sorted(go):
            if name in reached:
                problems.append(f"{abi}: the screen process loads {name}: {reached[name]}")
        go_names |= go
    return problems, go_names


def main(path):
    with zipfile.ZipFile(path) as apk:
        problems, go_names = check(apk)
    for problem in problems:
        print(f"::error::{problem}", file=sys.stderr)
    print(*sorted(go_names), sep="\n")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]) if len(sys.argv) == 2 else __doc__)
