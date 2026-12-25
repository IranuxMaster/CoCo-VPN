#!/usr/bin/env python3
"""The licences of what is compiled into CoCo's Go programs and libraries. Standard library; `generate` also needs Go.

  go_licenses.py check windows|android PATH   compares the built files with go-modules.tsv; PATH is an APK or a folder
  go_licenses.py generate                     writes the licence texts and the table in THIRD_PARTY_LICENSES.md
  go_licenses.py verify                       are those two up to date with go-modules.tsv? (no network)

Go writes the exact modules of a build into the file itself, and `check` reads them there. When a recipe changes a Go
library, CI prints the new lines: put them into go-modules.tsv, run `generate` and commit all three files.
"""
import hashlib
import json
import re
import subprocess
import sys
import urllib.request
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
MODULES = HERE / "go-modules.tsv"
TEXTS = HERE / "GO-LICENSES.txt"
SUMMARY = ROOT / "THIRD_PARTY_LICENSES.md"
BEGIN, END = "<!-- go-modules: begin -->", "<!-- go-modules: end -->"
GITHUB = "https://raw.githubusercontent.com"

# Each program or library with Go code: platform, project, its licence file at the version in recipes/
PROGRAMS = {
    "tunnel.dll": ("windows", "AmneziaWG for Windows",
                   f"{GITHUB}/amnezia-vpn/amneziawg-windows/v3.1.20260814/README.md"),
    "amnezia_xray.dll": ("windows", "amnezia-xray-bindings",
                         f"{GITHUB}/amnezia-vpn/amnezia-xray-bindings/v1.4.0/LICENSE"),
    "tun2socks.exe": ("windows", "tun2socks", f"{GITHUB}/xjasonlyu/tun2socks/v2.6.0/LICENSE"),
    "dnstt-client.exe": ("windows", "dnstt", "go:www.bamsoftware.com/git/dnstt.git@v1.20260501.0"),
    "libwg-go.so": ("android", "AmneziaWG for Android",
                    f"{GITHUB}/amnezia-vpn/amneziawg-android/v3.1.20260814/COPYING"),
    "libgojni.so": ("android", "amnezia-libxray", f"{GITHUB}/amnezia-vpn/amnezia-libxray/v1.0.3/LICENSE"),
    "libdnstt.so": ("android", "dnstt", "go:www.bamsoftware.com/git/dnstt.git@v1.20260501.0"),
    "libck-ovpn-plugin.so": ("android", "Cloak",
                             f"{GITHUB}/amnezia-vpn/Cloak/884ac4fa0d4a8e014e18ca1dc4a40b18bc9e4291/LICENSE"),
}
# Built from the recipe's own folder, whose path changes with every build; its licence is the one named above
BUILT_FROM_FOLDER = {"github.com/amnezia-vpn/amnezia-libxray"}
GO_LICENSE = f"{GITHUB}/golang/go/go1.26.0/LICENSE"

LICENSE_FILE = re.compile(r"(un)?licen[cs]e|copying|notice|patents|copyright", re.IGNORECASE)
# The GNU licences name each other, so the first one that matches is the only one of its text
GNU = (
    ("AGPL-3.0", r"GNU AFFERO GENERAL PUBLIC LICENSE\s+Version 3"),
    ("LGPL-3.0 with a linking exception", r"licensed as follows.*LGPL"),
    ("GPL-3.0", r"GNU GENERAL PUBLIC LICENSE\s+Version 3|either version 3 of the License, or"),
)
# Of these a text can hold several
OTHERS = (
    ("MPL-2.0", r"Mozilla Public License,? (Version|v\.) ?2\.0"),
    ("CC0-1.0", r"CC0 1\.0 Universal"),
    ("Apache-2.0", r"Apache License,?\s+Version 2\.0"),
    ("BSD-3-Clause", r"Redistribution and use in source and binary.*(Neither the name|names? of .{0,80}may not be used)"
                     r"|governed by a BSD-style\s+license"),
    ("BSD-2-Clause", r"Redistribution and use in source and binary(?!.*(Neither the name|may not be used))"),
    ("MIT", r"Permission is hereby granted, free of charge"),
)


