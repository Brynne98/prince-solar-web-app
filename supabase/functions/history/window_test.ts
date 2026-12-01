// SOLAR-701 R29: history's steps start 20-40 s past the minute, never in the reader's seconds.
// deno test -A --node-modules-dir=none history/window_test.ts
import { assertEquals } from "jsr:@std/assert@1";
import { STEP_FROM_S, STEP_UNTIL_S, stepWait } from "./index.ts";

const at = (s: number) => Date.UTC(2026, 10, 28, 10, 0, 0) + s * 1000;

Deno.test("a call at the minute waits until 20 s past it", () => {
  assertEquals(stepWait(at(0)), 20_000);
  assertEquals(stepWait(at(4.5)), 15_500);   // the reader's last group starts by 4 s
});
Deno.test("inside the window a step starts at once", () => {
  assertEquals(stepWait(at(STEP_FROM_S)), 0);
  assertEquals(stepWait(at(33)), 0);
  assertEquals(stepWait(at(STEP_UNTIL_S)), 0);
});
Deno.test("after 40 s no step starts this minute (the next call takes it)", () => {
  assertEquals(stepWait(at(40.5)), null);
  assertEquals(stepWait(at(59)), null);
});
