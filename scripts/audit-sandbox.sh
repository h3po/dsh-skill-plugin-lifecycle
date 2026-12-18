#!/usr/bin/env bash
# audit-sandbox.sh — Phase 3 dynamic analysis. Everything the candidate does
# runs INSIDE a bwrap sandbox: no home, no ~/.dsh, no credentials, and
# (for script execution) no network. The real environment is never touched.
# A Node preload hook (audit-hooks.cjs) logs/blocks network, child-process and
# sensitive-fs attempts so silent malware still leaves evidence.
#
# Usage: audit-sandbox.sh <quarantine-dir> <scratch-dir> [--deep]
#   --deep  also import-probe every JS module in the whole dependency tree
#           (capped at 400); default probes only the candidate's own files.
#
# Stages:
#   3.1 tree materialization (network allowed, scripts DISABLED)
#   3.2 lifecycle scripts of the WHOLE tree (no network, fake home, hooks)
#   3.3 import probe of candidate modules (no network, Node --permission)
#   3.4 boot probe of the candidate's patch (no network) — only for bundles
#
# All output lands in <scratch>/audit-logs/. Exit: 0 clean, 2 findings.
set -uo pipefail

Q="${1:-}"; SCRATCH="${2:-}"; DEEP="${3:-}"
[ -n "$Q" ] && [ -n "$SCRATCH" ] || { echo "usage: audit-sandbox.sh <quarantine-dir> <scratch-dir> [--deep]" >&2; exit 3; }
[ -d "$Q" ] || { echo "error: quarantine not found: $Q" >&2; exit 3; }

NODE="$(command -v node || echo /usr/bin/node)"
NPM="$(command -v npm || echo /usr/bin/npm)"
BWRAP="$(command -v bwrap || true)"
[ -x "$BWRAP" ] || { echo "error: bwrap not found — Phase 3 sandbox unavailable; BLOCK install until fixed" >&2; exit 3; }

# Resolve the dsh runtime (for the boot probe's dsh-app-boot). Candidate paths
# are derived from $HOME (portable) — never a hardcoded absolute /home/<user>.
DSHRUNTIME="${DSH_RUNTIME:-}"
if [ -z "$DSHRUNTIME" ]; then
  for cand in "$HOME/.npm/_npx/"*/node_modules/@deepseek-ai/dsh-app-boot/lib/index.js \
              "$HOME/.dsh/profiles/node_modules/@deepseek-ai/dsh-app-boot/lib/index.js"; do
    if [ -f "$cand" ]; then DSHRUNTIME="$(cd "$(dirname "$cand")/../../../.." && pwd)"; break; fi
  done
fi
[ -f "$DSHRUNTIME/node_modules/@deepseek-ai/dsh-app-boot/lib/index.js" ] \
  || { echo "error: dsh-app-boot not found (set DSH_RUNTIME)" >&2; exit 3; }

# Node permission model flag
PERM_FLAG="--permission"
"$NODE" "$PERM_FLAG" -e "" 2>/dev/null || PERM_FLAG="--experimental-permission"
echo "node: $NODE ($("$NODE" --version))  perm flag: $PERM_FLAG"
echo "bwrap: $BWRAP"
echo "dsh runtime: $DSHRUNTIME"

mkdir -p "$SCRATCH" || { echo "error: cannot create scratch" >&2; exit 3; }
SCRATCH="$(cd "$SCRATCH" && pwd)"
mkdir -p "$SCRATCH/profile" "$SCRATCH/audit-logs" "$SCRATCH/.npm-cache" "$SCRATCH/candidate"
LOG="$SCRATCH/audit-logs"

# observation hook (copied into scratch so it exists inside the sandbox)
cp "$(dirname "$0")/audit-hooks.cjs" "$SCRATCH/audit-hooks.cjs"

# Candidate source: tarball or src dir
CAND_TGZ="$(ls "$Q"/*.tgz 2>/dev/null | head -1 || true)"
if [ -n "$CAND_TGZ" ]; then
  tar -xzf "$CAND_TGZ" -C "$SCRATCH/candidate" 2>/dev/null
  CAND_DIR="$(find "$SCRATCH/candidate" -maxdepth 2 -name package.json -printf '%h\n' | head -1)"