def fail(message):
    print(f"::error::{message}")
    sys.exit(1)


# --- reading built files

def text_at(data, offset):
    """A string of Go's build information: its length as a varint, then its bytes."""
    length = shift = 0
    while True:
        byte = data[offset]
        offset += 1
        length |= (byte & 0x7F) << shift
        shift += 7
        if byte < 0x80:
            break
    return data[offset:offset + length], offset + length


def modules_in(data):
    """The modules compiled into a file, as (module, version, replacement); None when the file holds no Go code."""
    start = data.find(b"\xff Go buildinf:")
    while start >= 0 and (start % 16 or start + 33 > len(data) or not data[start + 15] & 2):
        start = data.find(b"\xff Go buildinf:", start + 1)
    if start < 0:
        return None
    version, offset = text_at(data, start + 32)
    if not version.startswith((b"go", b"devel")):
        return None
    lines = text_at(data, offset)[0][16:-16].decode().split("\n")  # 16 marker bytes on both sides
    found = []
    for line in lines:
        parts = line.split("\t")
        if parts[0] == "dep":
            found.append((parts[1], parts[2], "-"))
        elif parts[0] == "=>" and found:  # replaces the module of the line before
            found[-1] = (*found[-1][:2], f"{parts[1]}@{parts[2]}")
    return sorted(module for module in found if module[0] not in BUILT_FROM_FOLDER)


def built_files(path):
    """(file name, content) of everything that could be a program or a library, and of the licence texts"""
    if path.is_dir():
        for file in sorted(path.rglob("*")):
            if (file.suffix.lower() in (".exe", ".dll", ".so", ".sys", "") or file.name == TEXTS.name) and file.is_file():
                yield file.name, file.read_bytes()
    else:
        with zipfile.ZipFile(path) as apk:
            for name in apk.namelist():
                if name.startswith(("lib/", "assets/licenses/")):
                    yield name.rsplit("/", 1)[-1], apk.read(name)


def check(platform, path):
    listed, found = {name: [] for name, about in PROGRAMS.items() if about[0] == platform}, {}
    for name, *module in rows():
        if name in listed:
            listed[name].append(tuple(module))
    texts = None
    for name, data in built_files(path):
        if name == TEXTS.name:
            texts = data.replace(b"\r\n", b"\n")
            continue
        modules = modules_in(data)
        if modules is not None and found.setdefault(name, modules) != modules:
            fail(f"{name} exists twice with different modules")
    problems = [f"{name}: not found, or without a list of its modules" for name in listed if not found.get(name)]
    problems += [f"{name}: holds Go code, but its licences are not listed" for name in found if name not in listed]
    problems += [f"{name}: its modules differ from go-modules.tsv" for name in found
                 if name in listed and found[name] != sorted(listed[name])]
    if texts != TEXTS.read_bytes().replace(b"\r\n", b"\n"):
        problems.append(f"{TEXTS.name} is not packed, or differs from the one in deploy/licenses")
    for problem in problems:
        print(f"::error::{problem}")
    if problems:
        print("The lines for go-modules.tsv, as built:")
        for name, modules in sorted(found.items()):
            for module in modules:
                print("\t".join((name, *module)))
        sys.exit(1)
    print(f"{platform}: {len(found)} files with Go code, {sum(map(len, found.values()))} modules, all listed")


# --- licence texts

def rows():
    lines = MODULES.read_text(encoding="utf-8").splitlines()
    return [tuple(line.split("\t")) for line in lines if line and not line.startswith("#")]


def kinds_of(text):
    def matches(kinds):
        return [kind for kind, pattern in kinds if re.search(pattern, text, re.DOTALL | re.IGNORECASE)]
    return matches(GNU)[:1] or matches(OTHERS)


def clean(text):
    return "\n".join(line.rstrip() for line in text.replace("\r\n", "\n").replace("\f", "\n").strip("\n").split("\n"))


