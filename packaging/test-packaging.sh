#!/usr/bin/env bash
# Apache-2.0 — End-to-end self-test for MacOver-Lumine ad-hoc packaging and Ed25519 trust chain (ML-ADR-0004).
# Pure POSIX shell + Swift + jq + shasum + codesign (zero Python).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ED25519_PKG_DIR="${SCRIPT_DIR}/ed25519-tool"
PACKAGE_SCRIPT="${SCRIPT_DIR}/package-runtime.sh"

command -v jq >/dev/null 2>&1 || { echo "error: jq is required" >&2; exit 1; }

BINARY=""
METALLIB=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --binary) BINARY="${2:-}"; shift 2 ;;
        --metallib) METALLIB="${2:-}"; shift 2 ;;
        -h|--help)
            echo "Usage: test-packaging.sh [--binary <arm64-mach-o-path>] [--metallib <mlx.metallib-path>]" >&2
            exit 0
            ;;
        *)
            echo "error: unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

WORK_DIR="$(mktemp -d /tmp/ml-pkg-test-XXXXXX)"
cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

echo "[1/11] Building ed25519-tool (release)..."
swift build --package-path "$ED25519_PKG_DIR" -c release
ED25519_BIN_DIR="$(swift build --package-path "$ED25519_PKG_DIR" -c release --show-bin-path)"
ED25519_BIN="${ED25519_BIN_DIR}/ed25519-tool"
[[ -x "$ED25519_BIN" ]] || { echo "error: ed25519-tool binary missing at $ED25519_BIN" >&2; exit 1; }

if [[ -z "$BINARY" ]]; then
    echo "[2/11] Compiling temporary arm64 Swift Mach-O test binary (never a shell script)..."
    cat > "${WORK_DIR}/stub.swift" <<'SWIFT'
import Foundation
print("macover-lumine-packaging-stub")
SWIFT
    BINARY="${WORK_DIR}/stub-arm64"
    /usr/bin/swiftc -O "${WORK_DIR}/stub.swift" -o "$BINARY"
else
    echo "[2/11] Using provided binary: ${BINARY}"
    [[ -f "$BINARY" ]] || { echo "error: --binary not found: $BINARY" >&2; exit 2; }
fi

echo "[3/11] Generating ephemeral [current, next] and rogue Ed25519 keypairs..."
KEYS_DIR="${WORK_DIR}/keys"
"$ED25519_BIN" keygen --out-dir "$KEYS_DIR" --key-id "key-current-2026" >/dev/null
"$ED25519_BIN" keygen --out-dir "$KEYS_DIR" --key-id "key-next-2027" >/dev/null
"$ED25519_BIN" keygen --out-dir "$KEYS_DIR" --key-id "key-rogue" >/dev/null

DUAL_PUBKEYS="${KEYS_DIR}/trusted-public-keys.json"
jq -s '.[0].role = "current" | .[1].role = "next" | [.[0], .[1]]' \
    "${KEYS_DIR}/key-current-2026.public.json" \
    "${KEYS_DIR}/key-next-2027.public.json" > "$DUAL_PUBKEYS"

OUT_DIR="${WORK_DIR}/release"
VERSION="0.2.0"

METALLIB_ARGS=()
if [[ -n "$METALLIB" ]]; then
    [[ -f "$METALLIB" ]] || { echo "error: --metallib not found: $METALLIB" >&2; exit 2; }
    METALLIB_ARGS=(--metallib "$METALLIB")
fi

echo "[4/11] Packaging runtime with codesign -s - --options runtime and Ed25519 signatures..."
bash "$PACKAGE_SCRIPT" \
    --binary "$BINARY" \
    --version "$VERSION" \
    --out-dir "$OUT_DIR" \
    --private-key "${KEYS_DIR}/key-current-2026.private.json" \
    --key-id "key-current-2026" \
    --public-keys "$DUAL_PUBKEYS" \
    ${METALLIB_ARGS[@]+"${METALLIB_ARGS[@]}"} \
    --ed25519-tool "$ED25519_BIN"

BUNDLE_DIR="${OUT_DIR}/versions/${VERSION}"
MANIFEST="${OUT_DIR}/manifest.json"
MANIFEST_SIG="${OUT_DIR}/manifest.json.sig"
INDEX="${OUT_DIR}/index.json"
INDEX_SIG="${OUT_DIR}/index.json.sig"
ARCHIVE="${OUT_DIR}/macover-lumine-${VERSION}-arm64.tar.gz"

