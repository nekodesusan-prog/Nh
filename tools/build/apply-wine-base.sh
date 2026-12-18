#!/usr/bin/env bash
# Turns the wine submodule (public codex/wine-11.20-mobile) into the Steam accounts 2
# snapshot's Wine 11.22 tree. See build/wine-base/README.md. Idempotent: a marker inside
# the wine folder records the patch's hash; with it present nothing is done.
set -euo pipefail
ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
WINE="$ROOT/wine"
PATCH="$ROOT/build/wine-base/wine-11.22-madeira.patch"
[[ -f "$WINE/configure" ]] || { echo "apply-wine-base: wine submodule is missing" >&2; exit 1; }
want="$(shasum -a 256 "$PATCH" | cut -d' ' -f1)"
marker="$WINE/.madeira-wine-base"
if [[ -f "$marker" && "$(cat "$marker")" == "$want" ]]; then
  echo "wine base: already applied"
  exit 0
fi
if grep -q '^Wine version 11.22' "$WINE/VERSION" 2>/dev/null; then
  echo "wine base: tree is already Wine 11.22"
else
  git -C "$WINE" apply --whitespace=nowarn "$PATCH"
  echo "wine base: applied $(basename "$PATCH")"
fi
echo "$want" > "$marker"
