# Audit Report Template — plugin-audit

Fill every section. End with the plain-language summary. File the completed
report in `~/.dsh/audit/reports/<pkg>@<version>-<date>.md` and append one
line to `~/.dsh/audit/log.md`.

---

# Plugin Audit Report: `<pkg>@<version>`

- Date / auditor / audit id:
- Requested spec: → resolved: (exact version/commit, tarball sha)
- Target profile(s): 
- Source: registry / git (commit) / tarball URL / local path

## 1. What this plugin is (declared purpose, read from README/manifest)

## 2. Execution surface (what would run if installed)

| Vector | Present? | Detail |
|---|---|---|
| Lifecycle scripts (this package) | | |
| Lifecycle scripts (transitive deps) | | |
| Patch `!!js` expressions | | |
| Patch inserts (id/name/config) | | |
| Patch overrides/disables | | |
| Server-side JS modules | | |
| Client/browser JS (`dsh.client`, routes) | | |
| Prompt/instruction contributions | | |
| Persistence/config writes (profile, rc, npmrc) | | |

## 2a. Complexity & budget

- Complexity class (SIMPLE / MODERATE / COMPLEX / ABORT) and why:
- Elapsed per phase / total (vs budgets):
- Any timeouts or aborted sub-steps (list exactly what was NOT verified):
- If not fully verified → verdict must be YELLOW (COMPLEX) or INCONCLUSIVE:

## 3. Static review

### 3.1 Scripts — every one, quoted and explained
### 3.2 Patch — every row, and the composition diff against the profile
### 3.3 Source review — files read (all of them), notable findings

## 4. Dependency tree

- Size of tree (packages), top 20 deps:
- Packages with lifecycle scripts (full list):
- Known vulnerabilities (npm audit / osv-scanner results):
- Typosquat/deprecated/license/registry checks:

## 5. Sandbox observations (Phase 3)

- 3.1 install log summary / registry endpoints contacted:
- 3.2 lifecycle-script run: file writes observed, network attempts (blocked), process output:
- 3.3 import probe: side effects observed per module:
- 3.4 boot probe: settled/failed, errors, network attempts:

## 6. Findings

| # | Severity (RED/YELLOW) | Vector | Evidence | Verdict-rule ref |
|---|---|---|---|---|

## 7. Verdict

**GREEN / YELLOW / RED** (see references/verdict-rules.md)

## 8. Plain-language summary (what this means for you)

- In one paragraph, no jargon: what the plugin does, what we found (if
  anything), what executed and where (sandbox only), and what happens next.

## 9. Decision

- User approval: YES / NO (recorded in ~/.dsh/audit/log.md)
- Installed: `dsh plugin --profile <name> add <pkg>@<exact>` — date, result:
- Post-install verification: config-dump diff clean / lockfile scope / no
  extra bundles:
