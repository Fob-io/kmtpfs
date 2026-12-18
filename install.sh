#!/bin/sh
# Build kmtpfs. Checks dependencies and says what is missing; installs them only with --install-deps.
set -eu
cd "$(dirname "$0")"

need_deps=""
command -v brew >/dev/null 2>&1 || { echo "Homebrew not found: https://brew.sh"; exit 1; }
command -v pkg-config >/dev/null 2>&1 || need_deps="$need_deps pkg-config"
brew list --versions libmtp >/dev/null 2>&1 || need_deps="$need_deps libmtp"
pkg-config --exists fuse-t 2>/dev/null || need_fuset=1

if [ -n "$need_deps" ] || [ "${need_fuset:-0}" = 1 ]; then
    echo "Missing:${need_deps}$([ "${need_fuset:-0}" = 1 ] && echo ' fuse-t')"
    if [ "${1:-}" = "--install-deps" ]; then
        [ -n "$need_deps" ] && brew install $need_deps
        [ "${need_fuset:-0}" = 1 ] && brew install --cask macos-fuse-t/homebrew-cask/fuse-t
    else
        echo "Run: $0 --install-deps   (brew install libmtp pkg-config; brew install --cask macos-fuse-t/homebrew-cask/fuse-t)"
        exit 1
    fi
fi
make
echo "Built ./kmtpfs"
