#!/usr/bin/env bash
# Copies every skill in this repo into ~/.claude/skills (personal skills, no plugin needed).
# Usage: bash install.sh            (run from a clone of this repo)
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST_ROOT="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills"
mkdir -p "$DEST_ROOT"
for SKILL in "$ROOT"/plugins/*/skills/*/; do
  NAME="$(basename "$SKILL")"
  DEST="$DEST_ROOT/$NAME"
  if [ -e "$DEST" ]; then
    mkdir -p "$DEST_ROOT/.backup"
    mv "$DEST" "$DEST_ROOT/.backup/$NAME-$(date +%Y%m%d-%H%M%S)"
    echo "Previous $NAME moved to $DEST_ROOT/.backup/"
  fi
  cp -R "$SKILL" "$DEST"
  echo "Installed: $DEST"
done
echo "Open a NEW Claude Code session to use it."
