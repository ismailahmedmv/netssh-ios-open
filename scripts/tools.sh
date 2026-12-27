#!/bin/bash
# Downloads the pinned code-check tools once, checks their SHA-256, and prints the path of the one asked for.
#   scripts/tools.sh gitleaks   ->  path to gitleaks
#   scripts/tools.sh swiftlint  ->  path to swiftlint
# No Homebrew needed. Works on the Mac (Apple silicon or Intel) and in Linux cloud sessions.
# To upgrade a tool: change its version and the three hashes below in one commit (hashes are on the release page,
# or run `shasum -a 256` on the downloaded files), then run scripts/lint.sh and scripts/secrets-scan.sh.
set -euo pipefail

GITLEAKS_VERSION=8.30.1
GITLEAKS_SHA_darwin_arm64=b40ab0ae55c505963e365f271a8d3846efbc170aa17f2607f13df610a9aeb6a5
GITLEAKS_SHA_darwin_x64=dfe101a4db2255fc85120ac7f3d25e4342c3c20cf749f2c20a18081af1952709
GITLEAKS_SHA_linux_x64=551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb

SWIFTLINT_VERSION=0.65.1
SWIFTLINT_SHA_darwin=c1e429b0599cf1b516f369a2d9ec04eaf0e436f3c12b637df8851fa52ff694d0   # portable_swiftlint.zip (universal)
SWIFTLINT_SHA_linux_x64=caeed6f4a679c35539ffaf124f6c4ab4a8416917f7d8796279dc52b74026059d # swiftlint_linux_amd64.zip

CACHE=${NETSSH_TOOLS:-$HOME/.cache/netssh-tools}
OS=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in arm64|aarch64) ARCH=arm64 ;; *) ARCH=x64 ;; esac

sha256() { if command -v shasum >/dev/null; then shasum -a 256 "$1"; else sha256sum "$1"; fi | cut -d' ' -f1; }
fetch() { # url sha file
  curl -fsSL --retry 3 -o "$3" "$1"
  [ "$(sha256 "$3")" = "$2" ] || { rm -f "$3"; echo "Checksum mismatch for $1. Not using it." >&2; exit 1; }
}

case "${1:-}" in
  gitleaks)
    DIR="$CACHE/gitleaks-$GITLEAKS_VERSION"; BIN="$DIR/gitleaks"
    if [ ! -x "$BIN" ]; then
      var="GITLEAKS_SHA_${OS}_${ARCH}"; SHA=${!var:-}
      [ -n "$SHA" ] || { echo "No pinned gitleaks for $OS/$ARCH." >&2; exit 1; }
      mkdir -p "$DIR"; F="$DIR/gitleaks.tar.gz"
      fetch "https://github.com/gitleaks/gitleaks/releases/download/v$GITLEAKS_VERSION/gitleaks_${GITLEAKS_VERSION}_${OS}_${ARCH}.tar.gz" "$SHA" "$F"
      tar -xzf "$F" -C "$DIR" gitleaks && rm -f "$F"
    fi
    echo "$BIN" ;;
  swiftlint)
    DIR="$CACHE/swiftlint-$SWIFTLINT_VERSION"
    if [ "$OS" = darwin ]; then
      BIN="$DIR/swiftlint"; ZIP=portable_swiftlint.zip; SHA=$SWIFTLINT_SHA_darwin
    else
      [ "$ARCH" = x64 ] || { echo "No pinned SwiftLint for linux/$ARCH." >&2; exit 1; }
      BIN="$DIR/swiftlint-static"; ZIP=swiftlint_linux_amd64.zip; SHA=$SWIFTLINT_SHA_linux_x64
    fi
    if [ ! -x "$BIN" ]; then
      mkdir -p "$DIR"; F="$DIR/$ZIP"
      fetch "https://github.com/realm/SwiftLint/releases/download/$SWIFTLINT_VERSION/$ZIP" "$SHA" "$F"
      (cd "$DIR" && unzip -oq "$ZIP" && rm -f "$ZIP")
    fi
    echo "$BIN" ;;
  *) echo "usage: scripts/tools.sh gitleaks|swiftlint" >&2; exit 2 ;;
esac
