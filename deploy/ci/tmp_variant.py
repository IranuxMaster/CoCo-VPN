"""Temporary: links some of the VPN libraries as main does. Usage: tmp_variant.py MAIN_CMAKE awg|ovpn|main|none"""
import re, sys
mainfile, arm = sys.argv[1:]
path = 'client/cmake/android.cmake'
new, old = open(path).read(), open(mainfile).read()
if arm == 'main': new = old
blocks = {'awg': r'find_package\(awg-android.*?(?=find_package\(amnezia-libxray)', 'ovpn': r'find_package\(openvpn-pt-android.*?(?=set\(APP_ANDROID_PACKAGE_SOURCE_DIR)'}
if arm in blocks:
    was = re.search(blocks[arm], old, re.S)[0]
    new, n = re.subn(blocks[arm], lambda m: was, new, count=1, flags=re.S); assert n == 1
open(path, 'w').write(new)
