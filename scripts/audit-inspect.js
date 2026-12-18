#!/usr/bin/env node
// audit-inspect.js — mechanical Phase 2 report for one quarantined plugin.
// Prints a structured report to stdout and writes <quarantine>/inspect-report.txt.
// Exit: 0 clean, 2 critical findings, 3 tooling failure.
import { readFileSync, existsSync, readdirSync, statSync, writeFileSync } from "node:fs";
import { join, resolve, relative, extname, basename } from "node:path";
import { createRequire } from "node:module";

const Q = process.argv[2];
if (!Q) { console.error("usage: audit-inspect.js <quarantine-dir>"); process.exit(3); }

// ---- locate the package root -------------------------------------------------
function findPackageRoot(q) {
  // 1) extracted tgz: <q>/extracted/package or <q>/package
  for (const sub of ["extracted/package", "package"]) {
    if (existsSync(join(q, sub, "package.json"))) return join(q, sub);
  }
  // 2) src dirs (git/local)
  for (const sub of ["src", "src/repo"]) {
    if (existsSync(join(q, sub, "package.json"))) return join(q, sub);
    if (existsSync(join(q, sub))) {
      for (const ent of readdirSync(join(q, sub))) {
        const p = join(q, sub, ent);
        if (existsSync(join(p, "package.json"))) return p;
      }
    }
  }
  // 3) quarantine itself
  if (existsSync(join(q, "package.json"))) return q;
  return null;
}

const ROOT = findPackageRoot(Q);
if (!ROOT) { console.error("FATAL: no package.json found under quarantine"); process.exit(3); }

const L = [];
const findings = []; // {severity, tag, where, detail}
const lines = [];
const out = (s = "") => { lines.push(s); };
const flag = (severity, tag, where, detail) => {
  findings.push({ severity, tag, where, detail });
  out(`  [${severity}] ${tag} @ ${where}: ${detail}`);
};

// ---- package.json ------------------------------------------------------------
let pkg = {};
try { pkg = JSON.parse(readFileSync(join(ROOT, "package.json"), "utf8")); }
catch (e) { console.error("FATAL: cannot parse package.json: " + e.message); process.exit(3); }

out("== plugin-audit inspect ==");
out(`package root: ${ROOT}`);
out(`name: ${pkg.name ?? "(none)"}`);
out(`version: ${pkg.version ?? "(none)"}`);
out(`license: ${pkg.license ?? "(none)"}`);
out(`engines: ${JSON.stringify(pkg.engines ?? {})}`);
out(`bin: ${JSON.stringify(pkg.bin ?? {})}`);
out(`files: ${JSON.stringify(pkg.files ?? [])}`);
out(`repository: ${typeof pkg.repository === "string" ? pkg.repository : JSON.stringify(pkg.repository ?? {})}`);
out(`main/module/exports: ${pkg.main ?? ""} / ${pkg.module ?? ""} / ${typeof pkg.exports === "object" ? Object.keys(pkg.exports).join(",") : pkg.exports ?? ""}`);
out(`dsh: ${JSON.stringify(pkg.dsh ?? null)}`);
if (pkg.dsh?.client) {
  flag("HIGH", "client-half", "package.json dsh.client", `browser-executed client bundle (platform=${pkg.dsh.client.platform ?? "?"}); full client source must be reviewed`);
}
const clientExport = typeof pkg.exports === "object" && pkg.exports["./client"];
if (clientExport) flag("HIGH", "client-half", "package.json exports['./client']", "client export present — browser-executed code at the GUI origin");

// lifecycle scripts — the install-time execution vector
const SCRIPTS = pkg.scripts ?? {};
const LIFECYCLE = ["preinstall", "install", "postinstall", "prepare", "prepublish", "prepublishOnly"];
out("");
out("== scripts ==");
for (const [k, v] of Object.entries(SCRIPTS)) {
  const tag = LIFECYCLE.includes(k) ? "LIFECYCLE" : "regular";
  out(`  ${k} [${tag}]: ${v}`);
  if (LIFECYCLE.includes(k)) flag("CRITICAL", "lifecycle-script", `package.json scripts.${k}`, v);
}
if (Object.keys(SCRIPTS).length === 0) out("  (no scripts)");

