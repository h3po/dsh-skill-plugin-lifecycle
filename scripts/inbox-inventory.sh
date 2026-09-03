#!/usr/bin/env bash
# inbox-inventory.sh — the "ships with dsh" set. Lists every @deepseek-ai/dsh-*
# package installed for the profile and marks it ACTIVE (referenced by the
# composed tree: enabled bundle patches + the user's cordis.patch.yml),
# CONFIG-DISABLED (referenced but off by row config), or DORMANT (installed but
# not enabled). When a user asks for a feature, check this FIRST — enabling an
# in-box feature is lighter and safer than installing a third-party equivalent.
#
# Usage: inbox-inventory.sh [query] [--profile <name>] [--refresh-active]
#   query  case-insensitive filter over name + description (default: all)
# Output: <name>@<version>  ACTIVE|CONFIG-DISABLED|DORMANT  <description>
#
# Layout note: the profile's package tree is a pnpm workspace. The full in-box
# @deepseek-ai set is hoisted to ~/.dsh/profiles/node_modules/@deepseek-ai,
# while profile-pinned bundles (e.g. dsh-notification, @hytime/*) land in the
# profile-local ~/.dsh/profiles/<name>/node_modules. This script unions both.
set -uo pipefail

Q=""
PROFILE="web"
REFRESH=""
ARGS=("$@")
i=0
while [ $i -lt $# ]; do
  case "${ARGS[$i]}" in
    --profile) PROFILE="${ARGS[$((i + 1))]:-}"; i=$((i + 2));;
    --refresh-active) REFRESH=1; i=$((i + 1));;
    *) [ -z "$Q" ] && Q="${ARGS[$i]}"; i=$((i + 1));;
  esac
done
PROFILE_DIR="$HOME/.dsh/profiles/$PROFILE"
[ -f "$PROFILE_DIR/package.json" ] || { echo "error: profile not found: $PROFILE_DIR" >&2; exit 2; }

# node_modules roots that carry the in-box set (hoisted full set first, then
# profile-local additions; both are merged, deduped by package name).
HOISTED="$HOME/.dsh/profiles/node_modules"
NM_DIRS=("$HOISTED/@deepseek-ai" "$PROFILE_DIR/node_modules/@deepseek-ai")
HAVE_NM=0
for d in "${NM_DIRS[@]}"; do [ -d "$d" ] && HAVE_NM=1; done
[ "$HAVE_NM" = "1" ] || { echo "error: no @deepseek-ai node_modules found" >&2; exit 2; }

# --- compute the ACTIVE set: every name: referenced by enabled bundles + user patch
ACTIVE="$HOME/.dsh/audit/research/active-names-${PROFILE}.txt"
if [ -n "$REFRESH" ] || [ ! -s "$ACTIVE" ]; then
  : > "$ACTIVE"
  for b in $(jq -r '.dsh.profile.bundles[]?' "$PROFILE_DIR/package.json" 2>/dev/null); do
    BD=""
    # bundles may be profile-local (dsh-notification, @hytime/*) or hoisted
    # (@deepseek-ai/dsh-base, ...); check both roots.
    for d in "$PROFILE_DIR/node_modules/$b" "$HOISTED/$b"; do [ -d "$d" ] && BD="$d" && break; done
    [ -n "$BD" ] || { echo "warn: enabled bundle not found in tree: $b" >&2; continue; }
    PATCH="$(jq -r '.dsh.bundle.patch // "cordis.patch.yml"' "$BD/package.json" 2>/dev/null)"
    [ -f "$BD/$PATCH" ] && grep -oE "name: [^#]+" "$BD/$PATCH" | sed 's/^name:[[:space:]]*//; s/[[:space:]]*$//; s/^["'"'"']//; s/["'"'"']$//' >> "$ACTIVE"
  done
  # user patch layer
  [ -f "$PROFILE_DIR/cordis.patch.yml" ] && grep -oE "name: [^#]+" "$PROFILE_DIR/cordis.patch.yml" | sed 's/^name:[[:space:]]*//; s/[[:space:]]*$//; s/^["'"'"']//; s/["'"'"']$//' >> "$ACTIVE"
  sort -u -o "$ACTIVE" "$ACTIVE"
fi

# third state: referenced in the tree but feature-disabled by row config
# (e.g. session-query-sqlite with openAt: never) — check the row's config
CDIS="$HOME/.dsh/audit/research/config-disabled-${PROFILE}.txt"
if [ -n "$REFRESH" ] || [ ! -s "$CDIS" ]; then
  : > "$CDIS"
  for f in "$HOISTED/@deepseek-ai/dsh-base/cordis.patch.yml" "$HOISTED/@deepseek-ai/dsh-web-app/cordis.patch.yml" "$PROFILE_DIR/cordis.patch.yml"; do
    [ -f "$f" ] || continue
    awk '
      /name:/ { nm=$0; sub(/^.*name:[[:space:]]*/, "", nm); gsub(/["'"'"']/, "", nm); next }
      /openAt: never|disabled: (true|1)|enabled: false|enable: false/ { if (nm != "") print nm }
    ' "$f" >> "$CDIS"
  done
  sort -u -o "$CDIS" "$CDIS"
fi

# --- inventory: union of both @deepseek-ai roots, deduped by package name
OUT="$(mktemp)"
declare -A SEEN=()
for d in "${NM_DIRS[@]}"; do
  [ -d "$d" ] || continue
  for p in "$d"/*/; do
    [ -d "$p" ] || continue
    NAME="$(jq -r '.name // ""' "$p/package.json" 2>/dev/null)"
    VER="$(jq -r '.version // ""' "$p/package.json" 2>/dev/null)"
    DESC="$(jq -r '.description // ""' "$p/package.json" 2>/dev/null)"
    [ -n "$NAME" ] || continue
    [ -n "${SEEN[$NAME]:-}" ] && continue
    SEEN[$NAME]=1
    if [ -n "$Q" ] && ! echo "$NAME $DESC" | grep -qi "$Q"; then continue; fi
    if grep -qxF "$NAME" "$ACTIVE" 2>/dev/null; then
      if grep -qxF "$NAME" "$CDIS" 2>/dev/null; then STATE="CONFIG-DISABLED"; else STATE="ACTIVE"; fi
    else STATE="DORMANT"; fi
    printf "%-55s %-16s %s\n" "$NAME@$VER" "$STATE" "$DESC" >> "$OUT"
  done
done
N="$(wc -l < "$OUT")"
echo "== in-box @deepseek-ai inventory (profile: $PROFILE, $N packages) =="
sort "$OUT"
rm -f "$OUT"
echo
echo "ACTIVE = wired into the composed tree and not config-disabled;"
echo "CONFIG-DISABLED = referenced by the tree but feature off by row config"
echo "  (e.g. openAt: never) — enabling = override the row config, no install;"
echo "DORMANT = not referenced at all — enabling = add the row, no install."
