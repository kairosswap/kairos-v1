#!/usr/bin/env bash
#
# verify.sh — reproduce and verify the SHA-256 of every exported source file.
#
# Each file in this export is pinned by a SHA-256 in `manifest.json` (and, in
# standard `sha256sum` format, in `manifest.sha256`). This script recomputes the
# hash of every listed file and checks it against those recorded values, so an
# auditor can independently confirm the source snapshot has not been altered.
#
# Usage:   ./verify.sh
# Exit:    0 = all files match; non-zero = at least one mismatch/missing file.
#
# (git blob SHA-1s are also recorded per file in manifest.json; reproduce one with
#  `git hash-object <file>`.)

set -euo pipefail
cd "$(dirname "$0")"

if [ ! -f manifest.sha256 ]; then
  echo "verify.sh: manifest.sha256 not found (run from the export root)" >&2
  exit 1
fi

echo "Verifying $(grep -c . manifest.sha256) files against manifest.sha256 ..."

if command -v sha256sum >/dev/null 2>&1; then
  sha256sum -c manifest.sha256
elif command -v shasum >/dev/null 2>&1; then
  shasum -a 256 -c manifest.sha256
else
  echo "verify.sh: need 'sha256sum' or 'shasum' on PATH" >&2
  exit 1
fi

echo "OK — all exported files match their recorded SHA-256 hashes."