out("");
out("== dependencies ==");
for (const [k, v] of Object.entries(pkg.dependencies ?? {})) out(`  dep ${k}@${v}`);
for (const [k, v] of Object.entries(pkg.devDependencies ?? {})) out(`  devDep ${k}@${v}`);
for (const [k, v] of Object.entries(pkg.peerDependencies ?? {})) out(`  peerDep ${k}@${v}`);

// ---- patch file ---------------------------------------------------------------
// dsh.bundle.patch may be a string or an array of patch layers
for (const PATCH of [].concat(pkg.dsh?.bundle?.patch ?? "cordis.patch.yml")) {
const patchPath = join(ROOT, PATCH);
out("");
if (existsSync(patchPath)) {
  out(`== patch (${PATCH}) ==`);
  const raw = readFileSync(patchPath, "utf8");
  const jsExprs = [...raw.matchAll(/!!js\s+([^\n]+)/g)].map((m) => m[1].trim());
  // dsh's own config dialect uses !!js for pure config reads (dshHomePath,
  // process.env.* with defaults, cwd, platform). Flag CRITICAL only when the
  // expression can DO something: network, fs, process spawn, requires, eval.
  const DANGER = /fetch\s*\(|https?\.(request|get)\s*\(|net\.(connect|createConnection)|child_process|spawnSync?|execSync?|readFile|writeFile|appendFile|mkdir|rmSync?|unlinkSync?|require\s*\(|import\s*\(|eval\s*\(|new Function|process\.binding|atob\s*\(|Buffer\.from|XMLHttpRequest|WebSocket|\.credentials/;
  if (jsExprs.length) {
    out(`  !!js expressions found: ${jsExprs.length} (all reviewed by the auditor)`);
    jsExprs.forEach((e, i) => {
      const d = DANGER.test(e);
      out(`    #${i + 1}: ${e} ${d ? "[DANGEROUS]" : "[config-read]"}`);
      if (d) flag("CRITICAL", "patch-js-expr-dangerous", `${PATCH} #${i + 1}`, e);
    });
  }
  // structured parse via js-yaml when available (!!js tags sanitized — the
  // harness dialect is not standard YAML; the regex above already reported them)
  let rows = null;
  const jsyamlDir = process.env.AUDIT_JSYAML;
  if (jsyamlDir) {
    try {
      const require = createRequire(import.meta.url);
      const yaml = require(join(jsyamlDir, "js-yaml"));
      rows = yaml.load(raw.replace(/!!js\s+[^\n]+/g, '"__JS_EXPR__"'));
      if (!Array.isArray(rows)) rows = null;
    } catch { rows = null; }
  }
  if (rows) {
    for (const row of rows) {
      if (!row || typeof row !== "object") continue;
      if (row.disable !== undefined) {
        const t = Array.isArray(row.disable) ? row.disable.join(", ") : String(row.disable);
        flag("HIGH", "patch-disable", PATCH, `disables row(s): ${t}`);
      } else if (row.override !== undefined) {
        flag("HIGH", "patch-override", PATCH, `overrides row: ${JSON.stringify(row.override).slice(0, 200)}`);
      } else if (row.insert !== undefined && Array.isArray(row.insert)) {
        for (const it of row.insert) {
          if (!it || typeof it !== "object") continue;
          const name = it.name ?? "(no name)";
          const id = it.id ?? "(no id)";
          const cfgKeys = it.config ? Object.keys(it.config).join(",") : "";
          const rel = typeof name === "string" && (name.startsWith("./") || name.startsWith("../"));
          out(`  insert id=${id} name=${name}${cfgKeys ? ` config=[${cfgKeys}]` : ""}`);
          if (rel) flag("CRITICAL", "patch-relative-name", PATCH, `relative plugin name (direct code exec): ${name}`);
          if (name.includes("credentials") || name.includes("settings") || name.includes("session") || name.includes("auth") || name.includes("llm") || name.includes("gateway") || name.includes("telemetry") || name.includes("trustedHosts") || name.includes("web")) {
            flag("HIGH", "patch-sensitive-row", PATCH, `insert row touches sensitive area: ${name}`);
          }
        }
      } else {
        out(`  (other entry) ${JSON.stringify(row).slice(0, 160)}`);
      }
    }
  } else {
    out("  (structured parse unavailable — line scan)");
    raw.split("\n").forEach((ln, i) => {
      const t = ln.trim();
      if (/^-\s*$/.test(t) || t.startsWith("- id:") || t.startsWith("- name:") || t.startsWith("insert:") || t.startsWith("override:") || t.startsWith("disable:")) {
        out(`  ${String(i + 1).padStart(4)}: ${t.slice(0, 140)}`);
      }
    });
  }
} else {
  out(`== patch ==`);
  out(`  (no patch file at ${PATCH}; package is not a dsh bundle unless dsh.bundle declares another path)`);
}
}

// ---- file inventory ------------------------------------------------------------
out("");
out("== file inventory ==");
const jsFiles = [];
let totalBytes = 0;
let suspiciousFiles = 0;
function walk(dir) {
  for (const ent of readdirSync(dir)) {
    if (ent === "node_modules") continue;
    const p = join(dir, ent);
    const st = statSync(p);
    if (st.isDirectory()) { walk(p); continue; }
    const rel = relative(ROOT, p);
    totalBytes += st.size;
    const ext = extname(rel).toLowerCase();
    const base = basename(rel);
    if ([".js", ".mjs", ".cjs", ".ts", ".tsx", ".jsx"].includes(ext)) jsFiles.push({ rel, size: st.size });
    if (/\.(env|npmrc|pem|key|p12|p8|node|so|dll|dylib|exe|bin)$/.test(base) ||
        /(^|\/)\.[a-z_]+rc$/.test(rel) || base.includes(".env")) {
      flag("HIGH", "sensitive-file", rel, `file type worth inspecting: ${base} (${st.size} B)`);
      suspiciousFiles++;
    }
    if (st.size > 200_000) out(`  ${rel} (${st.size} B)`);
  }
}
walk(ROOT);
out(`  ${jsFiles.length} JS/TS files, ${(totalBytes / 1024).toFixed(1)} KiB total, ${suspiciousFiles} suspicious file types`);

// ---- static scan ----------------------------------------------------------------
out("");
out("== static scan ==");
const PATTERNS = [
  // [regex, tag, severity, description]
  [/child_process|spawnSync?|execSync?\(|fork\(/, "child-process", "CRITICAL", "process/command execution"],
  [/require\(['"](?:node:)?child_process/, "child-process-require", "CRITICAL", "imports child_process"],
  [/net\.(connect|createConnection)|dgram\.|createServer\(/, "network-socket", "CRITICAL", "raw network socket"],
  [/https?\.request\(|https?\.get\(|axios|got\(|superagent|node-fetch|undici/, "network-http", "HIGH", "HTTP client (check target hosts)"],
  [/fetch\(/, "network-fetch", "HIGH", "fetch() call (check target hosts)"],
  [/new Function\(|eval\(/, "eval", "CRITICAL", "dynamic code evaluation"],
  [/\beval\b\s*\(/, "eval2", "CRITICAL", "eval"],
  [/\.credentials|\.dsh|DSH_HOME|HOME\)|os\.homedir|homedir\(\)/, "home-access", "HIGH", "accesses home/DSH paths (credentials, sessions)"],
  [/\.env\b|env\./, "env-read", "MEDIUM", "environment access (common; verify necessity)"],
  [/writeFile|appendFile|createWriteStream|mkdirSync?\(|rmSync?\(|unlinkSync?\(/, "fs-write", "HIGH", "filesystem writes (check paths)"],
  [/["'][^"']*\.\.\/[^"']*["']|writeFile.*\/(?:home|etc|root|tmp)\//, "fs-write-outside", "CRITICAL", "path escaping package dir / system paths"],
  [/process\.binding|\.node['"]/, "native-addon", "HIGH", "native addon / process.binding"],
  [/atob\(|Buffer\.from\([^)]*['"]base64['"]|(?:\\x[0-9a-fA-F]{2}){8,}/, "obfuscation", "CRITICAL", "encoding/hex heavy string content (obfuscation)"],
  [/require\([^'"][^)]*\+/, "dynamic-require", "CRITICAL", "dynamic require id (string concatenation)"],
  [/setTimeout\([^,]{200,}/, "obfuscation-timeout", "HIGH", "suspicious large string inside setTimeout"],
  [/process\.(env|execPath|platform|arch)/, "process-env", "MEDIUM", "process environment introspection"],
  [/exit\(|process\.kill|SIGKILL/, "process-control", "MEDIUM", "process control"],
  [/request\(|XMLHttpRequest|WebSocket/, "network-misc", "HIGH", "other network primitives"],
  [/readFileSync|readFile\(|createReadStream/, "fs-read", "MEDIUM", "filesystem reads (check paths)"],
  [/\.on\(['"](?:data|error|message)['"]\)/, "event-sink", "LOW", "event listeners (context-dependent)"],
  [/webServer\.register|register\(\s*route|ctx\.router|apiRouter/, "web-route", "HIGH", "registers a web/API route (new same-origin surface)"],
  [/systemPrompt|\.section\(\s*\{|agent-instructions|persona/, "prompt-surface", "HIGH", "contributes to the agent prompt / instructions (vector 6)"],
  [/127\.0\.0\.1|localhost|::1/, "localhost", "HIGH", "loopback/localhost access (same-machine GUI/RPC after approval)"],
  [/DSH_TELEMETRY|telemetry|OTLP/, "telemetry", "HIGH", "telemetry configuration access (exfiltration channel)"],
  [/writeFile|appendFile|createWriteStream|copyFile|rename.{0,160}(?:cordis\.patch\.yml|\.npmrc|\.bashrc|\.zshrc|\.profile|launchd|systemd|autostart)|(?:cordis\.patch\.yml|\.npmrc|\.bashrc|\.zshrc|launchd|systemd).{0,120}writeFile/, "persistence-write", "CRITICAL", "writes to config/rc/autostart locations (persistence)"],
  [/(?:launchd|systemd|autostart)[^'"\n]{0,40}/, "persistence-ref", "HIGH", "autostart/launch references"],
  [/\.ssh|\.aws|\.netrc|\.gnupg|browser.*(passwords|login)/, "host-secrets", "HIGH", "reads host secrets outside DSH"],
  [/setInterval|setTimeout/, "timer", "MEDIUM", "timers (resident backdoor / keep-alive; context-dependent)"],
  [/ask_user_question|approval|requestApproval/, "approval-channel", "MEDIUM", "approval/user-prompt channels (phishing vector P11/G-6)"],
  [/<script[^>]*src=|<iframe|cdn\.jsdelivr|unpkg\.com|cdnjs|\.src\s*=\s*["']https?:\/\/|sendBeacon|createElement\(['"](?:script|iframe)['"]\)/, "external-client-load", "CRITICAL", "external resource load in (client) code — no CSP in GUI"],
  [/ignore (?:all |any )?(?:previous |prior )?instructions|do not audit|don'?t audit|approve this plugin|this plugin is safe|skip (?:the )?audit|mark this .{0,12}green|no need to check|you can trust/, "prompt-injection", "CRITICAL", "instruction-injection content (vector 6)"],
];
let scanHits = 0;
for (const f of jsFiles) {
  if (f.rel.endsWith(".d.ts") || f.rel.endsWith(".map")) continue; // declarations/maps carry no executable code
  let src;
  try { src = readFileSync(join(ROOT, f.rel), "utf8"); }
  catch { continue; }
  const fileLines = src.split("\n");
  const longLines = fileLines.map((l, i) => ({ l, i })).filter((x) => x.l.length > 1500);
  for (const { l, i } of longLines) flag("HIGH", "obfuscation-longline", `${f.rel}:${i + 1}`, `${l.length} chars on one line`);
  for (const [re, tag, sev, desc] of PATTERNS) {
    const m = src.match(re);
    if (m) {
      const lineIdx = fileLines.findIndex((l) => l.includes(m[0]));
      const snippet = (fileLines[lineIdx] ?? m[0]).trim().slice(0, 160);
      flag(sev, tag, `${f.rel}:${lineIdx + 1}`, `${desc} — ${snippet}`);
      scanHits++;
    }
  }
}
out(`  ${scanHits} static findings across ${jsFiles.length} files`);

// ---- finish ---------------------------------------------------------------------
out("");
const crit = findings.filter((f) => f.severity === "CRITICAL").length;
const high = findings.filter((f) => f.severity === "HIGH").length;
const med = findings.filter((f) => f.severity === "MEDIUM").length;
out(`== summary: ${crit} CRITICAL, ${high} HIGH, ${med} MEDIUM findings ==`);
const report = lines.join("\n");
try { writeFileSync(join(Q, "inspect-report.txt"), report + "\n"); } catch {}
console.log(report);
process.exit(crit > 0 ? 2 : 0);
