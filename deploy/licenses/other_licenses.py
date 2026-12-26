#!/usr/bin/env python3
"""The licences of the parts of CoCo that are not Go code (for those see go_licenses.py). Standard library only.

  other_licenses.py check windows|android PATH [--gradle REPORT --pom-cache FOLDER]
                                  are the licence texts packed whole? PATH is an APK or a folder. With --gradle: do the
                                  Android libraries in Gradle's dependency report match gradle-modules.tsv?
  other_licenses.py generate      writes OTHER-LICENSES.txt and the tables in THIRD_PARTY_LICENSES.md
  other_licenses.py verify        are those two up to date with PARTS and gradle-modules.tsv? (no network)

When a part or its version changes, change PARTS and run `generate`. When an Android library changes, CI prints the new
lines: put them into gradle-modules.tsv and run `generate`.
"""
import argparse
import functools
import hashlib
import json
import re
import sys
import time
import urllib.error
import xml.etree.ElementTree as ElementTree
from pathlib import Path, PurePosixPath

from go_licenses import GITHUB, HERE, ROOT, SUMMARY, clean, download, fail
from go_licenses import built_files as program_files

GPL = ROOT / "LICENSE"
GPL_NAMES = ("LICENSE", "LICENSE.txt")  # in the APK, on Windows
TEXTS = HERE / "OTHER-LICENSES.txt"
GRADLE = HERE / "gradle-modules.tsv"
RECIPES = {  # part: the recipe or list that sets its version, and the text that must be in it
    "OpenSSL 3.6.2": ("conanfile.py", "openssl/3.6.2"),
    "libssh 0.11.5": ("conanfile.py", "libssh/0.11.5"),
    "zlib 1.3.2": ("conanfile.py", "zlib/1.3.2"),
    "OpenVPN 2.7.0": ("conanfile.py", "openvpn/2.7.0"),
    "LZ4 1.10.0": ("recipes/openvpn/conanfile.py", "lz4/1.10.0"),
    "LZO 2.10": ("recipes/openvpn/conanfile.py", "lzo/2.10"),
    "TAP-Windows driver 9.27.0": ("conanfile.py", "tap-windows6/9.27.0"),
    "Mullvad split tunnel driver 1.2.5.0": ("conanfile.py", "win-split-tunnel/1.2.5.0"),
    "Wintun 0.14.1": ("conanfile.py", "wintun/0.14.1"),
    "v2ray-rules-dat 202603162227": ("conanfile.py", "v2ray-rules-dat/202603162227"),
    "MinGW-w64 runtime 12": ("recipes/awg-windows/conanfile.py", "mingw-builds/15.1.0"),
    "GCC runtime libraries 15.1.0": ("recipes/awg-windows/conanfile.py", "mingw-builds/15.1.0"),
    "AmneziaWG tools for Android": ("conanfile.py", "awg-android/3.1.20260814"),
    "OpenVPN 3 for Android": ("conanfile.py", "openvpn-pt-android/1.0.0"),
}

QT = "6.10.1"
BOTH, WINDOWS, ANDROID = ("windows", "android"), ("windows",), ("android",)
OPENVPN3 = "51a9b951df04fe515ac0623c7c84dbba23898b61"
MPL = f"{GITHUB}/qt/qtbase/v{QT}/LICENSES/MPL-2.0.txt"
GPL2 = f"{GITHUB}/qt/qtbase/v{QT}/LICENSES/GPL-2.0-only.txt"
GPL3 = "repo:LICENSE"

