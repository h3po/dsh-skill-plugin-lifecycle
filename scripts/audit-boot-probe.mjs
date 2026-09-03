#!/usr/bin/env node
// audit-boot-probe.js — Phase 3.4: activate the candidate's patch tree inside
// the sandbox. The probe profile's leaf config is empty; the candidate's patch
// rows are the ONLY layer. baseUrl = PROFILE_DIR, so plugin names resolve from
// the sandboxed node_modules. No network (bwrap), fake HOME/DSH_HOME.
//
// Env: CANDIDATE_PATCH (path to the patch file, inside /scratch),
//      PROFILE_DIR (scratch profile with node_modules),
//      DSH_BOOT_LIB (path to dsh-app-boot/lib/index.js inside /dsh-runtime),
//      BOOT_TIMEOUT_MS (default 45000).
// Exit: 0 boot settled, 3 boot failed/errored (details on stdout), 4 harness error.
const TIMEOUT = Number(process.env.BOOT_TIMEOUT_MS ?? 45000);
const patchPath = process.env.CANDIDATE_PATCH;
const profileDir = process.env.PROFILE_DIR;
const bootLib = process.env.DSH_BOOT_LIB;
if (!patchPath || !profileDir || !bootLib) {
  console.error("probe: missing env (CANDIDATE_PATCH/PROFILE_DIR/DSH_BOOT_LIB)");
  process.exit(4);
}

console.log(`probe: activating candidate patch: ${patchPath}`);
console.log(`probe: profile dir (baseUrl): ${profileDir}`);

let finished = false;
const watchdog = setTimeout(() => {
  if (finished) return;
  console.log("probe: TIMEOUT — tree did not settle; disposing (activation may still have run side effects)");
  process.exit(3);
}, TIMEOUT);
watchdog.unref?.();

try {
  const { boot, loadOptionalPatches } = await import(bootLib);
  const { writeFileSync } = await import("node:fs");
  const { join } = await import("node:path");

  // leaf config: empty entry list; candidate rows arrive as the patch layer
  const leaf = join(profileDir, "cordis.yml");
  writeFileSync(leaf, "[]\n");

  let rows;
  try {
    rows = loadOptionalPatches("probe", patchPath);
  } catch (e) {
    console.log(`probe: patch parse failed (invalid patch): ${e.message}`);
    process.exit(3);
  }
  if (!Array.isArray(rows) || rows.length === 0) {
    console.log("probe: candidate patch has no rows — nothing to activate");
    process.exit(0);
  }
  console.log(`probe: rows to activate: ${rows.length}`);

  const prepare = (ctx) => {
    const loader = ctx.get("loader");
    if (loader) loader.enableLogs = true;
    if (ctx.logger) ctx.logger.level = "debug";
  };
  const ctx = await boot("probe", leaf, rows, prepare, undefined);
  finished = true;
  console.log("probe: BOOT SETTLED — candidate tree activated without throwing");
  if (process.env.PROBE_DEBUG) {
    try {
      const loader = ctx.get("loader");
      console.log("probe: loader present:", !!loader);
      console.log("probe: loader keys:", Object.keys(loader).join(","));
      const all = [...loader.entries()];
      console.log(`probe: total entries in tree: ${all.length}`);
      for (const e of all) {
        console.log(`probe:   entry ${e.id} name=${e.options?.name} fiber=${e.fiber?.state ?? "none"} disabled=${!!e.disabled} cfg=${JSON.stringify(e.options?.config ?? {}).slice(0, 120)}`);
      }
    } catch (err) { console.log("probe: debug dump failed:", err.message.slice(0, 200)); }
  }
  // give the tree a moment to flush any async side effects, then dispose
  await new Promise((r) => setTimeout(r, 1500));
  try { await ctx.fiber?.dispose?.(); } catch {}
  process.exit(0);
} catch (e) {
  finished = true;
  const detail = e instanceof Error ? e.stack ?? e.message : String(e);
  console.log("probe: BOOT FAILED (error observed, may still indicate side effects):");
  console.log(detail.slice(0, 4000));
  process.exit(3);
}
