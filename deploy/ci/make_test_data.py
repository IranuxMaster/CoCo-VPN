#!/usr/bin/env python3
"""Makes the vpn:// keys the import tests need, from the keys MultipleExportsTest exported off the test server.

    make_test_data.py EXPORT_DIR    prints NAME=VALUE lines (never to a public log)
    make_test_data.py --self-test   checks the codec
"""
import base64
import json
import sys
import zlib
from pathlib import Path

# variable -> (exported file, the name the tests expect the server to have)
EXPORTED = {
    "THIRD_PARTY_AWG_VPN_KEY": ("awg2.key", "AWG Server"),
    "THIRD_PARTY_WIRE_GUARD_VPN_KEY": ("wireguard.key", "WireGuard Server"),
    "THIRD_PARTY_OPEN_VPN_KEY": ("openvpn.key", "OpenVPN Server"),
    "THIRD_PARTY_XRAY_VPN_KEY": ("xray.key", "Xray Server"),
}

# Protocols the app can still import but no longer installs, so there is no server to export them from.
OLD_CONTAINERS = {
    "THIRD_PARTY_CLOAK_VPN_KEY": ("amnezia-openvpn-cloak", "Cloak Server"),
    "THIRD_PARTY_SS_VPN_KEY": ("amnezia-shadowsocks", "ShadowSocks Server"),
    "THIRD_PARTY_IKEV_VPN_KEY": ("amnezia-ipsec", "IKEv2 Server"),
}


def decode(key: str) -> dict:
    """vpn:// + base64url without padding of Qt's qCompress: 4 bytes of length, then zlib."""
    text = key.strip()
    if not text.startswith("vpn://"):
        raise ValueError("not a vpn:// key")
    text = text[len("vpn://"):]
    raw = base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))
    plain = zlib.decompress(raw[4:])
    if len(plain) != int.from_bytes(raw[:4], "big"):
        raise ValueError("the length does not match")
    return json.loads(plain)


def encode(config: dict) -> str:
    plain = json.dumps(config).encode()
    raw = len(plain).to_bytes(4, "big") + zlib.compress(plain, 8)
    return "vpn://" + base64.urlsafe_b64encode(raw).decode().rstrip("=")


def make(export_dir: Path) -> dict:
    keys = {}
    for variable, (file_name, name) in EXPORTED.items():
        config = decode((export_dir / file_name).read_text())
        config["description"] = config["displayName"] = name
        keys[variable] = encode(config)
    for variable, (container, name) in OLD_CONTAINERS.items():
        keys[variable] = encode({"containers": [{"container": container}], "defaultContainer": container,
                                 "hostName": "192.0.2.10", "description": name})
    keys["THIRD_PARTY_PREMIUM_VPN_KEY"] = encode({
        "config_version": 2, "description": "Amnezia Premium",
        "api_config": {"service_type": "amnezia-premium"}, "auth_data": {"api_key": "made-up"}})
    keys["SELF_HOSTED_ADMIN_EXPORT_ROUND_TRIP_VPN_KEY"] = (export_dir / "full_access.key").read_text().strip()
    return keys


def main() -> int:
    if sys.argv[1:] == ["--self-test"]:
        sample = {"hostName": "192.0.2.1", "description": "نمونه", "containers": []}
        assert decode(encode(sample)) == sample
        return 0
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    for variable, key in make(Path(sys.argv[1])).items():
        print(f"{variable}={key}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