# Name with version, licence, where it is shipped, source, licence texts, and the copyright line when the text has none.
# "repo:" is a file of this repository; of a source file only its first comment is taken.
PARTS = (
    (f"Qt {QT}", "LGPL-3.0 and GPL-3.0", BOTH, "https://code.qt.io/cgit/qt/qt5.git/tag/?h=v6.10.1",
     (f"{GITHUB}/qt/qtbase/v{QT}/LICENSES/LGPL-3.0-only.txt", GPL3),
     "Copyright (C) The Qt Company Ltd. and other contributors"),
    ("Qt Gamepad", "GPL-3.0", ANDROID,
     "https://github.com/amnezia-vpn/qtgamepad/tree/f72b3e0c6229d1622b6bc7f6a5ec5ccff83460eb", (GPL3,),
     "Copyright (C) 2015 The Qt Company Ltd."),
    ("QtKeychain", "BSD-3-Clause", BOTH,
     "https://github.com/frankosterfeld/qtkeychain/tree/7460df6a978669290de5b56c2d98b199b61c3f88",
     (f"{GITHUB}/frankosterfeld/qtkeychain/7460df6a978669290de5b56c2d98b199b61c3f88/COPYING",),
     "Copyright (C) 2011-2015 Frank Osterfeld"),
    ("SortFilterProxyModel", "MIT", BOTH,
     "https://github.com/mitchcurtis/SortFilterProxyModel/tree/f2881493e42bd7b7d5b7abe804dad084dd610b71",
     (f"{GITHUB}/mitchcurtis/SortFilterProxyModel/f2881493e42bd7b7d5b7abe804dad084dd610b71/LICENSE",), ""),
    ("QJsonStruct", "MIT", BOTH, "https://github.com/Qv2ray/QJsonStruct", ("repo:client/3rd/QJsonStruct/LICENSE",), ""),
    ("QR Code generator", "MIT", BOTH, "https://github.com/nayuki/QR-Code-generator",
     ("repo:client/3rd/qrcodegen/qrcodegen.hpp",), ""),
    ("qAutoStart", "MIT", BOTH, "`client/ui/utils/qAutoStart.cpp`", ("repo:client/ui/utils/qAutoStart.cpp",), ""),
    ("Qt Service", "BSD-3-Clause", WINDOWS, "`service/src/`", ("repo:service/src/qtservice.h",), ""),
    ("Code from Qv2ray", "GPL-3.0", BOTH, "`client/core/utils/serialization/`",
     ("repo:client/core/utils/serialization/vless.cpp", GPL3), ""),
    ("Code from Mozilla VPN", "MPL-2.0", BOTH, "`client/mozilla/`, `client/daemon/`, `client/platforms/`", (MPL,),
     "The files named here carry the notice of this licence. Origin: https://github.com/mozilla-mobile/mozilla-vpn-client"),
    ("FlagKit", "MIT", BOTH, "https://github.com/madebybowtie/FlagKit", ("repo:client/images/flagKit/LICENSE",), ""),
    ("Shabnam 5.0.1", "OFL-1.1, Bitstream Vera, Apache-2.0", BOTH, "https://github.com/rastikerdar/shabnam-font",
     ("repo:client/fonts/Shabnam-LICENSE.txt",), ""),
    ("PT Root UI 2.001", "OFL-1.1", BOTH, "`client/fonts/pt-root-ui_vf.ttf`",
     (f"{GITHUB}/qt/qtdeclarative/v{QT}/LICENSES/OFL-1.1.txt",),
     "Copyright (c) 2018 ParaType Inc., ParaType Ltd. All rights reserved. "
     "PT Root UI is a trademark of ParaType Inc."),
    ("OpenSSL 3.6.2", "Apache-2.0", BOTH, "https://github.com/openssl/openssl/tree/openssl-3.6.2",
     (f"{GITHUB}/openssl/openssl/openssl-3.6.2/LICENSE.txt",),
     "Copyright (c) 1998-2026 The OpenSSL Project Authors. Copyright (c) 1995-1998 Eric A. Young, Tim J. Hudson."),
    ("libssh 0.11.5", "LGPL-2.1", BOTH, "https://git.libssh.org/projects/libssh.git/tag/?h=libssh-0.11.5",
     (f"{GITHUB}/libssh/libssh-mirror/libssh-0.11.5/COPYING", f"{GITHUB}/libssh/libssh-mirror/libssh-0.11.5/BSD"),
     "Copyright (c) 2003-2013 by Aris Adamantiadis, (c) 2008-2018 by Andreas Schneider and other contributors"),
    ("zlib 1.3.2", "Zlib", BOTH, "https://github.com/madler/zlib/tree/v1.3.2", (f"{GITHUB}/madler/zlib/v1.3.2/LICENSE",),
     ""),
    ("OpenVPN 2.7.0", "GPL-2.0 with exceptions", WINDOWS, "https://github.com/OpenVPN/openvpn/tree/v2.7.0",
     (f"{GITHUB}/OpenVPN/openvpn/v2.7.0/COPYING", f"{GITHUB}/OpenVPN/openvpn/v2.7.0/COPYRIGHT.GPL"), ""),
    ("LZ4 1.10.0", "BSD-2-Clause", WINDOWS, "https://github.com/lz4/lz4/tree/v1.10.0",
     (f"{GITHUB}/lz4/lz4/v1.10.0/lib/LICENSE",), ""),
    ("LZO 2.10", "GPL-2.0-or-later", WINDOWS, "https://www.oberhumer.com/opensource/lzo/download/lzo-2.10.tar.gz",
     (f"{GITHUB}/amnezia-vpn/lzo/5754571c8968245f77cf180da872f8f52fe52a40/COPYING",),
     "Copyright (C) 1996-2017 Markus Franz Xaver Johannes Oberhumer"),
    ("TAP-Windows driver 9.27.0", "GPL-2.0, parts MIT", WINDOWS,
     "https://github.com/OpenVPN/tap-windows6/tree/9.27.0 (the ready-made `dist.win10.zip` of that release)",
     tuple(f"{GITHUB}/OpenVPN/tap-windows6/9.27.0/{file}" for file in ("COPYING", "COPYRIGHT.GPL", "COPYRIGHT.MIT")), ""),
    ("Mullvad split tunnel driver 1.2.5.0", "GPL-3.0 and MPL-2.0", WINDOWS,
     "https://github.com/mullvad/win-split-tunnel/tree/v1.2.5.0 (ready-made, from "
     "https://github.com/mullvad/mullvadvpn-app-binaries/tree/ff0e3746c89a04314377cffeb52faaa976413a69)",
     tuple(f"{GITHUB}/mullvad/win-split-tunnel/v1.2.5.0/{file}" for file in ("LICENSE-GPL.md", "LICENSE-MPL.txt")),
     "Copyright (C) 2022 Mullvad VPN AB"),
    ("Wintun 0.14.1", "Prebuilt Binaries License", WINDOWS,
     "https://git.zx2c4.com/wintun/tag/?h=0.14.1 (the ready-made `wintun-0.14.1.zip` of https://www.wintun.net/)",
     (f"{GITHUB}/WireGuard/wintun/0.14.1/prebuilt-binaries-license.txt",),
     "Copyright (C) 2018-2021 WireGuard LLC. All Rights Reserved."),
    ("v2ray-rules-dat 202603162227", "GPL-3.0", BOTH, "https://github.com/Loyalsoldier/v2ray-rules-dat/tree/202603162227",
     (f"{GITHUB}/Loyalsoldier/v2ray-rules-dat/202603162227/LICENSE",), ""),
    ("MinGW-w64 runtime 12", "ZPL-2.1, MIT, BSD and public domain", WINDOWS,
     "https://github.com/mingw-w64/mingw-w64/tree/v12.0.0",
     (f"{GITHUB}/mingw-w64/mingw-w64/v12.0.0/COPYING.MinGW-w64-runtime/COPYING.MinGW-w64-runtime.txt",
      f"{GITHUB}/mingw-w64/mingw-w64/v12.0.0/mingw-w64-libraries/winpthreads/COPYING"), ""),
    ("GCC runtime libraries 15.1.0", "GPL-3.0 with the GCC Runtime Library Exception", WINDOWS,
     "https://github.com/gcc-mirror/gcc/tree/releases/gcc-15.1.0",
     (f"{GITHUB}/gcc-mirror/gcc/releases/gcc-15.1.0/COPYING.RUNTIME", GPL3),
     "Copyright (C) Free Software Foundation, Inc."),
    ("Mesa 11.2.2 (`opengl32sw.dll`, from the Qt package)", "MIT and others", WINDOWS, "https://gitlab.freedesktop.org/mesa/mesa",
     (f"{GITHUB}/chaotic-cx/mesa-mirror/mesa-11.2.2/docs/license.html",), ""),
    ("DirectX Shader Compiler (`dxcompiler.dll`)", "NCSA and others", WINDOWS,
     "https://github.com/microsoft/DirectXShaderCompiler", (f"{GITHUB}/microsoft/DirectXShaderCompiler/v1.8.2505/LICENSE.TXT",),
     ""),
    ("Microsoft files (Visual C++ runtime, `d3dcompiler_47.dll`, `dxil.dll`)", "Microsoft's own terms", WINDOWS,
     "https://learn.microsoft.com/cpp/windows/redistributing-visual-cpp-files", (), "Copyright (c) Microsoft Corporation"),
    ("AmneziaWG tools for Android", "GPL-2.0", ANDROID,
     "https://github.com/amnezia-vpn/amneziawg-tools/tree/ee0f0a9aa34ff0a0da4b3433b9512781cfe02843",
     (f"{GITHUB}/amnezia-vpn/amneziawg-tools/ee0f0a9aa34ff0a0da4b3433b9512781cfe02843/COPYING",),
     "Copyright (C) 2015-2020 Jason A. Donenfeld <Jason@zx2c4.com>. All Rights Reserved."),
    ("OpenVPN 3 for Android", "AGPL-3.0", ANDROID,
     "https://github.com/amnezia-vpn/openvpn-pt-android/tree/8f5821696b7d8d0ae6c6509306bccfb2c15fe6f6 and "
     f"https://github.com/amnezia-vpn/openvpn3/tree/{OPENVPN3}",
     (f"{GITHUB}/amnezia-vpn/openvpn3/{OPENVPN3}/COPYRIGHT.AGPLV3",), "Copyright (C) 2012-2022 OpenVPN Inc."),
    ("Asio (in OpenVPN 3)", "BSL-1.0", ANDROID,
     "https://github.com/chriskohlhoff/asio/tree/1f8d154829b902dbc45a651587c6c6df948358e8",
     tuple(f"{GITHUB}/chriskohlhoff/asio/1f8d154829b902dbc45a651587c6c6df948358e8/asio/{file}"
           for file in ("COPYING", "LICENSE_1_0.txt")), ""),
    ("LZ4 (in OpenVPN 3)", "BSD-2-Clause", ANDROID,
     "https://github.com/lz4/lz4/tree/d44371841a2f1728a3f36839fd4b7e872d0927d3",
     (f"{GITHUB}/lz4/lz4/d44371841a2f1728a3f36839fd4b7e872d0927d3/lib/LICENSE",), ""),
    ("LZO (in OpenVPN 3)", "GPL-2.0-or-later", ANDROID,
     "https://github.com/amnezia-vpn/lzo/tree/5754571c8968245f77cf180da872f8f52fe52a40",
     (f"{GITHUB}/amnezia-vpn/lzo/5754571c8968245f77cf180da872f8f52fe52a40/COPYING",),
     "Copyright (C) 1996-2017 Markus Franz Xaver Johannes Oberhumer"),
    ("OpenSSL 3.0.5 (in OpenVPN 3)", "Apache-2.0", ANDROID,
     "https://github.com/schwabe/platform_external_openssl/tree/5a6a7d0c955b168ccaecbd16d5a8ae4d20304ff4",
     (f"{GITHUB}/openssl/openssl/openssl-3.0.5/LICENSE.txt",),
     "Copyright (c) 1998-2022 The OpenSSL Project Authors. Copyright (c) 1995-1998 Eric A. Young, Tim J. Hudson."),
    ("libyuv (in the Android library camera-core)", "BSD-3-Clause", ANDROID, "https://chromium.googlesource.com/libyuv/libyuv",
     (f"{GITHUB}/qt/qtwebengine-chromium/140-based/chromium/third_party/libyuv/LICENSE",), ""),
    ("Protocol Buffers (in the Android libraries tink-android and datastore-preferences-core)", "BSD-3-Clause", ANDROID,
     "https://github.com/protocolbuffers/protobuf", (f"{GITHUB}/protocolbuffers/protobuf/v21.12/LICENSE",), ""),
    ("C++ library of the Android NDK (`libc++_shared.so`)", "Apache-2.0 with LLVM Exceptions", ANDROID,
     "https://android.googlesource.com/toolchain/llvm-project", (f"{GITHUB}/llvm/llvm-project/llvmorg-18.1.8/libcxx/LICENSE.TXT",),
     ""),
)

