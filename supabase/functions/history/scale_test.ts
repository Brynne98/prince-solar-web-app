// deno test -A --node-modules-dir=none history/scale_test.ts (SOLAR-845)
import { dayBefore, recentScale } from "./day.ts";

const eq = (a: unknown, b: unknown, what: string) => { if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`${what}: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`); };
const rows = (n: number) => Array.from({ length: n }, (_, i) => i);
const scaleOf = (f: string, a: number[]) => ({ pv: a.length, load: 1, batt: 1, grid: f === "yday-feed" ? 2 : 1 });

Deno.test("SOLAR-845 just after midnight (today 3 rows) the scale comes from yesterday", async () => {
  const asked: string[] = [];
  const s = await recentScale(["today", "yday"], async (d) => d === "today" ? rows(3) : rows(280),
    async (d) => { asked.push(d); return `${d}-feed`; }, scaleOf);
  eq(s, { scale: { pv: 280, load: 1, batt: 1, grid: 2 }, day: "yday" }, "yesterday's scale");
  eq(asked, ["yday"], "today's thin feed is not even fetched");
});

Deno.test("a day with today's rows keeps today's scale (one feed call)", async () => {
  const asked: string[] = [];
  const s = await recentScale(["today", "yday"], async () => rows(40), async (d) => { asked.push(d); return `${d}-feed`; }, scaleOf);
  eq(s?.scale.pv, 40, "today's scale"); eq(s?.day, "today", "today kept (cached)");
  eq(asked, ["today"], "yesterday not fetched");
});

Deno.test("both days thin or no feed gives null (the step fails and is tried later)", async () => {
  eq(await recentScale(["today", "yday"], async () => rows(5), async () => "f", scaleOf), null, "both thin");
  eq(await recentScale(["today", "yday"], async () => null, async () => "f", scaleOf), null, "no rows");
  eq(await recentScale(["today", "yday"], async () => rows(50), async () => null, scaleOf), null, "no feed");
});

Deno.test("today has rows but no feed: yesterday's", async () => {
  const s = await recentScale(["today", "yday"], async () => rows(40), async (d) => d === "today" ? null : "yday-feed", scaleOf);
  eq(s?.day, "yday", "falls back");
});

Deno.test("dayBefore is the calendar day, across month, year and a clock change", () => {
  eq(dayBefore("2026-12-07"), "2026-12-06", "plain");
  eq(dayBefore("2026-12-01"), "2026-11-30", "month");
  eq(dayBefore("2027-01-01"), "2026-12-31", "year");
  eq(dayBefore("2026-03-30"), "2026-03-29", "the day after Europe's spring change");
});
