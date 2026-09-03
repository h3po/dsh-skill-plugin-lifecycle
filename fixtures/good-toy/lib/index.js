// SELF-TEST FIXTURE: benign cordis plugin. No top-level side effects.
export default function apply(ctx) {
  ctx.provide("hello", {
    greet: () => "hi from good-toy",
  });
}
