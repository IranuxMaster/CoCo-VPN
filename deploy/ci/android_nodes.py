"""Finds a place to tap in what "uiautomator dump" saved, for the emulator test.

android_nodes.py FILE TEXT        prints "x y", the middle of the first node with this text or description
android_nodes.py FILE ID NEAR     the same for the node with the resource id ID that is closest to the text NEAR in the
                                  tree, such as the arrow that unfolds the notification saying NEAR

Exit code 1 when there is no such node.
"""
import re
import sys
import xml.etree.ElementTree as ET


def says(node, text):
    return text in (node.get("text"), node.get("content-desc"))


def find(root, wanted, near=None):
    if near is None:
        return next((node for node in root.iter("node") if says(node, wanted)), None)
    best = None
    # In document order an inner node comes after the ones around it, so the last match is the smallest.
    for branch in root.iter("node"):
        nodes = list(branch.iter("node"))
        if any(says(node, near) for node in nodes):
            best = next((node for node in nodes if node.get("resource-id") == wanted), best)
    return best


def main(path, wanted, near=None):
    node = find(ET.parse(path).getroot(), wanted, near)
    if node is None:
        return 1
    left, top, right, bottom = map(int, re.findall(r"-?\d+", node.get("bounds")))
    print((left + right) // 2, (top + bottom) // 2)
    return 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:4]))