# Folders of Qt's sources that describe code of others inside the Qt libraries we ship (Qt's own qt_attribution.json).
# Left out: code for other systems, build tools, examples and SQLite, whose plugin we do not ship.
QT_PARTS = {
    "qtbase": (
        *(f"src/3rdparty/{name}" for name in (
            "D3D12MemoryAllocator", "VulkanMemoryAllocator", "android", "blake2", "double-conversion", "easing",
            "emoji-segmenter", "forkfd", "freetype", "harfbuzz-ng", "icc", "libjpeg", "libpng", "libpsl", "md4", "md4c",
            "md5", "pcre2", "pixman", "rfc6234", "sha1", "sha3", "siphash", "tinycbor", "wintab", "zlib")),
        "src/corelib/global", "src/corelib/mimetypes/3rdparty", "src/corelib/text", "src/dbus", "src/gui/opengl",
        "src/gui/painting", "src/gui/rhi", "src/gui/text", "src/gui/vulkan", "src/testlib/3rdparty/cycle",
        "util/gradientgen"),
    "qtdeclarative": ("src/3rdparty/masm", "src/3rdparty/yoga", "src/quickcontrols/material"),
    "qtshadertools": ("src/3rdparty/SPIRV-Cross", "src/3rdparty/glslang"),
    "qtsvg": ("src/svg",),
    "qt5compat": ("src/core5/codecs",),
}


