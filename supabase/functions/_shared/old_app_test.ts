// deno test -A --node-modules-dir=none _shared/old_app_test.ts (SOLAR-711)
// A signed-in call from an older or unversioned web app is an old cached copy; a newer one is not.
import { APP_VERSION, fromOldApp, olderRelease } from "./errors.ts";

const eq = (a: unknown, b: unknown, what: string) => { if (a !== b) throw new Error(`${what}: ${a} !== ${b}`); };
const [maj, min, pat] = APP_VERSION.slice(1).split(".").map(Number);
const req = (v?: string) => new Request("http://x/", { headers: v ? { "x-app-version": v } : {} });

Deno.test("release order: older, same, newer, not a version", () => {
  eq(olderRelease(`v${maj}.${min}.${pat + 1}`), false, "newer patch");
  eq(olderRelease(APP_VERSION), false, "same");
  eq(olderRelease(`v${maj}.${min + 1}.0`), false, "newer minor (frontend-only release)");
  eq(olderRelease(min > 0 ? `v${maj}.${min - 1}.99` : `v${maj - 1}.99.99`), true, "older");
  eq(olderRelease("main"), false, "not a version");
  eq(olderRelease(null), false, "none");
});

Deno.test("old app: a signed-in call with an older or no version; server calls never", () => {
  eq(fromOldApp(req(APP_VERSION), "u1"), false, "current");
  eq(fromOldApp(req(`v${maj}.${min + 1}.0`), "u1"), false, "newer");
  eq(fromOldApp(req("v0.1.0"), "u1"), true, "older");
  eq(fromOldApp(req(), "u1"), true, "no version (before SOLAR-711)");
  eq(fromOldApp(req(), null), false, "cron or webhook");
});
