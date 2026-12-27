#!/bin/sh
# curl installer for agentshot prebuilt macOS (Apple Silicon) releases.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/taokeqin/agentshot/main/install.sh | sh
#   curl -fsSL .../install.sh | sh -s -- --version 0.4.0 --dir "$HOME/.local/bin"
#
# Environment overrides:
#   AGENTSHOT_VERSION       release version (without or with leading "v")
#   AGENTSHOT_INSTALL_DIR   destination directory (default: $HOME/.local/bin)
#   AGENTSHOT_REPO          GitHub owner/repo (default: taokeqin/agentshot)
set -eu

REPO="${AGENTSHOT_REPO:-taokeqin/agentshot}"
VERSION="${AGENTSHOT_VERSION:-}"
INSTALL_DIR="${AGENTSHOT_INSTALL_DIR:-${HOME:-}/.local/bin}"
ASSET="agentshot-macos-arm64.tar.gz"

say() { printf '%s\n' "$*"; }
err() { printf 'agentshot-install: %s\n' "$*" >&2; }
die() { err "$*"; exit 1; }

usage() {
    cat <<'EOF'
Install the agentshot prebuilt binary for macOS 15.2+ on Apple Silicon.

Usage: install.sh [options]

Options:
  --version VER     Install an exact release version (e.g. 0.4.0 or v0.4.0)
  --dir DIR         Install directory (default: $HOME/.local/bin)
  -h, --help        Show this help

Environment:
  AGENTSHOT_VERSION, AGENTSHOT_INSTALL_DIR, AGENTSHOT_REPO
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --version)
            [ "$#" -ge 2 ] || die "--version needs a value"
            VERSION="${2#v}"
            shift 2
            ;;
        --version=*)
            VERSION="${1#--version=}"
            VERSION="${VERSION#v}"
            shift
            ;;
        --dir)
            [ "$#" -ge 2 ] || die "--dir needs a value"
            INSTALL_DIR="$2"
            shift 2
            ;;
        --dir=*)
            INSTALL_DIR="${1#--dir=}"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "unknown option: $1 (try --help)"
            ;;
    esac
done

[ -n "${HOME:-}" ] || die "HOME is not set"
[ -n "$INSTALL_DIR" ] || die "--dir must not be empty"

case "$VERSION" in
    "") ;;
    *[!0-9A-Za-z._-]*) die "invalid version: $VERSION" ;;
esac

case "$INSTALL_DIR" in
    "~") INSTALL_DIR="$HOME" ;;
    "~/"*) INSTALL_DIR="$HOME/${INSTALL_DIR#~/}" ;;
esac

OS="$(uname -s 2>/dev/null || printf unknown)"
ARCH="$(uname -m 2>/dev/null || printf unknown)"
if [ "$OS" != "Darwin" ]; then
    die "agentshot currently supports macOS only (detected $OS)"
fi
if [ "$ARCH" != "arm64" ]; then
    die "agentshot currently supports Apple Silicon (arm64) only (detected $ARCH)"
fi

MACOS_VERSION="$(sw_vers -productVersion 2>/dev/null || printf '0.0')"
if ! awk -v v="$MACOS_VERSION" 'BEGIN {
    n = split(v, a, ".")
    major = a[1] + 0
    minor = (n >= 2 ? a[2] + 0 : 0)
    exit !((major > 15) || (major == 15 && minor >= 2))
}'; then
    die "agentshot requires macOS 15.2+ (detected $MACOS_VERSION)"
fi

for tool in curl tar shasum awk; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done

if [ -n "$VERSION" ]; then
    BASE_URL="https://github.com/${REPO}/releases/download/v${VERSION}"
else
    BASE_URL="https://github.com/${REPO}/releases/latest/download"
fi

TMP_ROOT="${TMPDIR:-/tmp}"
TMP_ROOT="${TMP_ROOT%/}"
TMP_DIR="$(mktemp -d "${TMP_ROOT}/agentshot-install.XXXXXX")" || die "failed to create temp directory"
trap 'rm -rf "$TMP_DIR"' EXIT HUP INT TERM

say "Downloading ${BASE_URL}/${ASSET}"
curl -fsSL --retry 3 --connect-timeout 15 "$BASE_URL/$ASSET" -o "$TMP_DIR/$ASSET" ||
    die "failed to download $BASE_URL/$ASSET"
curl -fsSL --retry 3 --connect-timeout 15 "$BASE_URL/SHA256SUMS.txt" -o "$TMP_DIR/SHA256SUMS.txt" ||
    die "failed to download $BASE_URL/SHA256SUMS.txt"

EXPECTED="$(awk -v f="$ASSET" '$2 == f || $2 == "*" f { print $1; exit }' "$TMP_DIR/SHA256SUMS.txt")"
[ -n "$EXPECTED" ] || die "SHA256SUMS.txt has no entry for $ASSET"
[ "${#EXPECTED}" -eq 64 ] || die "invalid SHA-256 entry for $ASSET"
case "$EXPECTED" in
    *[!0-9a-fA-F]*) die "invalid SHA-256 entry for $ASSET" ;;
esac
ACTUAL="$(shasum -a 256 "$TMP_DIR/$ASSET" | awk '{print $1}')"
[ "$ACTUAL" = "$EXPECTED" ] || die "SHA-256 mismatch for $ASSET (expected $EXPECTED, got $ACTUAL)"

mkdir -p "$TMP_DIR/extract"
tar -tzf "$TMP_DIR/$ASSET" > "$TMP_DIR/members.txt" || die "invalid archive: $ASSET"
while IFS= read -r member || [ -n "$member" ]; do
    case "$member" in
        ""|"agentshot"|"./agentshot") ;;
        *) die "unexpected archive member: $member" ;;
    esac
done < "$TMP_DIR/members.txt"
tar -xzf "$TMP_DIR/$ASSET" -C "$TMP_DIR/extract" || die "failed to extract $ASSET"
[ -f "$TMP_DIR/extract/agentshot" ] || die "archive does not contain agentshot"
chmod 0755 "$TMP_DIR/extract/agentshot" || die "failed to make agentshot executable"
"$TMP_DIR/extract/agentshot" version >/dev/null 2>&1 ||
    die "downloaded agentshot failed to run; macOS 15.2+ on Apple Silicon is required"

mkdir -p "$INSTALL_DIR" || die "failed to create install directory: $INSTALL_DIR"
TARGET="$INSTALL_DIR/agentshot"
STAGED="$INSTALL_DIR/.agentshot.tmp.$$"
cp "$TMP_DIR/extract/agentshot" "$STAGED" || die "failed to copy agentshot to $INSTALL_DIR"
chmod 0755 "$STAGED" || die "failed to set executable permission on $STAGED"
mv -f "$STAGED" "$TARGET" || die "failed to install agentshot to $TARGET"

INSTALLED_VERSION="$("$TARGET" version 2>/dev/null || printf 'agentshot')"
say "Installed ${INSTALLED_VERSION} to ${TARGET}"
case ":${PATH:-}:" in
    *":${INSTALL_DIR}:"*) ;;
    *) say "Add to PATH: export PATH=\"${INSTALL_DIR}:\$PATH\"" ;;
esac
say "Next: run 'agentshot doctor --json' and grant Screen Recording permission to your terminal/app."
say "Optional: install the agent skill with 'agentshot install-skill --target all --json'."
