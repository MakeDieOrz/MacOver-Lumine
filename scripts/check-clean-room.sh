#!/usr/bin/env bash
# Apache-2.0 — Clean-room, license boundary, and no-weights/no-secrets guard (ML-ADR-0001, ML-ADR-0007).
# Pure POSIX shell + git + grep + awk (zero Python, zero external dependencies).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(git -C "$SCRIPT_DIR/.." rev-parse --show-toplevel)"
cd "$REPO_ROOT"

SELF_PATH="scripts/check-clean-room.sh"
VIOLATIONS=0
SCANNED=0

report_violation() {
    printf '  - %s\n' "$1" >&2
    VIOLATIONS=$((VIOLATIONS + 1))
}

# 1. Check for forbidden git submodules (ML-ADR-0001 L5).
while IFS= read -r stage_line; do
    [[ -n "$stage_line" ]] || continue
    report_violation "[submodule] Forbidden git submodule entry tracked: ${stage_line}"
done < <(git ls-files --stage | grep -E '^160000 ' || true)

is_code_file() {
    local lower="$1"
    local base="$2"
    case "$base" in
        Package.swift|Makefile|CMakeLists.txt) return 0 ;;
    esac
    case "$lower" in
        *.swift|*.m|*.mm|*.c|*.h|*.cpp|*.cc|*.hpp|*.py|*.sh|*.bash|*.zsh|*.metal|*.rb|*.js|*.ts|*.go|*.rs|*.plist)
            return 0 ;;
        *)
            return 1 ;;
    esac
}

# Patterns constructed cleanly for macOS BSD grep -E (no PCRE \b).
SPDX_FORBIDDEN_RE='SPDX-License-Identifier[[:space:]]*:.*(^|[^A-Za-z0-9_])(A?GPL|LGPL)([^A-Za-z0-9_]|$)'
GPL_BOILERPLATE_RE='(This[[:space:]]+program[[:space:]]+is[[:space:]]+free[[:space:]]+software[:;,[:space:]]+you[[:space:]]+can[[:space:]]+redistribute[[:space:]]+it|under[[:space:]]+the[[:space:]]+terms[[:space:]]+of[[:space:]]+the[[:space:]]+GNU[[:space:]]+(Affero[[:space:]]+)?General[[:space:]]+Public[[:space:]]+License[[:space:]]+as[[:space:]]+published|along[[:space:]]+with[[:space:]]+this[[:space:]]+program\.[[:space:]]+If[[:space:]]+not,[[:space:]]+see[[:space:]]+<https?://www\.gnu\.org/licenses)'
GPL_CODE_RE='GNU[[:space:]]+(Affero[[:space:]]+)?General[[:space:]]+Public[[:space:]]+License'
PEM_KEY_RE='-----BEGIN[[:space:]]+([A-Z0-9]+[[:space:]]+)*PRIVATE[[:space:]]+KEY-----'
ED25519_PRIV_RE='"privateKeyBase64"[[:space:]]*:[[:space:]]*"[A-Za-z0-9+/=]{32,}"'
PLAYTOOLS_IMPORT_RE='(^|[[:space:]])(@?import|#include)[[:space:]]+["<]?PlayTools([^A-Za-z0-9_]|$)'
PLAYCOVER_COPY_RE='(Copyright.*PlayCover|io\.playcover\.|PlayTools\.framework|dlopen[[:space:]]*\(.*PlayTools|pt_register_hidden_loopback_port|(class|struct|enum|actor|protocol)[[:space:]]+Play(Cover|Tools|App|Chain)[A-Za-z0-9_]*)'

