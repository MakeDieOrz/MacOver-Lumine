#!/usr/bin/env bash
# Apache-2.0 — Package a MacOver-Lumine runtime binary into an immutable versioned
# directory + tar.gz archive with ad-hoc Hardened Runtime codesign, CDHash pinning,
# manifest.json / index.json generation, and optional Ed25519 signing (ML-ADR-0004).
# Pure POSIX shell + Swift + jq + shasum + codesign (zero Python).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ED25519_PKG_DIR="${SCRIPT_DIR}/ed25519-tool"

command -v jq >/dev/null 2>&1 || { echo "error: jq is required" >&2; exit 1; }

usage() {
    cat >&2 <<'EOF'
Usage: package-runtime.sh --binary <path> --version <ver> --out-dir <dir> [options]

Required:
  --binary <path>            Path to arm64 Mach-O executable (never a shell script)
  --version <ver>            SemVer runtime version (e.g. 0.2.0)
  --out-dir <dir>            Output directory for versions/<ver>/, archive, manifest, index

Optional:
  --private-key <path>       Ed25519 private key JSON (signs manifest.json & index.json)
  --key-id <id>              Key identifier (defaults to keyId inside --private-key or "unsigned-dev")
  --public-keys <path>       Optional JSON array of public keys to embed in index.json
  --metallib <path>          Optional mlx.metallib to bundle and hash into manifest.json
  --protocol-version <ver>   Wire protocol version (default: 1.0)
  --min-host-version <ver>   Minimum MacOver host SemVer (default: 1.2.2)
  --base-url <url>           Base release URL for archive/manifest links
  --not-after <iso8601>      Explicit UTC ISO-8601 index expiry (default: now + 90 days)
  --not-after-days <days>    Days until index expiry if --not-after omitted (default: 90)
  --channel <name>           Release channel: stable|beta|mock (default: stable)
  --weights-json <path>      Optional JSON array matching index.schema.json .weights[]
  --ed25519-tool <path>      Prebuilt ed25519-tool executable path
EOF
    exit 2
}

BINARY=""
VERSION=""
OUT_DIR=""
PRIVATE_KEY=""
KEY_ID=""
PUBLIC_KEYS=""
METALLIB=""
PROTOCOL_VERSION="1.0"
MIN_HOST_VERSION="1.2.2"
BASE_URL=""
NOT_AFTER=""
NOT_AFTER_DAYS="90"
CHANNEL="stable"
WEIGHTS_JSON=""
ED25519_BIN=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --binary)            BINARY="${2:-}"; shift 2 ;;
        --version)           VERSION="${2:-}"; shift 2 ;;
        --out-dir)           OUT_DIR="${2:-}"; shift 2 ;;
        --private-key)       PRIVATE_KEY="${2:-}"; shift 2 ;;
        --key-id)            KEY_ID="${2:-}"; shift 2 ;;
        --public-keys)       PUBLIC_KEYS="${2:-}"; shift 2 ;;
        --metallib)          METALLIB="${2:-}"; shift 2 ;;
        --protocol-version)  PROTOCOL_VERSION="${2:-}"; shift 2 ;;
        --min-host-version)  MIN_HOST_VERSION="${2:-}"; shift 2 ;;
        --base-url)          BASE_URL="${2:-}"; shift 2 ;;
        --not-after)         NOT_AFTER="${2:-}"; shift 2 ;;
        --not-after-days)    NOT_AFTER_DAYS="${2:-}"; shift 2 ;;
        --channel)           CHANNEL="${2:-}"; shift 2 ;;
        --weights-json)      WEIGHTS_JSON="${2:-}"; shift 2 ;;
        --ed25519-tool)      ED25519_BIN="${2:-}"; shift 2 ;;
        -h|--help)           usage ;;
        *)
            echo "error: unknown argument: $1" >&2
            usage
            ;;
    esac
done

[[ -n "$BINARY" && -n "$VERSION" && -n "$OUT_DIR" ]] || usage
[[ -f "$BINARY" ]] || { echo "error: binary not found: $BINARY" >&2; exit 2; }

if [[ -n "$METALLIB" && ! -f "$METALLIB" ]]; then
    echo "error: metallib not found: $METALLIB" >&2
    exit 2
fi
if [[ -n "$PRIVATE_KEY" && ! -f "$PRIVATE_KEY" ]]; then
    echo "error: private key not found: $PRIVATE_KEY" >&2
    exit 2
fi
if [[ -n "$PUBLIC_KEYS" && ! -f "$PUBLIC_KEYS" ]]; then
    echo "error: public keys file not found: $PUBLIC_KEYS" >&2
    exit 2
