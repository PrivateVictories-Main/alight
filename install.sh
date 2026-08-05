#!/bin/bash
# alight installer -- one command, no app, no UI.
#   curl -fsSL https://raw.githubusercontent.com/PrivateVictories-Main/alight/main/install.sh | bash
# Builds from source (needs Xcode Command Line Tools / a Swift toolchain),
# installs to ~/.local/bin/alight, and starts the LaunchAgent.
set -euo pipefail

REPO="${ALIGHT_REPO:-https://github.com/PrivateVictories-Main/alight}"

if ! command -v swift >/dev/null 2>&1; then
    echo "alight needs the Swift toolchain to build."
    echo "Install Xcode Command Line Tools first:  xcode-select --install"
    exit 1
fi

workdir="$(mktemp -d /tmp/alight-build.XXXXXX)"
trap 'rm -rf "$workdir"' EXIT

echo "==> Fetching alight..."
git clone --quiet --depth 1 "$REPO" "$workdir/alight"
cd "$workdir/alight"

echo "==> Building (release)..."
swift build -c release 2>&1 | tail -1

echo "==> Installing..."
.build/release/alight install

echo ""
echo "Done. 'alight status' shows the dashboard; 'alight uninstall' removes it."