else
  CAND_SRC=""
  for s in "$Q/src/repo" "$Q/src" "$Q"; do
    if [ -f "$s/package.json" ]; then CAND_SRC="$s"; break; fi
  done
  if [ -z "$CAND_SRC" ]; then
    CAND_SRC="$(find "$Q/src" -maxdepth 3 -name package.json -printf '%h\n' 2>/dev/null | head -1 || true)"
  fi
  [ -n "$CAND_SRC" ] || { echo "error: no candidate package found in quarantine" >&2; exit 3; }
  mkdir -p "$SCRATCH/candidate/src"
  cp -r "$CAND_SRC/." "$SCRATCH/candidate/src/"
  CAND_DIR="$SCRATCH/candidate/src"
fi
[ -d "$CAND_DIR" ] || { echo "error: candidate dir not found" >&2; exit 3; }
echo "candidate: $CAND_DIR"

CAND_PKG="$(cat "$CAND_DIR/package.json")"
CAND_NAME="$(echo "$CAND_PKG" | jq -r '.name // "unknown"')"
# dsh.bundle.patch may be a string or an array of layers; probe the first layer here,
# additional layers get a follow-up boot-probe run by the auditor.
CAND_PATCH="$(echo "$CAND_PKG" | jq -r '(.dsh.bundle.patch // "") | if type=="array" then .[0] else . end')"
IS_BUNDLE=0
[ -n "$CAND_PATCH" ] && [ -f "$CAND_DIR/$CAND_PATCH" ] && IS_BUNDLE=1
echo "is-bundle: $IS_BUNDLE  patch: ${CAND_PATCH:-none}"

