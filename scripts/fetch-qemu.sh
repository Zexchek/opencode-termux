#!/usr/bin/env bash
# Подтягивает Termux QEMU и его .so, раскладывает nativeLibraryDir.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
QEMU_VERSION="${QEMU_VERSION:-1:11.1.2}"

for cmd in curl python3 readelf patchelf; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "ERROR: нужен $cmd" >&2
    exit 1
  }
done

python3 "${ROOT_DIR}/scripts/fetch-qemu.py" \
  --repo-root "$ROOT_DIR" \
  --qemu-version "$QEMU_VERSION"
