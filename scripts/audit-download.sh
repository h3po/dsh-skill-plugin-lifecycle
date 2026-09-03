#!/usr/bin/env bash
# audit-download.sh — Phase 0/1 of the plugin audit: resolve a plugin spec to
# an EXACT version/commit and quarantine the package WITHOUT installing it.
#
# Usage: audit-download.sh <spec> --out <quarantine-dir> [--profile <name>]
#   <spec>  npm registry name[@version], git URL/ref, tarball URL, or local path.
#   --out   directory to quarantine into (created if missing).
#   --profile  (optional) target dsh profile, recorded in the manifest.
#
# Outputs: <out>/manifest.json (resolved metadata), <out>/<pkg>-<ver>.tgz
# (registry sources) or <out>/src (git/local sources). Verifies integrity for
# registry downloads. Exit codes: 0 ok, 1 resolution/integrity failure.
set -euo pipefail

SPEC="${1:-}"
OUT=""
PROFILE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    --profile) PROFILE="$2"; shift 2 ;;
    *) SPEC="$1"; shift ;;
  esac
done
[ -n "$SPEC" ] || { echo "usage: audit-download.sh <spec> --out <dir> [--profile <name>]" >&2; exit 1; }
[ -n "$OUT" ] || { echo "error: --out <dir> required" >&2; exit 1; }

mkdir -p "$OUT"
QUARANTINE="$(cd "$OUT" && pwd)"
echo "== plugin-audit: quarantine download =="
echo "spec: $SPEC"
echo "quarantine: $QUARANTINE"

# --- local path -------------------------------------------------------------
if [ -d "$SPEC" ] || [ -f "$SPEC" ]; then
  SRC="$(cd "$(dirname "$SPEC")" && pwd)/$(basename "$SPEC")"
  mkdir -p "$QUARANTINE/src"
  cp -r "$SRC" "$QUARANTINE/src/"
  NAME="$(basename "$SPEC")"
  jq -n --arg n "$NAME" --arg s "$SRC" --arg p "${PROFILE:-}" \
    '{ source: "local-path", name: $n, path: $s, profile: $p, resolved: "local" }' > "$QUARANTINE/manifest.json"
  echo "local path copied -> $QUARANTINE/src/"
  echo "RESOLVED: local-path $SRC"
  exit 0
fi

