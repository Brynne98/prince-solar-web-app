// SOLAR-701 R29, SOLAR-790: side jobs call the brand 20-40 s past the minute, never in the reader's seconds.
// deno test -A --node-modules-dir=none _shared/side_window_test.ts
import { assertEquals } from "jsr:@std/assert@1";
import { SIDE_FROM_S, SIDE_UNTIL_S, sideUntil, sideWait } from "./side_window.ts";

const at = (s: number) => Date.UTC(2026, 10, 28, 10, 0, 0) + s * 1000;

Deno.test("a call at the minute waits until 20 s past it", () => {
  assertEquals(sideWait(at(0)), 20_000);
  assertEquals(sideWait(at(4.5)), 15_500);   // the reader's last group starts by 4 s
});
Deno.test("inside the window a side job starts at once", () => {
  assertEquals(sideWait(at(SIDE_FROM_S)), 0);
  assertEquals(sideWait(at(33)), 0);
  assertEquals(sideWait(at(SIDE_UNTIL_S)), 0);
});
Deno.test("after 40 s nothing starts this minute (the next call takes it)", () => {
  assertEquals(sideWait(at(40.5)), null);
  assertEquals(sideWait(at(59)), null);
});
Deno.test("the window's end is 40 s past the minute it is asked in", () => {
  assertEquals(sideUntil(at(20)), at(40));
  assertEquals(sideUntil(at(39.9)), at(40));
});
