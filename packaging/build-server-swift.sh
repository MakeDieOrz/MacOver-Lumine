#!/usr/bin/env bash
# Apache-2.0 — Build statically linked `macover-lumine-server` + `mlx.metallib` via xcodebuild
# with two-pass compile-time SHA-256 embedding (ML-ADR-0004 / ML-ADR-0008).
# Pure POSIX shell (zero Python).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SERVER_PKG_DIR="${REPO_ROOT}/server-swift"

OUT_DIR=""
CONFIG="Release"
WITH_BENCH=0
SKIP_SMOKE=0

usage() {
    cat >&2 <<'EOF'
Usage: build-server-swift.sh --out-dir <dir> [--configuration Release|Debug] [--with-bench] [--skip-smoke]
EOF
    exit 2
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --out-dir) OUT_DIR="${2:-}"; shift 2 ;;
        --configuration) CONFIG="${2:-}"; shift 2 ;;
        --with-bench) WITH_BENCH=1; shift ;;
        --skip-smoke) SKIP_SMOKE=1; shift ;;
        -h|--help) usage ;;
        *) echo "error: unknown argument: $1" >&2; usage ;;
    esac
done

[[ -n "$OUT_DIR" ]] || usage
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

if [[ -z "${DEVELOPER_DIR:-}" && -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

# Cap parallel compiler jobs on <=16 GiB RAM machines so Cmlx C++ builds avoid swap thrashing.
MEM_BYTES="$(sysctl -n hw.memsize 2>/dev/null || echo 8589934592)"
JOBS=4
if [[ "$MEM_BYTES" -le 17179869184 ]]; then
    JOBS=2
fi

DERIVED_DIR="${SERVER_PKG_DIR}/DerivedData"

# Share module/SDK-stat/CAS caches across builds (and cap CAS at 4G) to avoid multi-GB duplication.
SHARED_DD_ROOT="${MACOVER_SHARED_XCODE_DD:-${HOME}/Library/Developer/Xcode/DerivedData}"
MODULE_CACHE_DIR="${MACOVER_MODULE_CACHE_DIR:-${SHARED_DD_ROOT}/ModuleCache.noindex}"
SDK_STAT_CACHE_DIR="${MACOVER_SDK_STAT_CACHE_DIR:-${SHARED_DD_ROOT}/SDKStatCaches.noindex}"
CAS_PATH="${MACOVER_CAS_PATH:-${HOME}/.cache/macover-xcode-cas}"
CAS_LIMIT_SIZE="${MACOVER_CAS_LIMIT_SIZE:-4G}"
CAS_MAX_MB="${MACOVER_CAS_MAX_MB:-4096}"
mkdir -p "$MODULE_CACHE_DIR" "$SDK_STAT_CACHE_DIR" "$CAS_PATH"

XCODEBUILD_CACHE_ARGS=(
    "MODULE_CACHE_DIR=${MODULE_CACHE_DIR}"
    "SDK_STAT_CACHE_DIR=${SDK_STAT_CACHE_DIR}"
    "COMPILATION_CACHE_CAS_PATH=${CAS_PATH}"
    "COMPILATION_CACHE_LIMIT_SIZE=${CAS_LIMIT_SIZE}"
    "ENABLE_CODE_COVERAGE=NO"
)

prune_cas_if_needed() {
    [[ -d "$CAS_PATH" ]] || return 0
    local cas_mb
    cas_mb="$(du -sm "$CAS_PATH" 2>/dev/null | awk '{print $1}' || echo 0)"
    if [[ "${cas_mb:-0}" -gt "$CAS_MAX_MB" ]]; then
        if xcrun llvm-cas --cas "$CAS_PATH" --prune >/dev/null 2>&1; then
            cas_mb="$(du -sm "$CAS_PATH" 2>/dev/null | awk '{print $1}' || echo 0)"
        fi
        if [[ "${cas_mb:-0}" -gt "$CAS_MAX_MB" ]]; then
            rm -rf "$CAS_PATH"
            mkdir -p "$CAS_PATH"
        fi
    fi
}

echo "[1/4] Pass 1: Building macover-lumine-server + mlx.metallib via xcodebuild (-jobs ${JOBS})..."
(
    cd "$SERVER_PKG_DIR"
    unset MACOVER_METALLIB_SHA256
    touch "${SERVER_PKG_DIR}/Sources/CMetallibDigest/digest.c"
    /usr/bin/xcodebuild build \
        -scheme macover-lumine-server \
        -configuration "$CONFIG" \
        -destination 'platform=macOS,arch=arm64' \
        -derivedDataPath "$DERIVED_DIR" \
        -jobs "$JOBS" \
        ARCHS=arm64 \
        ONLY_ACTIVE_ARCH=YES \
        "${XCODEBUILD_CACHE_ARGS[@]}"
)

PRODUCTS_DIR="${DERIVED_DIR}/Build/Products/${CONFIG}"
METALLIB_SRC="$(/usr/bin/find "$PRODUCTS_DIR" -name 'default.metallib' -type f | head -n 1)"
if [[ -z "$METALLIB_SRC" || ! -f "$METALLIB_SRC" ]]; then
    echo "error: failed to locate compiled default.metallib under $PRODUCTS_DIR" >&2
    exit 1
fi

OUT_METALLIB="${OUT_DIR}/mlx.metallib"
cp -f "$METALLIB_SRC" "$OUT_METALLIB"
chmod 0644 "$OUT_METALLIB"
METALLIB_SHA256="$(/usr/bin/shasum -a 256 "$OUT_METALLIB" | awk '{print tolower($1)}')"
echo "    Extracted mlx.metallib (sha256=${METALLIB_SHA256})"

echo "[2/4] Pass 2: Embedding compile-time metallib SHA-256 into CMetallibDigest and relinking..."
DIGEST_C="${SERVER_PKG_DIR}/Sources/CMetallibDigest/digest.c"
DIGEST_BACKUP="${OUT_DIR}/.digest.c.orig"
cp -f "$DIGEST_C" "$DIGEST_BACKUP"
restore_digest_c() {
    if [[ -f "$DIGEST_BACKUP" ]]; then
        cp -f "$DIGEST_BACKUP" "$DIGEST_C"
        rm -f "$DIGEST_BACKUP"
    fi
}
trap restore_digest_c EXIT

cat > "$DIGEST_C" <<EOF
// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

#include "metallib_digest.h"

const char *macover_embedded_metallib_sha256(void) {
    return "${METALLIB_SHA256}";
}
EOF

(
    cd "$SERVER_PKG_DIR"
    /usr/bin/xcodebuild build \
        -scheme macover-lumine-server \
        -configuration "$CONFIG" \
        -destination 'platform=macOS,arch=arm64' \
        -derivedDataPath "$DERIVED_DIR" \
        -jobs "$JOBS" \
        ARCHS=arm64 \
        ONLY_ACTIVE_ARCH=YES \
        "${XCODEBUILD_CACHE_ARGS[@]}"
)

SERVER_SRC="${PRODUCTS_DIR}/macover-lumine-server"
[[ -x "$SERVER_SRC" ]] || { echo "error: built binary missing at $SERVER_SRC" >&2; exit 1; }
OUT_SERVER="${OUT_DIR}/macover-lumine-server"
cp -f "$SERVER_SRC" "$OUT_SERVER"
chmod 0755 "$OUT_SERVER"

if [[ "$WITH_BENCH" -eq 1 ]]; then
    echo "[2b/4] Building lumine-bench..."
    (
        cd "$SERVER_PKG_DIR"
        /usr/bin/xcodebuild build \
            -scheme lumine-bench \
            -configuration "$CONFIG" \
            -destination 'platform=macOS,arch=arm64' \
            -derivedDataPath "$DERIVED_DIR" \
            -jobs "$JOBS" \
            ARCHS=arm64 \
            ONLY_ACTIVE_ARCH=YES \
            "${XCODEBUILD_CACHE_ARGS[@]}"
    )
    cp -f "${PRODUCTS_DIR}/lumine-bench" "${OUT_DIR}/lumine-bench"
    chmod 0755 "${OUT_DIR}/lumine-bench"
fi

restore_digest_c

echo "[3/4] Verifying static Mach-O arm64, zero custom dylibs, and embedded SHA-256..."
FILE_DESC="$(/usr/bin/file -b "$OUT_SERVER")"
if [[ "$FILE_DESC" != *"Mach-O"* || "$FILE_DESC" != *"arm64"* ]]; then
    echo "error: expected arm64 Mach-O binary, got: $FILE_DESC" >&2
    exit 1
fi

NON_SYSTEM_DYLIBS="$(/usr/bin/otool -L "$OUT_SERVER" | tail -n +2 | awk '{print $1}' | grep -Ev '^(/System/|/usr/lib/)' || true)"
if [[ -n "$NON_SYSTEM_DYLIBS" ]]; then
    echo "error: binary links non-system dynamic libraries (violates ML-ADR-0001 L2 / ML-ADR-0004):" >&2
    printf '%s\n' "$NON_SYSTEM_DYLIBS" >&2
    exit 1
fi

if ! /usr/bin/strings -a "$OUT_SERVER" | grep -F "$METALLIB_SHA256" >/dev/null; then
    echo "error: embedded METALLIB_SHA256 '$METALLIB_SHA256' not found in binary" >&2
    exit 1
fi

VERSION_OUT="$("$OUT_SERVER" --version)"
if [[ "$VERSION_OUT" != *"metallibSha256=${METALLIB_SHA256}"* ]]; then
    echo "error: --version did not report expected metallibSha256=${METALLIB_SHA256} (got: ${VERSION_OUT})" >&2
    exit 1
fi

if [[ "$SKIP_SMOKE" -eq 0 ]]; then
    echo "[4/4] Running ad-hoc Hardened Runtime codesign + metallib tamper exit-4 smoke test..."
    SMOKE_DIR="$(mktemp -d /tmp/ml-server-smoke-XXXXXX)"
    trap 'rm -rf "$SMOKE_DIR"; restore_digest_c' EXIT
    cp -f "$OUT_SERVER" "${SMOKE_DIR}/macover-lumine-server"
    cp -f "$OUT_METALLIB" "${SMOKE_DIR}/mlx.metallib"
    chmod 0755 "${SMOKE_DIR}/macover-lumine-server"
    chmod 0644 "${SMOKE_DIR}/mlx.metallib"
    /usr/bin/codesign -s - --options runtime --force --identifier "com.macover.lumine.server" "${SMOKE_DIR}/macover-lumine-server"

    "${SMOKE_DIR}/macover-lumine-server" --self-test-metal >/dev/null

    # Flip last byte of mlx.metallib copy and assert fail-closed exit code 4 BEFORE Metal loads.
    ORIG_SIZE="$(/usr/bin/stat -f '%z' "${SMOKE_DIR}/mlx.metallib")"
    LAST_HEX="$(tail -c 1 "${SMOKE_DIR}/mlx.metallib" | od -An -tx1 | tr -d ' \n')"
    if [[ "$LAST_HEX" == "ff" ]]; then NEW_BYTE='\376'; else NEW_BYTE='\377'; fi
    printf "$NEW_BYTE" | dd of="${SMOKE_DIR}/mlx.metallib" bs=1 seek=$((ORIG_SIZE - 1)) count=1 conv=notrunc 2>/dev/null

    set +e
    "${SMOKE_DIR}/macover-lumine-server" --self-test-metal >/dev/null 2>&1
    TAMPER_RC=$?
    set -e
    if [[ "$TAMPER_RC" -ne 4 ]]; then
        echo "error: expected exit code 4 on tampered mlx.metallib, got ${TAMPER_RC}" >&2
        exit 1
    fi
fi

prune_cas_if_needed

echo "SUCCESS: built ${OUT_SERVER} + ${OUT_METALLIB} (sha256=${METALLIB_SHA256})"
