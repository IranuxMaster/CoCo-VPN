#!/usr/bin/env python3
"""Finds the secret values one test run really made, and cuts them out of text before it is published.

    secret_values.py --self-test

The values come from three places: what the caller adds (the SSH password), what the tests saved in the export folder
(keys, native configs, the app's own server config), and /opt/amnezia of every container the app installed, read again
and again while the tests run because the containers are gone at the end. A hit is reported by kind, never by value.
"""
import base64
import binascii
import io
import json
import re
import subprocess
import sys
import tarfile
import threading
import zlib
from pathlib import Path

import make_test_data

# Anything shorter would also match harmless text.
MIN_LENGTH = 12
MAX_FILE_SIZE = 1024 * 1024

BLOCK = re.compile(r"-----BEGIN ([A-Z ]*PRIVATE KEY|OpenVPN Static key V1)-----(.*?)-----END ", re.S)
UUID = re.compile(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}", re.I)
INI_LINES = {
    "wireguard-private-key": re.compile(r"^\s*PrivateKey\s*=\s*(\S+)", re.M | re.I),
    "wireguard-preshared-key": re.compile(r"^\s*PresharedKey\s*=\s*(\S+)", re.M | re.I),
    "amneziawg-header-key": re.compile(r"^\s*HeaderProtectionKey\s*=\s*(\S+)", re.M | re.I),
}
JSON_FIELDS = {
    "client_priv_key": "wireguard-private-key",
    "server_priv_key": "wireguard-private-key",
    "psk_key": "wireguard-preshared-key",
    "HeaderProtectionKey": "amneziawg-header-key",
    "privateKey": "xray-private-key",
    "shortId": "xray-short-id",
    "shortIds": "xray-short-id",
    "clientId": "client-id",
    "password": "password",
}
# Files that hold one bare value, by the end of their path in the container.
KEY_FILES = {
    "wireguard_server_private_key.key": "wireguard-private-key",
    "wireguard_psk.key": "wireguard-preshared-key",
    "xray_private.key": "xray-private-key",
    "xray_short_id.key": "xray-short-id",
    "xray_uuid.key": "client-id",
    "dnstt/server.key": "dns-tunnel-private-key",
    "shadowsocks.key": "shadowsocks-password",
    "cloak_bypass_uid.key": "cloak-key",
    "cloak_admin_uid.key": "cloak-key",
    "cloak_private.key": "cloak-key",
}
# Secrets of a known shape that are not in the list, for example a key a test made for itself.
SHAPES = {
    "vpn-link": re.compile(r"vpn://[A-Za-z0-9_-]{40,}"),
    "private-key-block": re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*"),
    "wireguard-private-key": re.compile(r"PrivateKey\\?\"?\s*[=:]\s*\\?\"?[A-Za-z0-9+/]{42,}=*"),
}


class SecretValues:
    def __init__(self):
        self.kinds = {}  # value -> kind
        self.pattern = None
        self.lock = threading.Lock()

    def add(self, kind: str, value: str):
        value = value.strip()
        if len(value) < MIN_LENGTH:
            return
        forms = [value]
        try:
            raw = base64.b64decode(value.replace("-", "+").replace("_", "/") + "=" * (-len(value) % 4), validate=True)
            if len(raw) == 32:  # helper programs write such keys in other alphabets too
                forms += [raw.hex(), base64.b64encode(raw).decode().rstrip("="),
                          base64.urlsafe_b64encode(raw).decode().rstrip("=")]
        except (binascii.Error, ValueError):
            pass
        with self.lock:
            for form in forms:
                if form not in self.kinds:
                    self.kinds[form] = kind
                    self.pattern = None

    def add_text(self, text: str):
        """Any config: a vpn:// key, JSON, a WireGuard or OpenVPN file."""
        text = text.strip()
        if text.startswith("vpn://"):
            self.add("exported-key", text)
            try:
                self.add_json(make_test_data.decode(text))
            except (ValueError, zlib.error):
                pass
            return
        if text.startswith(("{", "[")):
            try:
                self.add_json(json.loads(text))
                return
            except ValueError:
                pass
        for _, body in BLOCK.findall(text):
            for line in body.split():
                self.add("openvpn-key", line)
        for kind, pattern in INI_LINES.items():
            for value in pattern.findall(text):
                self.add(kind, value)

    def add_json(self, node, field: str = ""):
        if isinstance(node, dict):
            for name, value in node.items():
                self.add_json(value, name)
        elif isinstance(node, list):
            for value in node:
                self.add_json(value, field)
        elif isinstance(node, str):
            if field in JSON_FIELDS:
                self.add(JSON_FIELDS[field], node)
            elif field == "id" and UUID.fullmatch(node):
                self.add("client-id", node)
            else:
                self.add_text(node)  # configs inside configs

    def add_file(self, path: str, text: str):
        for ending, kind in KEY_FILES.items():
            if path.endswith(ending):
                self.add(kind, text)
                return
        self.add_text(text)

    def count(self, kind: str) -> int:
        with self.lock:
            return sum(1 for found in self.kinds.values() if found == kind)

    def cut(self, text: str) -> tuple:
        """The text without secrets, and the kinds of secrets that were in it."""
        with self.lock:
            if self.pattern is None and self.kinds:
                self.pattern = re.compile("|".join(re.escape(v) for v in sorted(self.kinds, key=len, reverse=True)))
            pattern, kinds = self.pattern, dict(self.kinds)
        found = set()

        def replace(match):
            found.add(kinds[match.group()])
            return "[cut]"

        # Whole key blocks first: they may hold a key that is not in the list.
        text, blocks = re.subn(r"-----BEGIN ([A-Z ]*PRIVATE KEY)-----.*?-----END \1-----", "[cut]", text, flags=re.S)
        if blocks:
            found.add("private-key-block")
        if pattern:
            text = pattern.sub(replace, text)
        for kind, shape in SHAPES.items():
            text, hits = shape.subn("[cut]", text)
            if hits:
                found.add(kind)
        return text, found


