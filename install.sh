#!/usr/bin/env bash
# install.sh — symlink the `memory` CLI into a bin dir on $PATH.
#
# Default: ~/.local/bin. Override with INSTALL_BIN=/usr/local/bin.
# Symlink so `git pull` takes effect without reinstalling.

set -euo pipefail

HERE="$( cd -P "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
BIN="${INSTALL_BIN:-$HOME/.local/bin}"

mkdir -p "$BIN"
ln -sf "$HERE/memory" "$BIN/memory"
echo "installed: $BIN/memory -> $HERE/memory"

case ":$PATH:" in
  *":$BIN:"*) ;;
  *) echo "note: $BIN is not on \$PATH. Add it to your shell profile." ;;
esac

"$BIN/memory" help >/dev/null
echo "ok: memory help runs"
