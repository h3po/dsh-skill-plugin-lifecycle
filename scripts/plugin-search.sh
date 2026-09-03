#!/usr/bin/env bash
# plugin-search.sh — SEARCH phase helper: pulls the known DeepSeek Harness
# plugin directories, normalizes their entries into a local corpus, and
# filters by the query. The agent still runs its own web_search and npm
# registry searches; this script covers the curated lists.
#
# Usage: plugin-search.sh <query> [--refresh]
#   --refresh  re-fetch the sources (default: reuse the cached corpus)
# Output: ~/.dsh/audit/research/lists/all-entries.tsv (corpus), and prints
# matching entries as: <source> | <owner/repo> | <description>
set -uo pipefail

Q="${1:-}"
[ -n "$Q" ] || { echo "usage: plugin-search.sh <query> [--refresh]" >&2; exit 2; }
REFRESH="${2:-}"
DIR="$HOME/.dsh/audit/research/lists"
mkdir -p "$DIR"
CORPUS="$DIR/all-entries.tsv"

fetch_github_list() {
  # $1 repo, $2 out file
  curl -sL --max-time 25 "https://raw.githubusercontent.com/$1/main/README.md" -o "$DIR/$2" 2>/dev/null \
    || curl -sL --max-time 25 "https://raw.githubusercontent.com/$1/master/README.md" -o "$DIR/$2" 2>/dev/null
}

if [ "$REFRESH" = "--refresh" ] || [ ! -s "$CORPUS" ]; then
  echo "refreshing plugin corpus from known directories..."
  fetch_github_list "Anil-matcha/awesome-dsh-plugin" "anil-awesome-dsh-plugin.md"
  fetch_github_list "awesome-dsh-plugin/awesome-dsh-plugin" "awesome-dsh-plugin.md"
  fetch_github_list "0xsline/awesome-deepseek-harness" "0xsline-awesome.md"
  fetch_github_list "Dominic789654/awesome-deepseek-harness" "dominic-awesome.md"
  # pages.dev directory: data is embedded in the Next.js flight payload
  curl -sL --max-time 25 "https://agentplugins-2v1.pages.dev/deepseek-harness-plugins/" -o "$DIR/pagesdev.html" 2>/dev/null
  # dshmarket.com (dsh-market): structured bilingual catalog snapshot
  curl -sL --max-time 25 "https://raw.githubusercontent.com/dsh-market/dsh-market/main/data/registry-snapshot.json" -o "$DIR/dshmarket-snapshot.json" 2>/dev/null

  : > "$CORPUS"
  # dshmarket snapshot: plugins[] with {owner, name, description:{en,zh}, npm, install}
  if [ -s "$DIR/dshmarket-snapshot.json" ]; then
    jq -r '.plugins[]? | "dshmarket\t" + (.owner + "/" + .name) + "\t" + ((.description.en // .description.zh) // "")' \
      "$DIR/dshmarket-snapshot.json" 2>/dev/null >> "$CORPUS"
  fi
  for f in anil-awesome-dsh-plugin.md awesome-dsh-plugin.md 0xsline-awesome.md dominic-awesome.md; do
    [ -s "$DIR/$f" ] || continue
    # entries: - [owner/repo](https://github.com/owner/repo) — description
    grep -oE "\- \[[^]]+\]\(https://github\.com/[^)]+\)[^#]{0,200}" "$DIR/$f" 2>/dev/null \
      | sed -E 's/^\- \[([^]]+)\]\((https:\/\/github\.com\/[^)]+)\).*/\1\t\2/' \
      | while IFS=$'\t' read -r name url; do
          desc="$(grep -F "($url)" "$DIR/$f" | head -1 | sed -E 's/^\- \[[^]]+\]\([^)]+\)[[:space:]]*[-—–]?[[:space:]]*//; s/[[:space:]]+$//')"
          [ -n "$name" ] && [ -n "$url" ] && printf "%s\t%s\t%s\n" "$f" "$name" "$desc" >> "$CORPUS"
        done
  done
  # pages.dev: best-effort extraction of package-ish tokens from the payload
  if [ -s "$DIR/pagesdev.html" ]; then
    grep -oE '"[^"]*(dsh|harness)[^"]*"' "$DIR/pagesdev.html" 2>/dev/null \
      | tr -d '"' | sort -u | head -200 \
      | while IFS= read -r tok; do printf "pagesdev\t%s\t(page payload token)\n" "$tok" >> "$CORPUS"; done
  fi
  sort -u -o "$CORPUS" "$CORPUS"
  echo "corpus: $(wc -l < "$CORPUS") entries"
fi

echo "=== matches for: $Q ==="
grep -i "$Q" "$CORPUS" | head -40 || echo "(no corpus matches — try web_search / npm search)"
echo
echo "corpus file: $CORPUS"
