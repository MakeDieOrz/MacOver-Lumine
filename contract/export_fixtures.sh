#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: export_fixtures.sh <target-dir> [--contract-version <tag>]

Exports SHA-256-verified CC0 fixtures from contract/fixtures/ into <target-dir>
for cross-repository vendoring (no git submodules; ML-ADR-0001 / ML-ADR-0002).
EOF
}

if [[ $# -lt 1 ]]; then
  usage >&2
  exit 2
fi

TARGET_DIR=""
CONTRACT_VERSION=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --contract-version)
      if [[ $# -lt 2 ]]; then
        echo "ERROR: --contract-version requires a value" >&2
        exit 2
      fi
      CONTRACT_VERSION="$2"
      shift 2
      ;;
    -*)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [[ -n "$TARGET_DIR" ]]; then
        echo "ERROR: Unexpected extra argument: $1" >&2
        usage >&2
        exit 2
      fi
      TARGET_DIR="$1"
      shift
      ;;
  esac
done

if [[ -z "$TARGET_DIR" || "$TARGET_DIR" == "/" ]]; then
  echo "ERROR: Invalid target directory: '$TARGET_DIR'" >&2
  exit 2
fi

for cmd in jq shasum awk find sort diff; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: Required command not found: $cmd" >&2
    exit 1
  fi
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FIXTURES_DIR="$SCRIPT_DIR/fixtures"
MANIFEST_PATH="$FIXTURES_DIR/manifest.json"

if [[ ! -f "$MANIFEST_PATH" || -L "$MANIFEST_PATH" ]]; then
  echo "ERROR: Fixture manifest not found: $MANIFEST_PATH" >&2
  exit 1
fi

SOURCE_COMMIT="unknown"
if command -v git >/dev/null 2>&1 && git -C "$REPO_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  SOURCE_COMMIT="$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
  if [[ -z "$CONTRACT_VERSION" ]]; then
    CONTRACT_VERSION="$(git -C "$REPO_ROOT" describe --tags --match 'contract-v*' --exact-match 2>/dev/null || git -C "$REPO_ROOT" describe --tags --match 'contract-v*' 2>/dev/null || echo contract-v1)"
  fi
fi

if [[ -z "$CONTRACT_VERSION" ]]; then
  CONTRACT_VERSION="contract-v1"
fi

LICENSE_ID="$(jq -r '.license // ""' "$MANIFEST_PATH")"
if [[ "$LICENSE_ID" != "CC0-1.0" ]]; then
  echo "ERROR: Expected manifest license to be CC0-1.0, got '$LICENSE_ID'" >&2
  exit 1
fi

FILE_COUNT="$(jq -r '.files | if type == "array" then length else 0 end' "$MANIFEST_PATH")"
if [[ "$FILE_COUNT" -lt 1 ]]; then
  echo "ERROR: Manifest contains no files" >&2
  exit 1
fi

HAS_CC0_LICENSE="$(jq -r '.files | map(select(.path == "LICENSE-CC0")) | length' "$MANIFEST_PATH")"
if [[ "$HAS_CC0_LICENSE" -lt 1 ]]; then
  echo "ERROR: LICENSE-CC0 must be indexed in manifest.json" >&2
  exit 1
fi

# Verify no unindexed or missing files exist under contract/fixtures/
INDEXED_LIST="$(mktemp /tmp/ml-idx-XXXXXX)"
DISK_LIST="$(mktemp /tmp/ml-dsk-XXXXXX)"
trap 'rm -f "$INDEXED_LIST" "$DISK_LIST"' EXIT

jq -r '.files[].path' "$MANIFEST_PATH" | LC_ALL=C sort > "$INDEXED_LIST"
(
  cd "$FIXTURES_DIR"
  find . -type f ! -name 'manifest.json' | sed 's|^\./||' | LC_ALL=C sort
) > "$DISK_LIST"

if ! diff -u "$INDEXED_LIST" "$DISK_LIST" >/dev/null 2>&1; then
  echo "ERROR: contract/fixtures/ files do not match manifest.json:" >&2
  diff -u "$INDEXED_LIST" "$DISK_LIST" >&2 || true
  exit 1
fi

mkdir -p "$TARGET_DIR"
TARGET_ABS="$(cd "$TARGET_DIR" && pwd)"

if [[ "$TARGET_ABS" == "$FIXTURES_DIR" ]]; then
  echo "ERROR: Target directory must not be contract/fixtures itself" >&2
  exit 2
fi

SUMS_TMP="$TARGET_ABS/SHA256SUMS"
: > "$SUMS_TMP"

while IFS=$'\t' read -r rel expected_sha expected_size; do
  case "$rel" in
    /*|*../*|*/..|..)
      echo "ERROR: Unsafe relative path in manifest: $rel" >&2
      exit 1
      ;;
  esac

  src="$FIXTURES_DIR/$rel"
  if [[ ! -f "$src" || -L "$src" ]]; then
    echo "ERROR: Missing or non-regular fixture file: $rel" >&2
    exit 1
  fi

  actual_sha="$(shasum -a 256 "$src" | awk '{print $1}')"
  if [[ "$actual_sha" != "$expected_sha" ]]; then
    echo "ERROR: SHA-256 mismatch for $rel: expected $expected_sha, got $actual_sha" >&2
    exit 1
  fi

  actual_size="$(wc -c < "$src" | tr -d '[:space:]')"
  if [[ "$actual_size" != "$expected_size" ]]; then
    echo "ERROR: Size mismatch for $rel: expected $expected_size, got $actual_size" >&2
    exit 1
  fi

  dst="$TARGET_ABS/$rel"
  mkdir -p "$(dirname "$dst")"
  cp -p "$src" "$dst"

  dst_sha="$(shasum -a 256 "$dst" | awk '{print $1}')"
  if [[ "$dst_sha" != "$expected_sha" ]]; then
    echo "ERROR: Exported copy checksum mismatch for $rel" >&2
    exit 1
  fi

  printf '%s  %s\n' "$dst_sha" "$rel" >> "$SUMS_TMP"
done < <(jq -r '.files | sort_by(.path)[] | [.path, .sha256, (.size | tostring)] | @tsv' "$MANIFEST_PATH")

cp -p "$MANIFEST_PATH" "$TARGET_ABS/manifest.json"
manifest_sha="$(shasum -a 256 "$TARGET_ABS/manifest.json" | awk '{print $1}')"
printf '%s  %s\n' "$manifest_sha" "manifest.json" >> "$SUMS_TMP"

jq -n \
  --arg schemaVersion "1.0" \
  --arg sourceRepo "MakeDieOrz/MacOver-Lumine" \
  --arg contractVersion "$CONTRACT_VERSION" \
  --arg sourceCommit "$SOURCE_COMMIT" \
  --arg license "CC0-1.0" \
  --argjson fileCount "$FILE_COUNT" \
  '{
    schemaVersion: $schemaVersion,
    sourceRepo: $sourceRepo,
    contractVersion: $contractVersion,
    sourceCommit: $sourceCommit,
    license: $license,
    fileCount: $fileCount
  }' > "$TARGET_ABS/VENDOR_INFO.json"

(cd "$TARGET_ABS" && shasum -a 256 -c SHA256SUMS >/dev/null)
echo "Exported $FILE_COUNT verified CC0 fixture files to $TARGET_ABS"
echo "Verified exported checksums with shasum -a 256 -c SHA256SUMS"