# 2. Scan every tracked (including staged) file safely via null-delimited git ls-files.
while IFS= read -r -d '' rel_path; do
    SCANNED=$((SCANNED + 1))
    lower_path="$(printf '%s' "$rel_path" | tr '[:upper:]' '[:lower:]')"
    base_name="${rel_path##*/}"

    # Forbidden filenames.
    case "$base_name" in
        .gitmodules|COPYING|LICENSE.GPL|LICENSE-GPL|LICENSE.AGPL|LICENSE-AGPL)
            report_violation "[forbidden-file] ${rel_path}: forbidden filename '${base_name}'"
            ;;
    esac

    # Forbidden weight / key / dylib extensions (ML-ADR-0001 L2 & L4).
    case "$lower_path" in
        *.safetensors|*.gguf|*.mlpackage|*.mlmodelc|*.npz|*.metallib|*.key|*.pem|*.p12|*.p8|*.dylib|*.private.json)
            report_violation "[forbidden-ext] ${rel_path}: forbidden model weight, key, or dylib extension"
            ;;
    esac

    # Swift-first mainline guard: .py files are forbidden outside tools/offline-convert/ (ML-ADR-0008).
    case "$lower_path" in
        tools/offline-convert/*) ;;
        *.py)
            report_violation "[swift-first] ${rel_path}: Python files are forbidden outside tools/offline-convert/ (ML-ADR-0008)"
            ;;
    esac

    # Forbidden directory segments (models/, *.mlpackage/, *.mlmodelc/, *.framework/, *.xcframework/).
    case "/${lower_path}" in
        */models/*)
            report_violation "[forbidden-dir] ${rel_path}: directory named 'models/' is forbidden"
            ;;
    esac
    case "/${lower_path}" in
        *.mlpackage/*|*.mlmodelc/*|*.framework/*|*.xcframework/*)
            report_violation "[forbidden-bundle] ${rel_path}: forbidden model or framework bundle directory"
            ;;
    esac

    # Skip self for content regexes so pattern literals do not self-trigger.
    if [[ "$rel_path" == "$SELF_PATH" ]]; then
        continue
    fi

    # Only inspect existing regular non-symlink non-binary files.
    if [[ ! -f "$rel_path" || -L "$rel_path" ]]; then
        continue
    fi
    if ! grep -Iq . "$rel_path" 2>/dev/null; then
        continue
    fi

    # Private key material check across all tracked text files.
    if hit="$(grep -nE -e "$PEM_KEY_RE" -- "$rel_path" | head -n 1)" && [[ -n "$hit" ]]; then
        report_violation "[secret] ${rel_path}:${hit%%:*}: PEM private key block"
    fi
    if hit="$(grep -nE -e "$ED25519_PRIV_RE" -- "$rel_path" | head -n 1)" && [[ -n "$hit" ]]; then
        report_violation "[secret] ${rel_path}:${hit%%:*}: embedded Ed25519 privateKeyBase64 literal"
    fi

    # Forbidden SPDX GPL/AGPL/LGPL identifier across all tracked text files.
    if hit="$(grep -niE -e "$SPDX_FORBIDDEN_RE" -- "$rel_path" | head -n 1)" && [[ -n "$hit" ]]; then
        report_violation "[license] ${rel_path}:${hit%%:*}: forbidden GPL/AGPL/LGPL SPDX identifier"
    fi

    # GPL/AGPL license header boilerplate across all tracked text files.
    if hit="$(grep -niE -e "$GPL_BOILERPLATE_RE" -- "$rel_path" | head -n 1)" && [[ -n "$hit" ]]; then
        report_violation "[license] ${rel_path}:${hit%%:*}: GPL/AGPL license header boilerplate"
    fi

    # Stricter GPL header & PlayCover/PlayTools source-copy checks on code/build files.
    if is_code_file "$lower_path" "$base_name"; then
        if hit="$(grep -niE -e "$GPL_CODE_RE" -- "$rel_path" | head -n 1)" && [[ -n "$hit" ]]; then
            report_violation "[license] ${rel_path}:${hit%%:*}: GPL/AGPL license reference in code"
        fi
        if hit="$(grep -nE -e "$PLAYTOOLS_IMPORT_RE" -- "$rel_path" | head -n 1)" && [[ -n "$hit" ]]; then
            report_violation "[clean-room] ${rel_path}:${hit%%:*}: PlayTools import/include"
        fi
        if hit="$(grep -niE -e "$PLAYCOVER_COPY_RE" -- "$rel_path" | head -n 1)" && [[ -n "$hit" ]]; then
            report_violation "[clean-room] ${rel_path}:${hit%%:*}: forbidden PlayCover/PlayTools code pattern"
        fi
    fi

    # Swift-first mainline guard: shell scripts & CI workflows outside tools/offline-convert/ must not invoke python/python3.
    case "$lower_path" in
        tools/offline-convert/*) ;;
        *.sh|*.bash|*.zsh|.github/workflows/*.yml|.github/workflows/*.yaml)
            if hit="$(grep -nE '^[[:space:]]*[^#]*([[:space:];|&(]|^)python3?([[:space:]]|$)' -- "$rel_path" | head -n 1)" && [[ -n "$hit" ]]; then
                report_violation "[swift-first] ${rel_path}:${hit%%:*}: python/python3 invocation is forbidden in mainline scripts/CI (ML-ADR-0008)"
            fi
            ;;
    esac
done < <(git ls-files -z)

if [[ "$VIOLATIONS" -gt 0 ]]; then
    echo "CLEAN-ROOM CHECK FAILED (${VIOLATIONS} violation(s) across ${SCANNED} tracked files)." >&2
    exit 1
fi

echo "CLEAN-ROOM CHECK PASSED (${SCANNED} tracked files scanned; 0 violations)."
