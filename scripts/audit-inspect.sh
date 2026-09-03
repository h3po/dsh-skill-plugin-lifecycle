#!/usr/bin/env bash
# audit-inspect.sh — Phase 2 mechanical report: manifest summary, patch parse,
# file inventory, and a static scan for dangerous patterns across every
# JS/TS file in the quarantined package. The agent STILL reads every file.
#
# Usage: audit-inspect.sh <quarantine-dir>
# Exit codes: 0 clean, 2 critical patterns/anomalies found, 3 tooling failure.
set -uo pipefail

Q="${1:-}"
[ -n "$Q" ] || { echo "usage: audit-inspect.sh <quarantine-dir>" >&2; exit 3; }
[ -d "$Q" ] || { echo "error: not a directory: $Q" >&2; exit 3; }

# Locate node
NODE="$(command -v node || echo /usr/bin/node)"
[ -x "$NODE" ] || { echo "error: node not found" >&2; exit 3; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
export AUDIT_SCRIPT_DIR="$SCRIPT_DIR"

# Locate a js-yaml module for structured patch parsing (best effort).
# Search generic locations derived from $HOME (never an absolute /home/<user>)
# plus an explicit override; the npx cache path is the npm-standard $HOME/.npm/_npx.
JSYAML=""
for cand in \
  "${AUDIT_JSYAML:-}" \
  "$HOME/.npm/_npx/"*/node_modules/js-yaml \
  "$HOME/.dsh/profiles/node_modules/js-yaml" \
  "$(npm root -g 2>/dev/null)/js-yaml"; do
  if [ -f "$cand/package.json" ]; then JSYAML="$(cd "$(dirname "$cand")" && pwd)"; break; fi
done
export AUDIT_JSYAML="${JSYAML:-}"

"$NODE" "$SCRIPT_DIR/audit-inspect.js" "$Q"
exit $?
