#!/usr/bin/env bash
# pre-screen.sh — SEARCH-phase ranking aid. For each candidate package spec,
# pulls cheap registry metadata (no install) and prints an auditability
# comparison table: dependency count, unpacked size, lifecycle scripts,
# last publish, maintainers, provenance.
#
# The agent ranks candidates by FIT -> AUDITABILITY -> TRUST -> MAINTENANCE,
# where auditability weights: few deps, small unpacked size, no lifecycle
# scripts, no native/prebuilt deps, plain readable JS. Simple + easy to audit
# beats feature-rich + opaque when fit is comparable.
#
# Usage: pre-screen.sh <spec> [<spec> ...]
set -uo pipefail

[ $# -ge 1 ] || { echo "usage: pre-screen.sh <spec> [<spec> ...]" >&2; exit 2; }

printf "%-42s %5s %8s %-18s %-12s %-16s %-4s\n" \
  "package" "deps" "sizeKB" "lifecycle" "published" "maintainers" "prov"
for SPEC in "$@"; do
  M="$(npm view "$SPEC" --json 2>/dev/null)" || { echo "$SPEC: not on npm registry (check GitHub repo directly)" >&2; continue; }
  M1="$(echo "$M" | jq -c 'if type=="array" then .[-1] else . end' 2>/dev/null)"
  [ -n "$M1" ] || { echo "$SPEC: unparseable registry metadata" >&2; continue; }
  NAME="$(echo "$M1" | jq -r '.name // empty' 2>/dev/null)"
  [ -n "$NAME" ] || continue
  DEPS="$(echo "$M1" | jq -r '((.dependencies // {}) | length)' 2>/dev/null)"
  SIZE="$(echo "$M1" | jq -r '((.dist.unpackedSize // 0) / 1024 | floor)' 2>/dev/null)"
  SCRIPTS="$(echo "$M1" | jq -r '[.scripts.preinstall // empty, .scripts.install // empty, .scripts.postinstall // empty, .scripts.prepare // empty] | map(select(length>0)) | join(",")' 2>/dev/null)"
  [ -n "$SCRIPTS" ] && [ "$SCRIPTS" != "null" ] || SCRIPTS="(none)"
  PUB="$(echo "$M1" | jq -r '(.time.modified // "") | .[0:10]' 2>/dev/null)"
  MAINT="$(echo "$M1" | jq -r '([.maintainers[]? | if type=="object" then .name else . end] | join(",")) | .[0:15]' 2>/dev/null)"
  PROV="$(echo "$M1" | jq -r 'if ((.dist.attestations // {}) | length) > 0 then "yes" else "no" end' 2>/dev/null)"
  printf "%-42s %5s %8s %-18s %-12s %-16s %-4s\n" "$NAME" "${DEPS:-?}" "${SIZE:-?}" "${SCRIPTS:0:17}" "${PUB:-?}" "${MAINT:-?}" "${PROV:-?}"
done
echo
echo "ranking: FIT (does it do X) > AUDITABILITY (fewer deps, smaller, no"
echo "scripts, no native, readable) > TRUST (official > org > individual,"
echo "provenance) > MAINTENANCE (recent, active, licensed)."