echo "[5/11] Verifying clean bundle, .sig envelopes, and extracted tar.gz archive..."
"$ED25519_BIN" verify --public-keys "$DUAL_PUBKEYS" --input "$MANIFEST" --sig "$MANIFEST_SIG" >/dev/null
"$ED25519_BIN" verify --public-keys "$DUAL_PUBKEYS" --input "$INDEX" --sig "$INDEX_SIG" >/dev/null
jq -e '.algorithm == "ed25519" and (.keyId | length > 0) and (.signature | test("^[A-Za-z0-9+/]{86}==$"))' "$MANIFEST_SIG" >/dev/null
jq -e '.algorithm == "ed25519" and (.keyId | length > 0) and (.signature | test("^[A-Za-z0-9+/]{86}==$"))' "$INDEX_SIG" >/dev/null

# Verify --channel whitelist rejects unsupported channel names (ML-ADR-0010).
set +e
CHANNEL_ERR="$(bash "$PACKAGE_SCRIPT" --binary "$BINARY" --version "0.2.1" --out-dir "${WORK_DIR}/bad-channel" --channel nightly 2>&1)"
CHANNEL_RC=$?
set -e
if [[ "$CHANNEL_RC" -ne 2 ]]; then
    echo "FAIL: expected exit code 2 for --channel nightly, got ${CHANNEL_RC}: ${CHANNEL_ERR}" >&2
    exit 1
fi
"$ED25519_BIN" verify-bundle \
    --index "$INDEX" \
    --index-sig "$INDEX_SIG" \
    --manifest "$MANIFEST" \
    --manifest-sig "$MANIFEST_SIG" \
    --public-keys "$DUAL_PUBKEYS" \
    --bundle-dir "$BUNDLE_DIR" >/dev/null

# Extract the tar.gz archive into a clean directory and verify zero AppleDouble/untracked files.
EXTRACT_DIR="${WORK_DIR}/extracted"
mkdir -p "$EXTRACT_DIR"
/usr/bin/tar -xzf "$ARCHIVE" -C "$EXTRACT_DIR"
"$ED25519_BIN" verify-bundle \
    --index "$INDEX" \
    --index-sig "$INDEX_SIG" \
    --manifest "$MANIFEST" \
    --manifest-sig "$MANIFEST_SIG" \
    --public-keys "$DUAL_PUBKEYS" \
    --bundle-dir "${EXTRACT_DIR}/versions/${VERSION}" >/dev/null

expect_verify_fail() {
    local label="$1"
    local expected_pattern="$2"
    shift 2
    local err_file="${WORK_DIR}/last_err.txt"
    if "$ED25519_BIN" verify-bundle "$@" > /dev/null 2> "$err_file"; then
        echo "FAIL [${label}]: verify-bundle unexpectedly succeeded!" >&2
        exit 1
    fi
    if ! grep -Eqi "$expected_pattern" "$err_file"; then
        echo "FAIL [${label}]: failed with unexpected stderr (expected /${expected_pattern}/):" >&2
        cat "$err_file" >&2
        exit 1
    fi
    echo "  PASS rejected (${label}): $(tr '\n' ' ' < "$err_file")"
}

clone_bundle() {
    local dst="$1"
    rm -rf "$dst"
    cp -R "$BUNDLE_DIR" "$dst"
}

echo "[6/11] Testing rejection: tampered binary bytes..."
TAMPER_DIR="${WORK_DIR}/bundle-tampered"
clone_bundle "$TAMPER_DIR"
TAMPER_BIN="${TAMPER_DIR}/bin/macover-lumine-server"
ORIG_SIZE="$(/usr/bin/stat -f '%z' "$TAMPER_BIN")"
LAST_HEX="$(tail -c 1 "$TAMPER_BIN" | od -An -tx1 | tr -d ' \n')"
if [[ "$LAST_HEX" == "ff" ]]; then
    NEW_BYTE='\376'
else
    NEW_BYTE='\377'
fi
printf "$NEW_BYTE" | dd of="$TAMPER_BIN" bs=1 seek=$((ORIG_SIZE - 1)) count=1 conv=notrunc 2>/dev/null
expect_verify_fail "tampered binary bytes" "SHA-256 mismatch|codesign" \
    --index "$INDEX" --index-sig "$INDEX_SIG" \
    --manifest "$MANIFEST" --manifest-sig "$MANIFEST_SIG" \
    --public-keys "$DUAL_PUBKEYS" --bundle-dir "$TAMPER_DIR"