fi
if [[ -n "$WEIGHTS_JSON" ]]; then
    if [[ ! -f "$WEIGHTS_JSON" ]]; then
        echo "error: weights JSON file not found: $WEIGHTS_JSON" >&2
        exit 2
    fi
    if ! jq -e 'type == "array" and length >= 1' "$WEIGHTS_JSON" >/dev/null; then
        echo "error: --weights-json must contain a non-empty JSON array" >&2
        exit 2
    fi
fi

# Validate SemVer / protocol version / not-after-days using pure bash regex.
SEMVER_RE='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'
PROTO_RE='^[0-9]+\.[0-9]+(\.[0-9]+)?$'
if [[ ! "$VERSION" =~ $SEMVER_RE ]]; then
    echo "error: --version '$VERSION' is not valid SemVer" >&2
    exit 2
fi
if [[ ! "$MIN_HOST_VERSION" =~ $SEMVER_RE ]]; then
    echo "error: --min-host-version '$MIN_HOST_VERSION' is not valid SemVer" >&2
    exit 2
fi
if [[ ! "$PROTOCOL_VERSION" =~ $PROTO_RE ]]; then
    echo "error: --protocol-version '$PROTOCOL_VERSION' is not valid protocol version" >&2
    exit 2
fi
if [[ ! "$NOT_AFTER_DAYS" =~ ^[0-9]+$ ]]; then
    echo "error: --not-after-days must be a non-negative integer" >&2
    exit 2
fi
case "$CHANNEL" in
    stable|beta|mock) ;;
    *)
        echo "error: --channel '$CHANNEL' must be one of: stable, beta, mock" >&2
        exit 2
        ;;
esac

# Resolve keyId from private key JSON if provided.
if [[ -n "$PRIVATE_KEY" ]]; then
    PK_KEY_ID="$(jq -er '.keyId | select(type == "string" and length > 0)' "$PRIVATE_KEY")" || {
        echo "error: private key JSON missing valid keyId: $PRIVATE_KEY" >&2
        exit 2
    }
    if [[ -n "$KEY_ID" && "$KEY_ID" != "$PK_KEY_ID" ]]; then
        echo "error: --key-id '$KEY_ID' does not match private key keyId '$PK_KEY_ID'" >&2
        exit 2
    fi
    KEY_ID="$PK_KEY_ID"
elif [[ -z "$KEY_ID" ]]; then
    KEY_ID="unsigned-dev"
fi

if [[ -z "$BASE_URL" ]]; then
    BASE_URL="https://github.com/MakeDieOrz/MacOver-Lumine/releases/download/v${VERSION}"
fi
BASE_URL="${BASE_URL%/}"

# Verify input binary is a genuine arm64 Mach-O executable (never sign a shell script).
FILE_DESC="$(/usr/bin/file -b "$BINARY")"
if [[ "$FILE_DESC" != *"Mach-O"* || "$FILE_DESC" != *"arm64"* ]]; then
    echo "error: --binary must be an arm64 Mach-O executable; got: $FILE_DESC" >&2
    exit 2
fi

# Enforce append-only immutable versioned directory (ML-ADR-0004).
VERSION_DIR="${OUT_DIR}/versions/${VERSION}"
if [[ -e "$VERSION_DIR" ]]; then
    echo "error: immutable version directory already exists: $VERSION_DIR" >&2
    exit 1
fi

mkdir -p "${VERSION_DIR}/bin"
TARGET_BIN="${VERSION_DIR}/bin/macover-lumine-server"
cp -f "$BINARY" "$TARGET_BIN"
chmod 0755 "$TARGET_BIN"

# Ad-hoc sign with Hardened Runtime (--options runtime) per ML-ADR-0004.
/usr/bin/codesign -s - --options runtime --force --identifier "com.macover.lumine.server" "$TARGET_BIN"
/usr/bin/codesign --verify --strict --verbose=2 "$TARGET_BIN"

CODESIGN_INFO="$(/usr/bin/codesign -dvvv "$TARGET_BIN" 2>&1)"
CDHASH="$(printf '%s\n' "$CODESIGN_INFO" | awk -F= '/^CDHash=/{print tolower($2); exit}')"
if [[ ! "$CDHASH" =~ ^[0-9a-f]{40}$ ]]; then
    echo "error: failed to extract 40-char hex CDHash from codesign output:" >&2
    printf '%s\n' "$CODESIGN_INFO" >&2
    exit 1
fi
if ! printf '%s\n' "$CODESIGN_INFO" | grep -q 'flags=.*runtime'; then
    echo "error: signed binary is missing Hardened Runtime flag:" >&2
    printf '%s\n' "$CODESIGN_INFO" >&2
    exit 1
fi