# --- Android libraries

def gradle_rows():
    lines = GRADLE.read_text(encoding="utf-8").splitlines()
    return [tuple(line.split("\t")) for line in lines if line and not line.startswith("#")]


def modules_in_report(report):
    """{(group:name, version)} of the report of Gradle's `dependencies` task: the versions Gradle chose"""
    found = set()
    for line in report.splitlines():
        entry = re.match(r"[|\s]*[+\\]--- (.+)", line)
        if not entry:
            continue
        name = entry[1]
        if name.endswith("FAILED"):
            fail(f"Gradle could not resolve {name}")
        # (c) is a wish for a version, not a library; the library has its own line if it is there
        if name.startswith("project ") or "-> project " in name or name.endswith("(c)"):
            continue
        asked, _, chosen = re.sub(r" \([*n]\)$", "", name).partition(" -> ")
        module = asked.split(":")
        if ":" in chosen:
            module = chosen.split(":")
        elif chosen:
            module = [*module[:2], chosen]
        if len(module) != 3 or " " in module[2]:
            fail(f"This line of Gradle's report is not understood: {line}")
        found.add((":".join(module[:2]), module[2]))
    return found


def licence_in_pom(cache, module, version):
    """The licence a library names in the description it is published with, or in that one's parent. Gradle keeps both."""
    group, name = module.split(":")
    names, parent = [], None
    for pom in sorted((cache / group / name / version).glob("*/*.pom")):
        root = ElementTree.parse(pom).getroot()
        for element in root.iterfind("{*}licenses/{*}license/{*}name"):
            text = " ".join((element.text or "").split())
            text = "Apache-2.0" if "apache" in text.lower() and "2" in text else text
            names += [text] if text and text not in names else []
        above = [(root.findtext(f"{{*}}parent/{{*}}{part}") or "").strip() for part in ("groupId", "artifactId", "version")]
        parent = above if all(above) else parent
    if not names and parent:
        return licence_in_pom(cache, ":".join(parent[:2]), parent[2])
    return ", ".join(names) or "not named by the library"


