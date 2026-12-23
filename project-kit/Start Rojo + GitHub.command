#!/bin/zsh -l
# Double-click: runs Rojo and uploads this folder to GitHub at the same time.
# Leave the window open while you work. Ctrl+C stops it.
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
cd "$(dirname "$0")" || exit 1
if lsof -nP -iTCP:34872 -sTCP:LISTEN >/dev/null 2>&1; then
	echo "Rojo is already running. Close the other window first, or just press Connect in Studio."
	exit 1
fi
exec node tools/team-sync/team-sync.mjs --yes
