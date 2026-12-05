// Day totals back to the plant's first month (SOLAR-787 release, Brynne 5 Dec 2026): a full totals
// step asks the recent months as before, then the older months with no day rows, newest first,
// within the step's calls; what is left goes to the next step.
// deno test -A --node-modules-dir=none history/totals_test.ts
import { assertEquals } from "jsr:@std/assert@1";
import { planMonths } from "./totals.ts";

const now = { y: 2026, m: 12 };

Deno.test("a fresh full step: the 6 recent months, then older months without day rows, newest first, within the budget", () => {
  const p = planMonths(now, "2021-07-01", ["2026-07-01", "2026-08-01"], 10, false);
  assertEquals(p.months, ["2026-12", "2026-11", "2026-10", "2026-09", "2026-08", "2026-07", "2026-06", "2026-05", "2026-04", "2026-03"]);
  assertEquals(p.more, true);
});

Deno.test("a following step (recent months just fetched): older months only", () => {
  const have = ["2026-03-01", "2026-04-01", "2026-05-01", "2026-06-01", "2026-07-01", "2026-08-01", "2026-09-01", "2026-10-01", "2026-11-01", "2026-12-01"];
  const p = planMonths(now, "2025-12-01", have, 16, true);
  assertEquals(p.months, ["2026-02", "2026-01", "2025-12"]);
  assertEquals(p.more, false);
});

Deno.test("nothing older than the first month; no first month known: the recent months only", () => {
  assertEquals(planMonths(now, "2026-10-01", [], 16, false).months, ["2026-12", "2026-11", "2026-10"]);
  assertEquals(planMonths(now, null, [], 16, false), { months: ["2026-12", "2026-11", "2026-10", "2026-09", "2026-08", "2026-07"], more: false, recent: 6 });
});

Deno.test("a following step still asks a recent month that holds no day row", () => {
  assertEquals(planMonths(now, "2026-09-01", ["2026-12-01"], 16, true).months, ["2026-11", "2026-10", "2026-09"]);
});

Deno.test("Sol follow-up: a step whose budget went to the years and recent months goes on; an empty older batch stops", async () => {
  const { goOn } = await import("./totals.ts");
  assertEquals(goOn(true, 0, 0), true, "no older month asked yet: next step");
  assertEquals(goOn(true, 5, 120), true, "older months came back: next step");
  assertEquals(goOn(true, 5, 0), false, "older months all empty: stop");
  assertEquals(goOn(false, 0, 0), false, "nothing left");
});

Deno.test("Neon review: a following step skips recent months with any day row (the open month too) and counts only older months as older", () => {
  const rows = ["2026-12-01", "2026-11-01", "2026-10-01", "2026-09-01", "2026-08-01", "2026-07-01", "2026-05-01"];
  const p = planMonths(now, "2026-01-01", ["2026-11-01", "2026-10-01"], 16, true, rows);
  assertEquals(p.months, ["2026-06", "2026-05", "2026-04", "2026-03", "2026-02", "2026-01"]);
  assertEquals(p.recent, 0);
  assertEquals(planMonths(now, "2026-10-01", [], 16, false).recent, 3);
});