echo "[7/11] Testing rejection: extra untracked file..."
EXTRA_DIR="${WORK_DIR}/bundle-extra"
clone_bundle "$EXTRA_DIR"
printf 'untracked-payload\n' > "${EXTRA_DIR}/bin/untracked.txt"
expect_verify_fail "extra untracked file" "untracked file" \
    --index "$INDEX" --index-sig "$INDEX_SIG" \
    --manifest "$MANIFEST" --manifest-sig "$MANIFEST_SIG" \
    --public-keys "$DUAL_PUBKEYS" --bundle-dir "$EXTRA_DIR"

echo "[8/11] Testing rejection: symlink injection..."
SYMLINK_DIR="${WORK_DIR}/bundle-symlink"
clone_bundle "$SYMLINK_DIR"
ln -s /etc/hosts "${SYMLINK_DIR}/bin/evil-link"
expect_verify_fail "symlink injection" "Symlink rejected" \
    --index "$INDEX" --index-sig "$INDEX_SIG" \
    --manifest "$MANIFEST" --manifest-sig "$MANIFEST_SIG" \
    --public-keys "$DUAL_PUBKEYS" --bundle-dir "$SYMLINK_DIR"

echo "[9/11] Testing rejection: expired notAfter..."
expect_verify_fail "expired notAfter" "Index expired" \
    --index "$INDEX" --index-sig "$INDEX_SIG" \
    --manifest "$MANIFEST" --manifest-sig "$MANIFEST_SIG" \
    --public-keys "$DUAL_PUBKEYS" --bundle-dir "$BUNDLE_DIR" \
    --now "2099-01-01T00:00:00Z"

echo "[10/11] Testing rejection: revoked cdhash, revoked keyId, and revoked version..."
CDHASH="$(jq -er '.executables[0].cdhash' "$MANIFEST")"

make_revoked_index() {
    local field="$1"
    local val="$2"
    local out_idx="$3"
    local out_sig="$4"
    local sign_key="$5"
    local sign_key_id="$6"
    jq --arg field "$field" --arg val "$val" --arg key_id "$sign_key_id" \
        '.keyId = $key_id | .revoked[$field] = [$val]' "$INDEX" > "$out_idx"
    "$ED25519_BIN" sign --private-key "$sign_key" --input "$out_idx" --output "$out_sig" >/dev/null
}

make_revoked_index "cdhashes" "$CDHASH" \
    "${WORK_DIR}/index-revoked-cdhash.json" "${WORK_DIR}/index-revoked-cdhash.json.sig" \
    "${KEYS_DIR}/key-current-2026.private.json" "key-current-2026"
expect_verify_fail "revoked cdhash" "Revoked cdhash" \
    --index "${WORK_DIR}/index-revoked-cdhash.json" --index-sig "${WORK_DIR}/index-revoked-cdhash.json.sig" \
    --manifest "$MANIFEST" --manifest-sig "$MANIFEST_SIG" \
    --public-keys "$DUAL_PUBKEYS" --bundle-dir "$BUNDLE_DIR"

# Dual-key revocation: sign index with 'next' key and revoke 'current' key used for manifest.
make_revoked_index "keyIds" "key-current-2026" \
    "${WORK_DIR}/index-revoked-keyid.json" "${WORK_DIR}/index-revoked-keyid.json.sig" \
    "${KEYS_DIR}/key-next-2027.private.json" "key-next-2027"
expect_verify_fail "revoked keyId" "Revoked keyId" \
    --index "${WORK_DIR}/index-revoked-keyid.json" --index-sig "${WORK_DIR}/index-revoked-keyid.json.sig" \
    --manifest "$MANIFEST" --manifest-sig "$MANIFEST_SIG" \
    --public-keys "$DUAL_PUBKEYS" --bundle-dir "$BUNDLE_DIR"

make_revoked_index "versions" "$VERSION" \
    "${WORK_DIR}/index-revoked-ver.json" "${WORK_DIR}/index-revoked-ver.json.sig" \
    "${KEYS_DIR}/key-current-2026.private.json" "key-current-2026"
expect_verify_fail "revoked version" "Revoked version" \
    --index "${WORK_DIR}/index-revoked-ver.json" --index-sig "${WORK_DIR}/index-revoked-ver.json.sig" \
    --manifest "$MANIFEST" --manifest-sig "$MANIFEST_SIG" \
    --public-keys "$DUAL_PUBKEYS" --bundle-dir "$BUNDLE_DIR"