class ContainerWatcher:
    """Reads the keys inside the app's containers while a test runs."""

    def __init__(self, values: SecretValues):
        self.values = values
        self.stopped = threading.Event()
        self.thread = threading.Thread(target=self.watch, daemon=True)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.stopped.set()
        self.thread.join()

    def watch(self):
        while not self.stopped.wait(1):
            names = subprocess.run(["docker", "ps", "-a", "--filter", "name=amnezia", "--format", "{{.Names}}"],
                                   capture_output=True, text=True).stdout.split()
            for name in names:
                # Fails for a container that has no such folder yet or was removed a moment ago; the next round
                # tries again, and run_tests.py fails if the expected kinds never turn up.
                archive = subprocess.run(["docker", "cp", f"{name}:/opt/amnezia", "-"], capture_output=True).stdout
                self.read(archive)

    def read(self, archive: bytes):
        try:
            with tarfile.open(fileobj=io.BytesIO(archive)) as files:
                for member in files:
                    if member.isfile() and member.size <= MAX_FILE_SIZE:
                        self.values.add_file(member.name, files.extractfile(member).read().decode(errors="replace"))
        except tarfile.TarError:
            pass


def add_folder(values: SecretValues, folder: Path):
    for path in folder.iterdir():
        values.add_text(path.read_text(errors="replace"))


def self_test():
    wg, psk = (base64.b64encode(bytes([n] * 31 + [7])).decode() for n in (250, 251))
    body = "\n".join("MIIEvQIBADANBgkqhkiG9w0BAQEFAASC%032d" % n for n in range(3))
    user = "0f0e0d0c-1111-4222-8333-444455556666"
    values = SecretValues()
    values.add("ssh-password", "a-long-made-up-password")
    values.add_text(make_test_data.encode({"containers": [{"awg": {"last_config": json.dumps(
        {"client_priv_key": wg, "config": f"[Interface]\nPrivateKey = {wg}\n[Peer]\nPresharedKey = {psk}\n"})}}]}))
    values.add_file("amnezia/xray/server.json", json.dumps({"clients": [{"id": user}], "shortIds": ["0123456789abcdef"]}))
    values.add_file("amnezia/dnstt/server.key", "ab" * 32 + "\n")
    values.add_file("amnezia/openvpn/AmneziaReq.key", f"-----BEGIN PRIVATE KEY-----\n{body}\n-----END PRIVATE KEY-----\n")
    values.add_file("amnezia/openvpn/ca.crt", "-----BEGIN CERTIFICATE-----\nMIIBpublicpublicpublic\n-----END CERTIFICATE-----\n")

    for text, kind in {
        "login a-long-made-up-password": "ssh-password",
        f"key {wg}": "wireguard-private-key",
        f"private_key={base64.b64decode(wg).hex()}": "wireguard-private-key",
        f"psk {psk}": "wireguard-preshared-key",
        f"clientId= {user}": "client-id",
        "sid=0123456789abcdef": "xray-short-id",
        "ab" * 32: "dns-tunnel-private-key",
        body.split()[1]: "openvpn-key",
        "vpn://" + "A" * 50: "vpn-link",
        "-----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----": "private-key-block",
    }.items():
        cut, kinds = values.cut(text)
        assert kinds == {kind}, (kind, kinds)
        assert "[cut]" in cut and text not in cut, kind
    for text in ("MIIBpublicpublicpublic", "installed: true", "PublicKey = " + "A" * 43 + "="):
        assert values.cut(text) == (text, set())

    # The archive "docker cp" writes
    data = io.BytesIO()
    with tarfile.open(fileobj=data, mode="w") as files:
        info = tarfile.TarInfo("amnezia/xray/xray_private.key")
        info.size = 44
        files.addfile(info, io.BytesIO(b"x" * 43 + b"\n"))
    watcher = ContainerWatcher(values)
    watcher.read(data.getvalue())
    watcher.read(b"")
    assert values.cut("x" * 43) == ("[cut]", {"xray-private-key"})
    assert values.count("xray-private-key") >= 1


if __name__ == "__main__":
    if sys.argv[1:] != ["--self-test"]:
        sys.exit(__doc__)
    self_test()