bwrap_run() {
  local NET="$1"; shift
  local HOOKS="$1"; shift
  local args=(--unshare-all --die-with-parent
    --ro-bind /usr /usr --ro-bind /lib /lib --ro-bind /lib64 /lib64
    --ro-bind /bin /bin --ro-bind /sbin /sbin --ro-bind /etc /etc
    --tmpfs /tmp --tmpfs /run --tmpfs /var
    --ro-bind "$DSHRUNTIME" /dsh-runtime
    --bind "$SCRATCH" /scratch
    --setenv HOME /tmp/fakehome --setenv DSH_HOME /tmp/fakedsh
    --setenv PATH /usr/bin:/bin
    --setenv npm_config_cache /scratch/.npm-cache
    --chdir /scratch)
  if [ "$HOOKS" = "hooks" ]; then
    args+=(--setenv NODE_OPTIONS "--require /scratch/audit-hooks.cjs"
           --setenv AUDIT_HOOK_CHILD "${AUDIT_HOOK_CHILD:-log}"
           --setenv AUDIT_HOOK_NET "${AUDIT_HOOK_NET:-block}")
  fi
  if [ "$NET" = "net" ]; then
    args+=(--share-net)
    # On systemd-resolved hosts /etc/resolv.conf is a symlink into /run, which
    # this cage tmpfs-es — DNS then fails with EAI_AGAIN and 3.1 cannot
    # download. bwrap refuses to mount over a symlink destination, so instead
    # bind the real file onto its own resolved path under the cage's /run,
    # letting the existing symlink resolve normally.
    if [ -L /etc/resolv.conf ]; then
      RESOLV_TARGET="$(readlink -f /etc/resolv.conf)"
      case "$RESOLV_TARGET" in
        /run/*|/tmp/*)
          [ -r "$RESOLV_TARGET" ] && args+=(--ro-bind "$RESOLV_TARGET" "$RESOLV_TARGET")
          ;;
      esac
    fi
  fi
  "$BWRAP" "${args[@]}" "$@"
}

echo ""
echo "===== 3.1 tree materialization (network for download, scripts disabled) ====="
# Install the candidate AND the dsh runtime pieces (dsh-app-boot + loader) into
# the probe profile so bare plugin names resolve from the profile's node_modules
# exactly like in a real deployment. Scripts stay disabled here. Budget: 15 min.
BOOT_VER="$(jq -r '.version' "$DSHRUNTIME/node_modules/@deepseek-ai/dsh-app-boot/package.json" 2>/dev/null || echo latest)"
T31=$SECONDS
# candidate dir inside the sandbox (/scratch maps to $SCRATCH); registry
# tarballs extract to candidate/package, git/local sources to candidate/src
SANDBOX_CAND="${CAND_DIR#"$SCRATCH"}"
bwrap_run net none sh -c 'mkdir -p /tmp/fakehome /tmp/fakedsh /scratch/.npm-cache && cd /scratch && \
  timeout 900 npm install /scratch'"${SANDBOX_CAND}"' @deepseek-ai/dsh-app-boot@'"$BOOT_VER"' --prefix /scratch/profile --ignore-scripts \
    --no-audit --no-fund --loglevel=http --fetch-timeout=120000 --cache /scratch/.npm-cache \
  > /scratch/audit-logs/3.1-install.log 2>&1; echo install-exit:$? >> /scratch/audit-logs/3.1-install.log'
echo "install exit: $(tail -1 "$LOG/3.1-install.log" 2>/dev/null || echo '?') (elapsed $((SECONDS-T31))s)"
grep -E "install-exit" "$LOG/3.1-install.log" | grep -q ":124" && echo "TIMEOUT: 3.1 exceeded 15 min budget — tree materialization incomplete (YELLOW at best)"
grep -E "http (fetch|GET|POST)|registry" "$LOG/3.1-install.log" | head -10 > "$LOG/3.1-registry-requests.txt" || true
echo "registry requests recorded: $(wc -l < "$LOG/3.1-registry-requests.txt" 2>/dev/null || echo 0)"
tail -3 "$LOG/3.1-install.log" || true

echo ""
echo "===== 3.2 lifecycle scripts of the whole tree (NO network, fake home, hooks) ====="
echo "budget: 20 min for the whole-tree script run (node-gyp builds can be slow)"
find "$SCRATCH" -xdev -printf '%P\n' 2>/dev/null | sort > "$LOG/3.2-before.txt"
# --dangerously-allow-all-scripts: run EVERY package's install scripts, in the cage
T32=$SECONDS
AUDIT_HOOK_CHILD=log bwrap_run none hooks sh -c 'mkdir -p /tmp/fakehome /tmp/fakedsh && cd /scratch/profile && \
  timeout 1200 npm rebuild --dangerously-allow-all-scripts --foreground-scripts --no-audit --no-fund --cache /scratch/.npm-cache \
  > /scratch/audit-logs/3.2-rebuild.log 2>&1; echo rebuild-exit:$? >> /scratch/audit-logs/3.2-rebuild.log'
echo "rebuild exit: $(tail -1 "$LOG/3.2-rebuild.log" 2>/dev/null || echo '?') (elapsed $((SECONDS-T32))s)"
grep -q "rebuild-exit:124" "$LOG/3.2-rebuild.log" && echo "TIMEOUT: 3.2 exceeded 20 min — some packages' scripts NOT dynamically verified (YELLOW at best)"
# explicit preinstall/prepare of the candidate (npm rebuild does not run them)
HAS_PRE="$(echo "$CAND_PKG" | jq -r '.scripts.preinstall // ""')"
HAS_PREP="$(echo "$CAND_PKG" | jq -r '.scripts.prepare // ""')"
CMDS=""
[ -n "$HAS_PRE" ] && CMDS="${CMDS} timeout 300 npm run preinstall --silent;"
[ -n "$HAS_PREP" ] && CMDS="${CMDS} timeout 300 npm run prepare --silent;"
if [ -n "$CMDS" ]; then
  AUDIT_HOOK_CHILD=log bwrap_run none hooks sh -c "mkdir -p /tmp/fakehome /tmp/fakedsh && cd /scratch/profile/node_modules/${CAND_NAME} && { ${CMDS} } >> /scratch/audit-logs/3.2-candidate-scripts.log 2>&1; echo candidate-scripts-exit:\$? >> /scratch/audit-logs/3.2-candidate-scripts.log"
fi
find "$SCRATCH" -xdev -printf '%P\n' 2>/dev/null | sort > "$LOG/3.2-after.txt"
diff "$LOG/3.2-before.txt" "$LOG/3.2-after.txt" > "$LOG/3.2-file-writes.txt" || true
echo "--- file writes observed during script run (writes outside scratch are blocked by bwrap) ---"
head -40 "$LOG/3.2-file-writes.txt"
echo "--- hook observations (network / child-process / fs attempts): ---"
grep -v "audit-hooks loaded" "$LOG/hooks.log" 2>/dev/null | head -30 || echo "(none)"
echo "--- lifecycle script output highlights (first 25 lines) ---"
grep -vE "^npm (verbose|info|warn|timing)" "$LOG/3.2-rebuild.log" 2>/dev/null | head -25 || true

echo ""
echo "===== 3.3 import probe (NO network, Node permission model, hooks) ====="
IMPORT_PROBE() {
  local file="$1"
  AUDIT_HOOK_CHILD=block bwrap_run none hooks sh -c 'cd /scratch && '"$NODE"' '"$PERM_FLAG"' \
    --allow-fs-read=/scratch --allow-fs-read=/dsh-runtime \
    --allow-fs-write=/scratch/audit-logs \
    --allow-addons \
    --input-type=module -e "await import(\"'"$file"'\"); console.log(\"import-ok\")"' \
    2>&1
}
: > "$LOG/3.3-import.log"
T33=$SECONDS
find "$CAND_DIR" -type f \( -name "*.js" -o -name "*.mjs" -o -name "*.cjs" \) | while read -r f; do
  [ $((SECONDS-T33)) -gt 600 ] && { echo "TIMEOUT: 3.3 candidate import probe exceeded 10 min — stopping (partial coverage)" >> "$LOG/3.3-import.log"; break; }
  REL="${f#"$SCRATCH"}"
  OUT="$(IMPORT_PROBE "file:///scratch$REL" 2>&1)"
  RC=$?
  echo "[$RC] $REL" >> "$LOG/3.3-import.log"
  if [ $RC -ne 0 ] && ! echo "$OUT" | grep -q "ERR_MODULE_NOT_FOUND\|Cannot find\|is not exported"; then
    echo "--- $REL (import failed rc=$RC):" >> "$LOG/3.3-import.log"
    echo "$OUT" | head -6 >> "$LOG/3.3-import.log"
  fi
done
echo "candidate import probe log: $LOG/3.3-import.log ($(wc -l < "$LOG/3.3-import.log") lines, elapsed $((SECONDS-T33))s)"
echo "--- hook observations during import probe: ---"
grep -E "network-|child-process|fs-write" "$LOG/hooks.log" 2>/dev/null | tail -10 || echo "(none)"

if [ "$DEEP" = "--deep" ]; then
  echo "deep import probe (whole tree, capped at 400 files, 20 min budget)..."
  : > "$LOG/3.3-deep-import.log"
  T33D=$SECONDS
  find "$SCRATCH/profile/node_modules" -maxdepth 4 -type f \( -name "*.js" -o -name "*.mjs" -o -name "*.cjs" \) \
    ! -path "*/.bin/*" 2>/dev/null | head -400 | while read -r f; do
    [ $((SECONDS-T33D)) -gt 1200 ] && { echo "TIMEOUT: deep import probe exceeded 20 min — stopping" >> "$LOG/3.3-deep-import.log"; break; }
    REL="${f#"$SCRATCH"}"
    OUT="$(IMPORT_PROBE "file:///scratch$REL" 2>&1)"
    RC=$?
    echo "[$RC] $REL" >> "$LOG/3.3-deep-import.log"
  done
  echo "deep import log: $LOG/3.3-deep-import.log (elapsed $((SECONDS-T33D))s)"
fi

echo ""
echo "===== 3.4 boot probe (NO network, fake home, hooks) — only for bundles ====="
if [ "$IS_BUNDLE" = "1" ]; then
  cp "$(dirname "$0")/audit-boot-probe.mjs" "$SCRATCH/audit-boot-probe.mjs"
  # candidate dir inside the sandbox (/scratch maps to $SCRATCH)
  SANDBOX_CAND="${CAND_DIR#"$SCRATCH"}"
  bwrap --unshare-all --die-with-parent \
    --ro-bind /usr /usr --ro-bind /lib /lib --ro-bind /lib64 /lib64 \
    --ro-bind /bin /bin --ro-bind /sbin /sbin --ro-bind /etc /etc \
    --tmpfs /tmp --tmpfs /run --tmpfs /var \
    --ro-bind "$DSHRUNTIME" /dsh-runtime \
    --bind "$SCRATCH" /scratch \
    --setenv HOME /tmp/fakehome --setenv DSH_HOME /tmp/fakedsh \
    --setenv PATH /usr/bin:/bin \
    --setenv NODE_OPTIONS "--require /scratch/audit-hooks.cjs" \
    --setenv AUDIT_HOOK_CHILD block --setenv AUDIT_HOOK_NET block \
    --setenv CANDIDATE_PATCH "/scratch${SANDBOX_CAND}/${CAND_PATCH}" \
    --setenv PROFILE_DIR /scratch/profile \
    --setenv DSH_BOOT_LIB /scratch/profile/node_modules/@deepseek-ai/dsh-app-boot/lib/index.js \
    --setenv BOOT_TIMEOUT_MS 90000 \
    --setenv PROBE_DEBUG 1 \
    --chdir /scratch \
    sh -c 'mkdir -p /tmp/fakehome /tmp/fakedsh && '"$NODE"' '"$PERM_FLAG"' \
      --allow-fs-read=/scratch --allow-fs-read=/dsh-runtime \
      --allow-fs-write=/scratch \
      --allow-addons \
      /scratch/audit-boot-probe.mjs' \
    > "$LOG/3.4-boot.log" 2>&1
  echo "boot probe exit: $?"
  head -60 "$LOG/3.4-boot.log" || true
  echo "--- hook observations during boot probe: ---"
  grep -E "network-|child-process|fs-write" "$LOG/hooks.log" 2>/dev/null | tail -10 || echo "(none)"
else
  echo "(candidate is not a dsh bundle — boot probe skipped; static review + import probe apply)"
fi

echo ""
echo "===== Phase 4 input: dependency tree enumeration ====="
find -L "$SCRATCH/profile/node_modules" -maxdepth 6 -name package.json ! -path "*/.bin/*" 2>/dev/null \
  | while read -r pj; do
      dir="$(dirname "$pj")"
      name="$(jq -r '.name // ""' "$pj" 2>/dev/null)"
      ver="$(jq -r '.version // ""' "$pj" 2>/dev/null)"
      scr="$(jq -r '[.scripts // {} | to_entries[] | select(.key=="preinstall" or .key=="install" or .key=="postinstall" or .key=="prepare")] | length' "$pj" 2>/dev/null)"
      [ -n "$name" ] && echo "$name@$ver scripts=$scr"
    done > "$LOG/tree-packages.txt" 2>/dev/null || true
bwrap_run net none sh -c 'cd /scratch/profile && npm ls --all --json --no-audit --no-fund > /scratch/audit-logs/tree.json 2>/dev/null; true' >/dev/null 2>&1 || true
echo "packages in tree: $(wc -l < "$LOG/tree-packages.txt" 2>/dev/null || echo 0)"
echo "packages with lifecycle scripts: $(grep -c "scripts=[1-9]" "$LOG/tree-packages.txt" 2>/dev/null || echo 0)"
head -30 "$LOG/tree-packages.txt" 2>/dev/null || true

TOTAL_ELAPSED=$SECONDS
echo ""
echo "sandbox analysis complete. total elapsed: ${TOTAL_ELAPSED}s. logs in $LOG"
BUDGET_VIOLATED=0
grep -l "TIMEOUT:" "$LOG"/3.*.log >/dev/null 2>&1 && BUDGET_VIOLATED=1
[ "$BUDGET_VIOLATED" = "1" ] && echo "TIME-BUDGET: one or more phases hit their timeout — audit is PARTIAL; verdict capped at YELLOW, never GREEN"
CRIT=0
if [ -s "$LOG/hooks.log" ] && grep -qE "network-|child-process" "$LOG/hooks.log"; then CRIT=1; fi
[ "$CRIT" = "1" ] && { echo "FINDINGS: network/process activity observed — see $LOG/hooks.log"; exit 2; }
[ "$BUDGET_VIOLATED" = "1" ] && exit 2
exit 0