# --- git source -------------------------------------------------------------
if [[ "$SPEC" =~ ^(git\+|git@|github:|gitlab:|ssh://|https?://[^/]+/.*\.git|https?://[^/]+/.*\.git#.*) ]] \
   || [[ "$SPEC" == *"#"* ]] || [[ "$SPEC" == *.git* ]]; then
  # Normalize: strip git+ prefix; separate ref after #
  RAW="${SPEC#git+}"
  REF="HEAD"
  if [[ "$RAW" == *"#"* ]]; then REF="${RAW##*#}"; RAW="${RAW%%#*}"; fi
  echo "git source: $RAW ref: $REF"
  # Resolve the exact commit without cloning yet
  LSREMOTE="$(git ls-remote "$RAW" 2>/dev/null | grep -E "refs/(heads|tags)/${REF}(\^\{\})?$" | head -1 || true)"
  if [ -z "$LSREMOTE" ]; then
    # fallback: fetch the default branch tip
    LSREMOTE="$(git ls-remote "$RAW" 2>/dev/null | grep -E "HEAD" | head -1 || true)"
  fi
  [ -n "$LSREMOTE" ] || { echo "error: cannot resolve ref '$REF' for $RAW" >&2; exit 1; }
  COMMIT="$(echo "$LSREMOTE" | awk '{print $1}')"
  echo "pinned commit: $COMMIT"
  mkdir -p "$QUARANTINE/src"
  git clone --quiet --no-checkout "$RAW" "$QUARANTINE/src/repo" 2>/dev/null || { echo "error: clone failed" >&2; exit 1; }
  (cd "$QUARANTINE/src/repo" && git checkout --quiet "$COMMIT" 2>/dev/null || git checkout --quiet "${REF#refs/heads/}" 2>/dev/null || true)
  # Keep the .git so the exact commit stays auditable
  jq -n --arg n "$RAW" --arg c "$COMMIT" --arg r "$REF" --arg p "${PROFILE:-}" \
    '{ source: "git", url: $n, ref: $r, commit: $c, profile: $p, resolved: $c }' > "$QUARANTINE/manifest.json"
  echo "git checkout at $COMMIT -> $QUARANTINE/src/repo"
  echo "RESOLVED: $COMMIT"
  exit 0
fi

# --- registry source (default) ----------------------------------------------
echo "registry source: $SPEC"
META="$(npm view "$SPEC" --json 2>/dev/null)" || { echo "error: npm view failed for '$SPEC'" >&2; exit 1; }
echo "$META" > "$QUARANTINE/npm-view.json"
# npm view can return an array (packument-shaped) — normalize to one object
META="$(echo "$META" | jq -c 'if type=="array" then .[-1] else . end')"
NAME="$(echo "$META" | jq -r '.name')"
VERSION="$(echo "$META" | jq -r '.version')"
TARBALL="$(echo "$META" | jq -r '.dist.tarball')"
INTEGRITY="$(echo "$META" | jq -r '.dist.integrity // ""')"
SHASUM="$(echo "$META" | jq -r '.dist.shasum // ""')"
[ "$NAME" != "null" ] && [ -n "$NAME" ] || { echo "error: no package name resolved" >&2; exit 1; }
[ "$VERSION" != "null" ] && [ -n "$VERSION" ] || { echo "error: no version resolved (pin an exact version)" >&2; exit 1; }
echo "resolved: $NAME@$VERSION"
echo "tarball: $TARBALL"

# npm pack names the tarball <name>-<version>.tgz with scope flattened
# (@scope/name -> scope-name); reuse that exact name so no rename is needed.
TGZ_NAME="$(echo "$NAME" | sed 's/^@//; s|/|-|')-${VERSION}.tgz"
TGZ="$QUARANTINE/$TGZ_NAME"
npm pack "$NAME@$VERSION" --pack-destination "$QUARANTINE" --silent 2>/dev/null
[ -f "$TGZ" ] || { echo "error: npm pack produced no expected tarball ($TGZ_NAME)" >&2; exit 1; }

# --- integrity verification -------------------------------------------------
echo "verifying integrity..."
OK=1
if [ -n "$INTEGRITY" ]; then
  # integrity is "sha512-<base64>"
  ALGO="${INTEGRITY%%-*}"
  EXPECT="${INTEGRITY#*-}"
  GOT="$(openssl dgst -"${ALGO}" -binary "$TGZ" | base64 -w0)"
  if [ "$GOT" = "$EXPECT" ]; then echo "integrity OK ($ALGO)"; else
    echo "INTEGRITY MISMATCH: expected $EXPECT got $GOT" >&2; OK=0
  fi
elif [ -n "$SHASUM" ]; then
  GOT="$(sha1sum "$TGZ" | awk '{print $1}')"
  if [ "$GOT" = "$SHASUM" ]; then echo "shasum OK (sha1)"; else
    echo "SHASUM MISMATCH: expected $SHASUM got $GOT" >&2; OK=0
  fi
else
  echo "warning: no integrity metadata from registry to verify against" >&2
fi
[ "$OK" = "1" ] || { echo "BLOCK: integrity verification failed" >&2; exit 1; }

jq -n --arg n "$NAME" --arg v "$VERSION" --arg t "$TARBALL" --arg i "$INTEGRITY" \
   --arg p "${PROFILE:-}" --arg tgz "$TGZ" \
  '{ source: "registry", name: $n, version: $v, tarball: $t, integrity: $i, profile: $p, resolved: ($n + "@" + $v), tgz: $tgz }' \
  > "$QUARANTINE/manifest.json"
echo "RESOLVED: $NAME@$VERSION"
echo "tarball: $TGZ"
exit 0