def check_gradle(report, cache):
    found = {(module, version, licence_in_pom(cache, module, version))
             for module, version in modules_in_report(report.read_text(encoding="utf-8"))}
    if not found:
        fail("Gradle's report names no libraries")
    if found != set(gradle_rows()):
        print("::error::The Android libraries differ from gradle-modules.tsv. All its lines, as Gradle built the APK:")
        for row in sorted(found):
            print("\t".join(row))
        sys.exit(1)
    print(f"{len(found)} Android libraries, all listed")


# --- packed files

def same_text(data, file):
    return data.replace(b"\r\n", b"\n") == file.read_bytes().replace(b"\r\n", b"\n")


def packed_texts(path):
    """(file name, content) of the licence texts in an APK or a folder"""
    if path.is_file():
        yield from ((name, data) for name, data in program_files(path) if name in (*GPL_NAMES, TEXTS.name))
        return
    for name in (*GPL_NAMES, TEXTS.name):
        for file in sorted(path.rglob(name)):
            yield name, file.read_bytes()


def check_texts(path):
    found = {GPL.name: [], TEXTS.name: []}
    for name, data in packed_texts(path):
        wanted = TEXTS if name == TEXTS.name else GPL
        found[wanted.name].append(same_text(data, wanted))
    problems = [f"{name} is not packed" if not results else f"{name} is packed, but it is not the full text"
                for name, results in found.items() if not results or not all(results)]
    for problem in problems:
        print(f"::error::{problem}")
    if problems:
        sys.exit(1)
    print("The licence texts are packed whole")


