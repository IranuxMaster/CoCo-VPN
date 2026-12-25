#!/bin/bash
# Reads the log of a build made with COCO_CONAN_NO_PREBUILTS=1 and lists where each Conan package came from.
# Fails when a package came from Amnezia's package server, or when the log shows no package built from source.
# Usage: check-source-build.sh <build log>
set -euo pipefail

log="$1"
packages=$(tr -d '\r' < "$log" \
    | grep -oE '[a-z0-9_+.-]+/[A-Za-z0-9_.-]+(@[a-z]+)?#[0-9a-f]+:[0-9a-f]+(#[0-9a-f]+)? - (Build|Download \([a-z0-9-]+\))' \
    | sed -E 's/#[^ ]+ - / - /' | sort -u || true)

echo "### Conan packages"
echo '```'
echo "$packages"
echo '```'

if grep -qE '\(amnezia\)|artifactory\.amnezia' "$log"; then
    echo "FAILED: the build used Amnezia's package server."
    exit 1
fi
if ! grep -q ' - Build$' <<< "$packages"; then
    echo "FAILED: no package was built from source."
    exit 1
fi
echo "No package came from Amnezia's package server."
