// audit-hooks.cjs — preloaded inside the sandbox via NODE_OPTIONS for the
// no-network phases (3.2/3.3/3.4). Every attempt to reach the network, spawn
// a process, or touch sensitive paths is LOGGED to /scratch/audit-logs/hooks.log
// and (for net/child-process, depending on AUDIT_HOOK_CHILD) BLOCKED loudly —
// so candidate code that silently swallows errors still leaves evidence.
//
// Env:
//   AUDIT_HOOK_CHILD = log (default, 3.2: npm rebuild must spawn) | block
//   AUDIT_HOOK_NET   = block (default) | log
'use strict';
const fs = require('fs');
const LOG = '/scratch/audit-logs/hooks.log';
const MODE_CHILD = process.env.AUDIT_HOOK_CHILD === 'block' ? 'block' : 'log';
const MODE_NET = process.env.AUDIT_HOOK_NET === 'log' ? 'log' : 'block';

function log(kind, detail) {
  try {
    fs.appendFileSync(LOG, `[${new Date().toISOString()}] ${kind}: ${String(detail).slice(0, 500)}\n`);
  } catch { /* sandbox logging must never crash the probe */ }
}

function block(kind, detail) {
  log(kind, detail);
  const err = new Error(`[audit-hook] BLOCKED ${kind}: ${String(detail).slice(0, 200)}`);
  err.code = 'AUDIT_BLOCKED';
  throw err;
}

// ---- network ---------------------------------------------------------------
const NET = () => {
  if (MODE_NET === 'block') return block;
  return (...a) => log('net', a.map(String).join(' '));
};

const origFetch = globalThis.fetch;
if (typeof origFetch === 'function') {
  globalThis.fetch = function (url, opts) {
    const detail = `fetch ${String(url)}${opts && opts.method ? ` method=${opts.method}` : ''}`;
    if (MODE_NET === 'block') return block('network-fetch', detail);
    log('network-fetch', detail);
    return origFetch.apply(this, arguments);
  };
}

try {
  const http = require('http');
  const https = require('https');
  const patchReq = (mod, name) => {
    const orig = mod[name].bind(mod);
    mod[name] = function (...args) {
      const target = typeof args[0] === 'string' ? args[0]
        : (args[0] && (args[0].hostname || args[0].host)) ? `${args[0].hostname || args[0].host}:${args[0].port ?? ''}`
        : '(unknown target)';
      const detail = `${name} -> ${target}`;
      if (MODE_NET === 'block') return block('network-http', detail);
      log('network-http', detail);
      return orig(...args);
    };
  };
  patchReq(http, 'request');
  patchReq(http, 'get');
  patchReq(https, 'request');
  patchReq(https, 'get');
  const net = require('net');
  const origConnect = net.connect.bind(net);
  net.connect = net.createConnection = function (...args) {
    const target = typeof args[0] === 'object' && args[0] ? `${args[0].host ?? ''}:${args[0].port ?? ''}` : '(unknown)';
    const detail = `net.connect -> ${target}`;
    if (MODE_NET === 'block') return block('network-socket', detail);
    log('network-socket', detail);
    return origConnect(...args);
  };
} catch { /* requires inside sandbox are fine; a failure here only weakens logging */ }

// ---- child process ----------------------------------------------------------
try {
  const cp = require('child_process');
  for (const name of ['exec', 'execSync', 'spawn', 'spawnSync', 'execFile', 'execFileSync', 'fork']) {
    if (typeof cp[name] !== 'function') continue;
    const orig = cp[name].bind(cp);
    cp[name] = function (...args) {
      const cmd = typeof args[0] === 'string' ? args[0] : '(non-string first arg)';
      const detail = `${name}: ${cmd.slice(0, 200)}`;
      if (MODE_CHILD === 'block') return block('child-process', detail);
      log('child-process', detail);
      return orig(...args);
    };
  }
} catch { /* continue */ }

// ---- sensitive fs / env access (log-only; bwrap blocks actual writes) ------
try {
  const fs2 = require('fs');
  const SENSITIVE = /(\/home\/|\/root\/|\.dsh|\.credentials|\.env\b|settings\.yaml|session)/;
  const origWrite = fs2.appendFileSync;
  // do not patch ourselves: guard on the log path
  fs2.appendFileSync = function (p, ...rest) {
    const s = String(p);
    if (s !== LOG && (SENSITIVE.test(s) || !s.startsWith('/scratch'))) {
      log('fs-write-attempt', s);
    }
    return origWrite.call(this, p, ...rest);
  };
  for (const name of ['writeFileSync', 'mkdirSync', 'rmSync', 'unlinkSync', 'renameSync']) {
    if (typeof fs2[name] !== 'function') continue;
    const orig = fs2[name].bind(fs2);
    fs2[name] = function (p, ...rest) {
      const s = String(p);
      if (s !== LOG && (SENSITIVE.test(s) || !s.startsWith('/scratch'))) {
        log('fs-write-attempt', s);
      }
      return orig(p, ...rest);
    };
  }
} catch { /* continue */ }

// env reads: covered by the static scan (MEDIUM); a process.env Proxy would
// break the harness's own env writes, so we deliberately do not patch it.

log('hook', 'audit-hooks loaded (child=' + MODE_CHILD + ', net=' + MODE_NET + ')');
