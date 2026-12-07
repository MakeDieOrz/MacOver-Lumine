#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: export_fixtures.sh <target-dir> [--contract-version <tag>]

Exports SHA-256-verified CC0 fixtures from contract/fixtures/ into <target-dir>
for cross-repository vendoring (no git submodules, ML-ADR-0001 / ML-ADR-0002).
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FIXTURES_DIR="$SCRIPT_DIR/fixtures"
MANIFEST_PATH="$FIXTURES_DIR/manifest.json"

if [[ ! -f "$MANIFEST_PATH" ]]; then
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

mkdir -p "$TARGET_DIR"
TARGET_ABS="$(cd "$TARGET_DIR" && pwd)"

if [[ "$TARGET_ABS" == "$FIXTURES_DIR" ]]; then
  echo "ERROR: Target directory must not be contract/fixtures itself" >&2
  exit 2
fi

python3 - "$FIXTURES_DIR" "$TARGET_ABS" "$CONTRACT_VERSION" "$SOURCE_COMMIT" <<'PY'
import hashlib
import json
import os
import shutil
import sys
from pathlib import Path

fixtures_dir = Path(sys.argv[1]).resolve()
target_dir = Path(sys.argv[2]).resolve()
contract_version = sys.argv[3]
source_commit = sys.argv[4]

manifest_path = fixtures_dir / "manifest.json"
manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
if manifest.get("license") != "CC0-1.0":
    raise SystemExit("ERROR: Expected manifest license to be CC0-1.0")

files = manifest.get("files")
if not isinstance(files, list) or not files:
    raise SystemExit("ERROR: Manifest contains no files")

indexed_paths = set()
for entry in files:
    rel = entry["path"]
    if rel.startswith("/") or ".." in Path(rel).parts:
        raise SystemExit(f"ERROR: Unsafe path in manifest: {rel}")
    indexed_paths.add(rel)
    src = fixtures_dir / rel
    if not src.is_file() or src.is_symlink():
        raise SystemExit(f"ERROR: Missing or non-regular fixture file: {rel}")
    data = src.read_bytes()
    actual_sha = hashlib.sha256(data).hexdigest()
    if actual_sha != entry["sha256"]:
        raise SystemExit(
            f"ERROR: SHA-256 mismatch for {rel}: expected {entry['sha256']}, got {actual_sha}"
        )
    if len(data) != entry["size"]:
        raise SystemExit(
            f"ERROR: Size mismatch for {rel}: expected {entry['size']}, got {len(data)}"
        )

# Ensure no unindexed files exist under contract/fixtures/
disk_paths = set()
for p in fixtures_dir.rglob("*"):
    if p.is_file() and p.name != "manifest.json":
        disk_paths.add(p.relative_to(fixtures_dir).as_posix())

extra = sorted(disk_paths - indexed_paths)
if extra:
    raise SystemExit(f"ERROR: Unindexed files in contract/fixtures/: {extra}")

if "LICENSE-CC0" not in indexed_paths:
    raise SystemExit("ERROR: LICENSE-CC0 must be indexed in manifest.json")

# Export verified CC0 files + manifest.json
sum_lines = []
for entry in sorted(files, key=lambda x: x["path"]):
    rel = entry["path"]
    src = fixtures_dir / rel
    dst = target_dir / rel
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(src, dst)
    # Re-hash destination to guarantee copy integrity
    dst_sha = hashlib.sha256(dst.read_bytes()).hexdigest()
    if dst_sha != entry["sha256"]:
        raise SystemExit(f"ERROR: Exported copy checksum mismatch for {rel}")
    sum_lines.append(f"{dst_sha}  {rel}")

dst_manifest = target_dir / "manifest.json"
shutil.copy2(manifest_path, dst_manifest)
manifest_sha = hashlib.sha256(dst_manifest.read_bytes()).hexdigest()
sum_lines.append(f"{manifest_sha}  manifest.json")

(target_dir / "SHA256SUMS").write_text("\n".join(sum_lines) + "\n", encoding="utf-8")

vendor_info = {
    "schemaVersion": "1.0",
    "sourceRepo": "MakeDieOrz/MacOver-Lumine",
    "contractVersion": contract_version,
    "sourceCommit": source_commit,
    "license": "CC0-1.0",
    "fileCount": len(files),
}
(target_dir / "VENDOR_INFO.json").write_text(
    json.dumps(vendor_info, indent=2) + "\n", encoding="utf-8"
)
print(f"Exported {len(files)} verified CC0 fixture files to {target_dir}")
PY

(cd "$TARGET_ABS" && shasum -a 256 -c SHA256SUMS >/dev/null)
echo "Verified exported checksums with shasum -a 256 -c SHA256SUMS"
