#!/bin/bash
set -euo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
if ! command -v brew >/dev/null; then
  echo "Install Homebrew from brew.sh, then retry setup." >&2
  exit 1
fi
dest="$HOME/Library/Application Support/Relay/bin"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1
brew install cmake pkgconf libplist openssl@3 gstreamer
git clone --depth 1 --branch v1.73.7 https://github.com/FDH2/UxPlay.git "$tmp/src"
cmake -S "$tmp/src" -B "$tmp/build" -DCMAKE_BUILD_TYPE=Release -DCMAKE_PREFIX_PATH="$(brew --prefix)" -DOPENSSL_ROOT_DIR="$(brew --prefix openssl@3)"
cmake --build "$tmp/build" --parallel 4
mkdir -p "$dest"
install -m 755 "$tmp/build/uxplay" "$dest/uxplay.new.$$"
mv "$dest/uxplay.new.$$" "$dest/uxplay"