# --- generated files

def first_comment(text):
    """The licence notice at the top of a source file, without the comment signs"""
    lines = []
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped and not lines:
            continue
        if not stripped.startswith(("/*", "*", "//")):
            break
        lines.append(re.sub(r"^(/\*+|\*+/|\*+|//) ?|\*+/$", "", stripped))
    if not lines:
        fail("a source file has no notice at its top")
    return clean("\n".join(lines))


def fetch(address):
    for pause in (20, 60, 120, 240, None):
        try:
            return next(iter(download(address).values()))
        except urllib.error.HTTPError as error:
            if error.code != 429 or pause is None:  # 429: GitHub asks to slow down
                fail(f"{address}: {error}")
        print(f"GitHub asks to slow down, waiting {pause} s")
        time.sleep(pause)


@functools.lru_cache(maxsize=None)
def text_of(address):
    if not address.startswith("repo:"):
        text = fetch(address)
        return clean(re.search(r"<pre>(.*?)</pre>", text, re.DOTALL)[1]) if address.endswith(".html") else text
    file = ROOT / address[5:]
    text = file.read_text(encoding="utf-8")
    return first_comment(text) if file.suffix in (".h", ".hpp", ".cpp") else clean(text)


def qt_parts():
    """(name, [(licence file, text)]) of the code of others inside Qt"""
    for repository, folders in QT_PARTS.items():
        base = f"{GITHUB}/qt/{repository}/v{QT}"
        for folder in folders:
            about = json.loads(text_of(f"{base}/{folder}/qt_attribution.json"), strict=False)
            for part in about if isinstance(about, list) else [about]:
                holders = part.get("Copyright", "")
                holders = "\n".join(holders) if isinstance(holders, list) else holders
                if "CopyrightFile" in part:
                    holders = text_of(f"{base}/{folder}/{part['CopyrightFile']}")
                files = part.get("LicenseFiles") or ([part["LicenseFile"]] if "LicenseFile" in part else [])
                addresses = [f"{base}/{folder}/{file}" for file in files]
                if not files:  # only named: the text is in Qt's collection of licences
                    addresses = [f"{base}/LICENSES/{licence}.txt" for licence in
                                 re.split(r" (?:AND|OR) ", part["LicenseId"])]
                yield f"In Qt: {part['Name']} {part.get('Version', '')}".strip(), holders, addresses