def module_texts(name):
    """{licence file: text} of a module, as path@version, from the Go module proxy"""
    answer = json.loads(subprocess.run(["go", "mod", "download", "-json", name], check=True, stdout=subprocess.PIPE,
                                       cwd="/", text=True).stdout)
    folder, texts = Path(answer["Dir"]), {}
    for file in sorted(folder.rglob("*")):
        inside = file.relative_to(folder)
        if (file.is_file() and LICENSE_FILE.match(file.name) and file.suffix != ".go" and "testdata" not in inside.parts):
            texts[inside.as_posix()] = clean(file.read_text(encoding="utf-8"))
    return texts


def download(address):
    if address.startswith("go:"):
        return module_texts(address[3:])
    with urllib.request.urlopen(address, timeout=60) as answer:
        text = clean(answer.read().decode("utf-8"))
    if address.endswith("README.md"):  # amneziawg-windows has no licence file, only this chapter
        text = text[text.index("## License"):]
    return {address.rsplit("/", 1)[-1]: text}


def generate():
    used = {}  # what is compiled in -> programs
    for program, module, version, replacement in rows():
        name = f"{module}@{version}" if replacement == "-" else replacement
        used.setdefault(name, []).append(program)
    everything = {"Go standard library and runtime": (sorted(PROGRAMS), download(GO_LICENSE))}
    for program, (_, project, address) in PROGRAMS.items():
        everything.setdefault(project, ([], download(address)))[0].append(program)
    for name in sorted(used):
        everything[name] = (used[name], module_texts(name))

    table, texts = [], {}
    for name, (programs, files) in everything.items():
        kinds = []
        for file, text in files.items():
            named = kinds_of(text)
            if not named and file.upper().startswith(("LICEN", "COPYING")):
                fail(f"{name}: the licence in {file} is not recognised")
            kinds += [kind for kind in named if kind not in kinds]
            texts.setdefault(text, []).append(f"{name} ({file})")
        if not kinds:
            fail(f"{name}: no licence found")
        table.append((name, ", ".join(kinds), ", ".join(f"`{program}`" for program in sorted(set(programs)))))

    output = ["Licences of the Go code in CoCo VPN", "",
              "The programs and libraries below are parts of CoCo VPN that contain Go code. Each licence text comes after",
              "the components it belongs to. Made by deploy/licenses/go_licenses.py from the sources",
              f"of the exact versions in use; list {fingerprint()}.", ""]
    for text, names in texts.items():
        output += ["=" * 100, *names, "=" * 100, "", text, ""]
    TEXTS.write_text("\n".join(output), encoding="utf-8", newline="\n")
    lines = [BEGIN, f"<!-- list {fingerprint()} -->", "| Component | Licence | In |", "|---|---|---|",
             *(f"| {name} | {licence} | {programs} |" for name, licence, programs in table), END]
    summary = SUMMARY.read_text(encoding="utf-8")
    before, rest = summary.split(BEGIN)
    SUMMARY.write_text(before + "\n".join(lines) + rest.split(END)[1], encoding="utf-8", newline="\n")
    print(f"{len(table)} components, {len(texts)} different texts")


def fingerprint():
    """Ties the two generated files to the module list and to the programs above."""
    source = repr((rows(), sorted(PROGRAMS.items()), GO_LICENSE))
    return hashlib.sha256(source.encode()).hexdigest()[:16]


def verify():
    for file in (TEXTS, SUMMARY):
        if f"list {fingerprint()}" not in file.read_text(encoding="utf-8"):
            fail(f"{file.relative_to(ROOT).as_posix()} does not belong to go-modules.tsv: run go_licenses.py generate")
    print("The licence texts belong to go-modules.tsv")


def main(arguments):
    if len(arguments) == 3 and arguments[0] == "check" and arguments[1] in ("windows", "android"):
        verify()
        check(arguments[1], Path(arguments[2]))
    elif arguments == ["generate"]:
        generate()
    elif arguments == ["verify"]:
        verify()
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