echo "[11/11] Testing rejection: wrong public key..."
expect_verify_fail "wrong public key" "Unknown keyId|signature verification failed" \
    --index "$INDEX" --index-sig "$INDEX_SIG" \
    --manifest "$MANIFEST" --manifest-sig "$MANIFEST_SIG" \
    --public-keys "${KEYS_DIR}/key-rogue.public-keys.json" --bundle-dir "$BUNDLE_DIR"

# Also test wrong key with matching keyId (key substitution attack).
SUBST_PUBKEYS="${WORK_DIR}/subst-public-keys.json"
jq '[. | .keyId = "key-current-2026"]' "${KEYS_DIR}/key-rogue.public.json" > "$SUBST_PUBKEYS"
expect_verify_fail "wrong public key (same keyId)" "signature verification failed" \
    --index "$INDEX" --index-sig "$INDEX_SIG" \
    --manifest "$MANIFEST" --manifest-sig "$MANIFEST_SIG" \
    --public-keys "$SUBST_PUBKEYS" --bundle-dir "$BUNDLE_DIR"

if [[ -n "$METALLIB" ]]; then
    echo "[11b] Testing rejection: tampered bin/mlx.metallib..."
    TAMPER_MTL_DIR="${WORK_DIR}/bundle-tamper-metallib"
    clone_bundle "$TAMPER_MTL_DIR"
    TAMPER_MTL="${TAMPER_MTL_DIR}/bin/mlx.metallib"
    MTL_SIZE="$(/usr/bin/stat -f '%z' "$TAMPER_MTL")"
    LAST_MTL_HEX="$(tail -c 1 "$TAMPER_MTL" | od -An -tx1 | tr -d ' \n')"
    if [[ "$LAST_MTL_HEX" == "ff" ]]; then MTL_BYTE='\376'; else MTL_BYTE='\377'; fi
    printf "$MTL_BYTE" | dd of="$TAMPER_MTL" bs=1 seek=$((MTL_SIZE - 1)) count=1 conv=notrunc 2>/dev/null
    expect_verify_fail "tampered mlx.metallib" "SHA-256 mismatch" \
        --index "$INDEX" --index-sig "$INDEX_SIG" \
        --manifest "$MANIFEST" --manifest-sig "$MANIFEST_SIG" \
        --public-keys "$DUAL_PUBKEYS" --bundle-dir "$TAMPER_MTL_DIR"
fi

UPSTREAM_WEIGHTS="${SCRIPT_DIR}/upstream-weights.json"
if [[ -f "$UPSTREAM_WEIGHTS" ]]; then
    echo "[11c] Testing --weights-json packaging and Ed25519 bundle verification..."
    WEIGHTS_OUT_DIR="${WORK_DIR}/release-with-weights"
    bash "$PACKAGE_SCRIPT" \
        --binary "$BINARY" \
        --version "$VERSION" \
        --out-dir "$WEIGHTS_OUT_DIR" \
        --private-key "${KEYS_DIR}/key-current-2026.private.json" \
        --key-id "key-current-2026" \
        --public-keys "$DUAL_PUBKEYS" \
        --weights-json "$UPSTREAM_WEIGHTS" \
        ${METALLIB_ARGS[@]+"${METALLIB_ARGS[@]}"} \
        --ed25519-tool "$ED25519_BIN" >/dev/null
    jq -e '.weights | length == 2' "${WEIGHTS_OUT_DIR}/index.json" >/dev/null
    jq -e '.weights[0].sourceRepo == "https://huggingface.co/LumineResearch/Lumine2"' "${WEIGHTS_OUT_DIR}/index.json" >/dev/null
    "$ED25519_BIN" verify-bundle \
        --index "${WEIGHTS_OUT_DIR}/index.json" \
        --index-sig "${WEIGHTS_OUT_DIR}/index.json.sig" \
        --manifest "${WEIGHTS_OUT_DIR}/manifest.json" \
        --manifest-sig "${WEIGHTS_OUT_DIR}/manifest.json.sig" \
        --public-keys "$DUAL_PUBKEYS" \
        --bundle-dir "${WEIGHTS_OUT_DIR}/versions/${VERSION}" >/dev/null
    echo "  PASS embedded upstream weights verified under Ed25519 trust chain."
fi

echo "ALL PACKAGING AND TRUST-CHAIN TESTS PASSED."