BIN_SHA256="$(/usr/bin/shasum -a 256 "$TARGET_BIN" | awk '{print tolower($1)}')"
BIN_SIZE="$(/usr/bin/stat -f '%z' "$TARGET_BIN")"

METALLIB_SHA256=""
METALLIB_SIZE="0"
if [[ -n "$METALLIB" ]]; then
    TARGET_METALLIB="${VERSION_DIR}/bin/mlx.metallib"
    cp -f "$METALLIB" "$TARGET_METALLIB"
    chmod 0644 "$TARGET_METALLIB"
    METALLIB_SHA256="$(/usr/bin/shasum -a 256 "$TARGET_METALLIB" | awk '{print tolower($1)}')"
    METALLIB_SIZE="$(/usr/bin/stat -f '%z' "$TARGET_METALLIB")"
fi

# Create immutable tar.gz archive without macOS AppleDouble (._*) metadata files.
ARCHIVE_NAME="macover-lumine-${VERSION}-arm64.tar.gz"
ARCHIVE_PATH="${OUT_DIR}/${ARCHIVE_NAME}"
COPYFILE_DISABLE=1 /usr/bin/tar -czf "$ARCHIVE_PATH" -C "$OUT_DIR" "versions/${VERSION}"
ARCHIVE_SHA256="$(/usr/bin/shasum -a 256 "$ARCHIVE_PATH" | awk '{print tolower($1)}')"
ARCHIVE_SIZE="$(/usr/bin/stat -f '%z' "$ARCHIVE_PATH")"

GENERATED_AT="$(/bin/date -u '+%Y-%m-%dT%H:%M:%SZ')"
if [[ -z "$NOT_AFTER" ]]; then
    NOT_AFTER="$(/bin/date -u -v+"${NOT_AFTER_DAYS}d" '+%Y-%m-%dT%H:%M:%SZ')"
fi

MANIFEST_PATH="${OUT_DIR}/manifest.json"
INDEX_PATH="${OUT_DIR}/index.json"

jq -n \
    --arg version "$VERSION" \
    --arg protocolVersion "$PROTOCOL_VERSION" \
    --arg minHostVersion "$MIN_HOST_VERSION" \
    --arg keyId "$KEY_ID" \
    --arg cdhash "$CDHASH" \
    --arg binSha256 "$BIN_SHA256" \
    --argjson binSize "$BIN_SIZE" \
    --arg metallibSha256 "$METALLIB_SHA256" \
    --argjson metallibSize "$METALLIB_SIZE" \
    --arg createdAt "$GENERATED_AT" \
    '{
        schemaVersion: "1.0",
        id: "lumine",
        version: $version,
        protocolVersion: $protocolVersion,
        minHostVersion: $minHostVersion,
        arch: "arm64",
        keyId: $keyId,
        metallibSha256: (if $metallibSha256 == "" then null else $metallibSha256 end),
        createdAt: $createdAt,
        executables: [
            {
                path: "bin/macover-lumine-server",
                cdhash: $cdhash
            }
        ],
        files: (
            [
                {
                    path: "bin/macover-lumine-server",
                    sha256: $binSha256,
                    size: $binSize,
                    mode: "0755"
                }
            ]
            + (if $metallibSha256 == "" then [] else [
                {
                    path: "bin/mlx.metallib",
                    sha256: $metallibSha256,
                    size: $metallibSize,
                    mode: "0644"
                }
            ] end)
        )
    }' > "$MANIFEST_PATH"

MANIFEST_SHA256="$(/usr/bin/shasum -a 256 "$MANIFEST_PATH" | awk '{print tolower($1)}')"