def generate():
    texts = {}
    def add(name, holders, addresses):
        for address in addresses:
            heading = f"{name} ({PurePosixPath(address.removeprefix('repo:')).name})" + "".join(
                f"\n    {line.strip()}" for line in holders.splitlines() if line.strip())
            names = texts.setdefault(text_of(address), [])
            names += [heading] if heading not in names else []
    for name, _, _, _, addresses, holders in PARTS:
        add(name, holders, addresses)
    for part in qt_parts():
        add(*part)
    add("AndroidX, Kotlin and other Android libraries listed with Apache-2.0 in THIRD_PARTY_LICENSES.md", "",
        [f"{GITHUB}/qt/qtbase/v{QT}/LICENSES/Apache-2.0.txt"])

    output = ["Licences of the other parts of CoCo VPN", "",
              "CoCo VPN itself is under the GNU General Public License version 3 (LICENSE). The licences of its Go code are in",
              "GO-LICENSES.txt, those of all other parts here. Each licence text comes after the parts it belongs to.",
              f"Made by deploy/licenses/other_licenses.py; list {fingerprint()}.", ""]
    for text, names in texts.items():
        output += ["=" * 100, *names, "=" * 100, "", text, ""]
    TEXTS.write_text("\n".join(output), encoding="utf-8", newline="\n")

    systems = {BOTH: "Windows, Android", WINDOWS: "Windows", ANDROID: "Android"}
    replace_table("other-parts", ["| Part | Licence | In | Source |", "|---|---|---|---|",
                                  *(f"| {name} | {licence} | {systems[where]} | {source} |"
                                    for name, licence, where, source, _, _ in PARTS)])
    replace_table("gradle-modules", ["| Library | Version | Licence |", "|---|---|---|",
                                     *(f"| {module} | {version} | {licence} |" for module, version, licence in gradle_rows())])
    print(f"{len(PARTS)} parts, {len(texts)} different texts")


def replace_table(mark, lines):
    begin, end = f"<!-- {mark}: begin -->", f"<!-- {mark}: end -->"
    before, rest = SUMMARY.read_text(encoding="utf-8").split(begin)
    lines = [begin, f"<!-- list {fingerprint()} -->", *lines, end]
    SUMMARY.write_text(before + "\n".join(lines) + rest.split(end)[1], encoding="utf-8", newline="\n")


def fingerprint():
    """Ties the generated files to the lists above and to the Android libraries."""
    return hashlib.sha256(repr((PARTS, QT, sorted(QT_PARTS.items()), gradle_rows())).encode()).hexdigest()[:16]


def verify():
    for file, times in ((TEXTS, 1), (SUMMARY, 2)):
        if file.read_text(encoding="utf-8").count(f"list {fingerprint()}") != times:
            fail(f"{file.relative_to(ROOT).as_posix()} is out of date: run other_licenses.py generate")
    names = {part[0] for part in PARTS}
    for name, (recipe, version) in RECIPES.items():
        if name not in names or version not in (ROOT / recipe).read_text(encoding="utf-8"):
            fail(f"{name} in PARTS no longer matches {recipe}")
    print("The licence texts belong to the lists of parts")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=("check", "generate", "verify"))
    parser.add_argument("platform", nargs="?", choices=BOTH)
    parser.add_argument("path", nargs="?", type=Path)
    parser.add_argument("--gradle", type=Path)
    parser.add_argument("--pom-cache", type=Path, default=Path.home() / ".gradle/caches/modules-2/files-2.1")
    options = parser.parse_args()
    if options.command == "generate":
        return generate()
    verify()
    if options.command == "check":
        if options.path is None or (options.platform == "android") != (options.gradle is not None):
            parser.error("check needs a platform and a path, and for android also --gradle")
        check_texts(options.path)
        if options.gradle:
            check_gradle(options.gradle, options.pom_cache)


if __name__ == "__main__":
    main()