if [[ -n "$PUBLIC_KEYS" ]]; then
    jq -n \
        --arg version "$VERSION" \
        --arg protocolVersion "$PROTOCOL_VERSION" \
        --arg minHostVersion "$MIN_HOST_VERSION" \
        --arg keyId "$KEY_ID" \
        --arg cdhash "$CDHASH" \
        --arg generatedAt "$GENERATED_AT" \
        --arg notAfter "$NOT_AFTER" \
        --arg archiveUrl "${BASE_URL}/${ARCHIVE_NAME}" \
        --arg archiveSha256 "$ARCHIVE_SHA256" \
        --argjson archiveSize "$ARCHIVE_SIZE" \
        --arg manifestUrl "${BASE_URL}/manifest.json" \
        --arg manifestSigUrl "${BASE_URL}/manifest.json.sig" \
        --arg manifestSha256 "$MANIFEST_SHA256" \
        --arg channel "$CHANNEL" \
        --slurpfile rawKeys "$PUBLIC_KEYS" \
        '{
            schemaVersion: "1.0",
            id: "lumine",
            keyId: $keyId,
            generatedAt: $generatedAt,
            notAfter: $notAfter,
            latest: $version,
            versions: [
                {
                    version: $version,
                    protocolVersion: $protocolVersion,
                    minHostVersion: $minHostVersion,
                    arch: "arm64",
                    archiveUrl: $archiveUrl,
                    archiveSha256: $archiveSha256,
                    archiveSize: $archiveSize,
                    manifestUrl: $manifestUrl,
                    manifestSigUrl: $manifestSigUrl,
                    manifestSha256: $manifestSha256,
                    cdhashes: [$cdhash],
                    publishedAt: $generatedAt,
                    channel: $channel
                }
            ],
            revoked: {
                versions: [],
                cdhashes: [],
                keyIds: []
            },
            publicKeys: (
                $rawKeys[0] | map(
                    {
                        keyId: .keyId,
                        algorithm: "Ed25519",
                        role: (.role // "current"),
                        publicKeyBase64: (.publicKeyBase64 // .publicKey)
                    }
                    + (if .notAfter then { notAfter: .notAfter } else {} end)
                )
            )
        }' > "$INDEX_PATH"
else
    jq -n \
        --arg version "$VERSION" \
        --arg protocolVersion "$PROTOCOL_VERSION" \
        --arg minHostVersion "$MIN_HOST_VERSION" \
        --arg keyId "$KEY_ID" \
        --arg cdhash "$CDHASH" \
        --arg generatedAt "$GENERATED_AT" \
        --arg notAfter "$NOT_AFTER" \
        --arg archiveUrl "${BASE_URL}/${ARCHIVE_NAME}" \
        --arg archiveSha256 "$ARCHIVE_SHA256" \
        --argjson archiveSize "$ARCHIVE_SIZE" \
        --arg manifestUrl "${BASE_URL}/manifest.json" \
        --arg manifestSigUrl "${BASE_URL}/manifest.json.sig" \
        --arg manifestSha256 "$MANIFEST_SHA256" \
        --arg channel "$CHANNEL" \
        '{
            schemaVersion: "1.0",
            id: "lumine",
            keyId: $keyId,
            generatedAt: $generatedAt,
            notAfter: $notAfter,
            latest: $version,
            versions: [
                {
                    version: $version,
                    protocolVersion: $protocolVersion,
                    minHostVersion: $minHostVersion,
                    arch: "arm64",
                    archiveUrl: $archiveUrl,
                    archiveSha256: $archiveSha256,
                    archiveSize: $archiveSize,
                    manifestUrl: $manifestUrl,
                    manifestSigUrl: $manifestSigUrl,
                    manifestSha256: $manifestSha256,
                    cdhashes: [$cdhash],
                    publishedAt: $generatedAt,
                    channel: $channel
                }
            ],
            revoked: {
                versions: [],
                cdhashes: [],
                keyIds: []
            }
        }' > "$INDEX_PATH"
fi

if [[ -n "$WEIGHTS_JSON" ]]; then
    INDEX_TMP="${INDEX_PATH}.weights.tmp"
    jq --slurpfile w "$WEIGHTS_JSON" '.weights = $w[0]' "$INDEX_PATH" > "$INDEX_TMP"
    mv "$INDEX_TMP" "$INDEX_PATH"
fi

if [[ -n "$PRIVATE_KEY" ]]; then
    if [[ -z "$ED25519_BIN" ]]; then
        RELEASE_BIN_DIR="$(swift build --package-path "$ED25519_PKG_DIR" -c release --show-bin-path)"
        if [[ ! -x "${RELEASE_BIN_DIR}/ed25519-tool" ]]; then
            swift build --package-path "$ED25519_PKG_DIR" -c release >/dev/null
        fi
        ED25519_BIN="${RELEASE_BIN_DIR}/ed25519-tool"
    fi

    "$ED25519_BIN" sign \
        --private-key "$PRIVATE_KEY" \
        --input "$MANIFEST_PATH" \
        --output "${MANIFEST_PATH}.sig" >/dev/null

    "$ED25519_BIN" sign \
        --private-key "$PRIVATE_KEY" \
        --input "$INDEX_PATH" \
        --output "${INDEX_PATH}.sig" >/dev/null
fi

echo "Packaged version ${VERSION}:"
echo "  bundle:   ${VERSION_DIR}"
echo "  archive:  ${ARCHIVE_PATH} (sha256=${ARCHIVE_SHA256})"
echo "  cdhash:   ${CDHASH}"
echo "  manifest: ${MANIFEST_PATH}"
echo "  index:    ${INDEX_PATH}"
if [[ -n "$PRIVATE_KEY" ]]; then
    echo "  signed:   ${MANIFEST_PATH}.sig, ${INDEX_PATH}.sig (keyId=${KEY_ID})"
fi
