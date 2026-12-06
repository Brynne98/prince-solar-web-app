// A day step (SOLAR-686 H1, H11, H12; SOLAR-790): a past day of each inverter, one web call per
// inverter (official calls as the fallback):
//   * each inverter's samples (power in the brand's own sign, SOC, temperatures, volts, Hz, relay,
//     import/export) banked in inverter_history, then the plant-day's 5-minute blocks rebuilt from
//     them (history.build_day, plants.blocks_build);
//   * the summed minutes for agg_minute (until the readers move to the blocks): per-inverter
//     history first, then, for a day the plant feed still holds, the feed for what is left,
//     calibrated against that day's own reader rows (thin days borrow a recent day's scale). A complete
//     row is never overwritten; the last 10 minutes are the reader's (history.missing).
// It runs when the day has a hole in its minutes or its blocks, or lacks its temperatures.
import { db, rpc } from "../_shared/db.ts";
import { brandOf, type FeedScale, type SpineRow, stopsStep } from "../_shared/brands/index.ts";
import { dayClock, localDate } from "../_shared/localtime.ts";
import { noteError } from "../_shared/errors.ts";
import { jobs, type Result, type Step, write } from "./step.ts";

const H = (s: Step) => brandOf(s.login.brand).history;

/** Inverter serials stored for a plant (the first poll or the link stores them). */
const plantSns = async (plant: number) =>
  (((await rpc("plant_inverters", { p_plant: plant })) ?? []) as any[]).map((r) => String(r.sn ?? r));

/** The plant's one battery sign (0041, batt_sign_detect): what a brand battery series' + means. */
async function plantSign(plant: number): Promise<string | null> {
  const rows = await rpc<any[]>("plant_cfg", { p_plant: plant });
  return rows?.[0]?.batt_positive_means ?? null;
}

/** A spine row is usable only when every series the chart needs is present. */
const complete = (r: SpineRow | undefined): r is SpineRow => !!r && r.pv_w != null && r.grid_w != null && r.load_w != null;

/**
 * A recent feed scale for a plant, for days with too little of our own data to calibrate against.
 * Today's, or yesterday's while today is still thin (under 6 rows: just after midnight, when the
 * 22:06 UTC check runs; SOLAR-845). Cached only when it is today's. Null when it cannot be: both days
 * thin, a failed call or sign-in, an empty feed. No feed minutes are banked unscaled; the step fails
 * and is tried again (the 6-hourly check queues the day again later).
 */
const scaleCache = new Map<number, FeedScale>();
async function currentFeedScale(s: Step): Promise<FeedScale | null> {
  const hit = scaleCache.get(s.plant);
  if (hit) return hit;
  try {
    const today = localDate(s.timezone);
    // calibrated on the poller's own rows only: never on earlier feed estimates (plantfeed)
    const got = await recentScale(
      [today, dayBefore(today)],
      (day) => rpc("q_day_agg", { p_plant: s.plant, p_day: day, p_source: "poller" }),
      (day) => H(s).plantDay(s.login, s.vendor_plant_id, day),
      (feed, agg) => H(s).feedScale(feed, H(s).bucketsOf(agg)),
    );
    // only today's is kept: once today has rows, a later step in this process uses today's
    if (got?.day === today) scaleCache.set(s.plant, got.scale);
    return got?.scale ?? null;
  } catch (e) {
    // a 429 is the login's: the step ends throttled
    if (stopsStep(e)) throw e;
    noteError("feed_scale_failed", e, { plant: s.plant, hourly: true });
    return null;
  }
}

/** The calendar day before a YYYY-MM-DD (no clock arithmetic, so a clock change cannot skip it). */
export const dayBefore = (day: string) => new Date(Date.parse(`${day}T00:00:00Z`) - 86400_000).toISOString().slice(0, 10);

/** The first of `days` with over 5 of our rows and a feed gives the scale; null when none does. */
export async function recentScale<F, A>(
  days: string[],
  agg: (day: string) => Promise<A[] | null>,
  feed: (day: string) => Promise<F | null>,
  scaleOf: (feed: F, agg: A[]) => FeedScale,
): Promise<{ scale: FeedScale; day: string } | null> {
  for (const day of days) {
    const a = await agg(day);
    if (!a || a.length <= 5) continue;
    const f = await feed(day);
    if (f) return { scale: scaleOf(f, a), day };
  }
  return null;
}

async function missingMinutes(s: Step): Promise<number[]> {
  return ((await jobs<number[]>("missing", { id: s.id })) ?? []).map(Number);
}

/**
 * Each fetched inverter's whole samples into inverter_history, then the plant-day's blocks rebuilt
 * from them (SOLAR-790). "refused" when the claim was lost or the plant is not read now.
 */
async function bankSamples(s: Step & { refused?: boolean }, fetched: { sn: string; d: any }[], clock: ReturnType<typeof dayClock>) {
  for (const { sn, d } of fetched) {
    // an inverter-day with a series missing (an official call failed) banks its temperatures and
    // output volts only: its power would make the blocks count the day covered (and it would not be
    // fetched again), and a grid vote alone would cut the holds of power samples already stored
    const rows = H(s).historyRows((d.failed ?? 0) > 0
      ? { ...d, pv: null, load: null, grid: null, batt: null, soc: null, gridFac: null, gridV: null } : d, clock);
    if (rows.length) await write(s, "extras", { sn, rows });
    if (s.refused) return "refused";
  }
  // rebuilt even when nothing new came: samples banked by an earlier try whose rebuild failed are built
  await write(s, "blocks", {});
  return s.refused ? "refused" : "ok";
}

export async function runMinutes(s: Step & { refused?: boolean }): Promise<Result> {
  const sns = await plantSns(s.plant);
  if (!sns.length) return { result: "wait", note: "no inverter serials stored yet; the first poll stores them" };
  // every queued day is fetched: the queue already found it short (history.check_queue, gap_queue,
  // an import), and what an earlier try banked (temperatures, the feed's minutes) can make it look
  // whole here
  let gaps = await missingMinutes(s);
  const wanted = gaps.length;
  const clock = dayClock(s.timezone, s.day!);

  // 1. per-inverter history, one inverter at a time (4 calls in flight, not 4 x inverters)
  let banked = 0, failed = 0;
  let days: any[] = [];
  const fetched: { sn: string; d: any }[] = [];
  try {
    for (const sn of sns) {
      const d = await H(s).inverterDay(s.login, sn, s.day!, true);
      days.push(d);
      fetched.push({ sn, d });
      failed += d.failed ?? 0;
    }
  } catch (e) {
    // a 429 is the login's: the step ends throttled and the login backs off (H7, H9). Nothing is
    // banked: a throttled step spends no try, and what a part of it banked could make the day look
    // whole to the next one
    if (stopsStep(e)) throw e;
    failed++;
    noteError("invhistory_failed", e, { plant: s.plant, hourly: true });
    // some inverters only: their sum is not the plant's, so no spine; the feed fills the day
    days = [];
  }
  // each inverter's own samples stand on their own (the blocks are per inverter): banked whatever
  // the others did. A write that fails (a lock held over 1 s, H21) fails the step, so it is tried again
  if (await bankSamples(s, fetched, clock) === "refused") return { result: "refused" };
  // a day where an endpoint failed banks no minutes from history: a partial sum (no SoC, half the
  // inverters) would stand for good. Past the days the feed keeps it is tried again whole (as the
  // old walk did); a recent day goes to the feed and is tried again for what that leaves.
  if (!s.feed && failed > 0) return { result: "failed", note: `${failed} history endpoint(s) did not answer` };
  if (failed > 0) days = [];
  // a recent day whose history failed still takes the feed's minutes below, but ends failed: the feed
  // fills neither inverter_history nor the blocks, so the day is tried again (3 tries, H7)
  const unbanked = `${failed} history endpoint(s) did not answer; blocks not built`;
  if (!gaps.length) return failed > 0 ? { result: "failed", note: unbanked, banked } : { result: "ok", banked };
  const holds = days.length ? await jobs<Record<string, number>>("holds", { plant: s.plant, day: s.day }) : {};
  const spine = H(s).plantSpine(days, clock, days.length ? await plantSign(s.plant) : null, sns.map((sn) => holds?.[sn]));
  const spineRows = gaps.map((ts) => ({ ts, row: spine.get(ts) }))
    .filter((x): x is { ts: number; row: SpineRow } => complete(x.row))
    .map(({ ts, row }) => ({ ts, ...row }));
  if (spineRows.length) {
    banked += await write(s, "minutes", { rows: spineRows, source: "invhistory" });
    if (s.refused) return { result: "refused" };
    const filled = new Set(spineRows.map((r) => r.ts));
    gaps = gaps.filter((ts) => !filled.has(ts));
  }
  // every endpoint answered and none had minutes (before the plant ran, a dead logger): nothing
  // to try again
  const historyFailed = failed > 0;
  if (historyFailed && !gaps.length) return { result: "failed", note: unbanked, banked };
  if (!gaps.length || (!historyFailed && !spine.size && !s.feed)) return { result: "ok", banked, note: spine.size ? undefined : "no history for this day" };
  // past the days the feed keeps: a day whose history did not answer is retried (SOLAR-525)
  if (!s.feed) return historyFailed ? { result: "failed", note: `${failed} history endpoint(s) did not answer`, banked } : { result: "ok", banked };

  // 2. the plant feed for what is left
  const feed = await H(s).plantDay(s.login, s.vendor_plant_id, s.day!);
  if (!feed) return historyFailed ? { result: "failed", note: "cloud no longer has this day", banked } : { result: "ok", banked };
  const pollerAgg = await rpc("q_day_agg", { p_plant: s.plant, p_day: s.day, p_source: "poller" });
  const scale = (pollerAgg?.length ?? 0) >= 36 ? H(s).feedScale(feed, H(s).bucketsOf(pollerAgg)) : await currentFeedScale(s);
  if (!scale) return { result: "failed", note: "today's feed could not be read to scale this day's", banked };
  const rows: Record<string, number | null>[] = [];
  for (const ts of gaps) {
    // the feed's buckets are wall-clock five minutes (H20)
    const bkt = Math.floor(clock.wall(ts) / 300);
    const e = bkt >= 0 && bkt < feed.length ? feed[bkt] : null;
    if (!e) continue;
    rows.push({
      ts,
      pv_w: e.pv == null ? null : Math.round(e.pv * scale.pv),
      load_w: e.load == null ? null : Math.round(e.load * scale.load),
      // feed: - = charging  ->  stored: + = charging
      batt_w: e.batt == null ? null : Math.round(-e.batt * scale.batt),
      grid_w: e.grid == null ? null : Math.round(e.grid * scale.grid),
      soc: e.soc == null ? null : Math.round(e.soc),
    });
  }
  if (rows.length) banked += await write(s, "minutes", { rows, source: "plantfeed" });
  if (s.refused) return { result: "refused" };
  const left = wanted - banked;
  return historyFailed
    ? { result: "failed", note: left > 0 ? `${left} of ${wanted} minutes unfilled; history did not answer` : unbanked, banked }
    : { result: "ok", banked };
}

/** ?dry=1: a whole day's spine against that day's reader rows, writing nothing (H22). */
export async function dryRun(s: Pick<Step, "plant" | "timezone" | "login" | "day">, web = true) {
  const sns = await plantSns(s.plant);
  const clock = dayClock(s.timezone, s.day!);
  const h = brandOf(s.login.brand).history;
  const days = [];
  for (const sn of sns) days.push(await h.inverterDay(s.login, sn, s.day!, web));
  const spine = h.plantSpine(days, clock, await plantSign(s.plant));
  const { data, error } = await db.from("agg_minute").select("ts, pv_w, load_w, batt_w, grid_w, soc")
    .eq("plant_id", s.plant).eq("source", "poller").gte("ts", clock.start).lt("ts", clock.end);
  if (error) throw new Error(`agg_minute: ${error.message}`);
  return compare(spine, data ?? []);
}

/** Median and p90 of |history - reader| per series, and the minutes both have. */
export function compare(spine: Map<number, SpineRow>, reader: Record<string, any>[]) {
  const series = ["pv_w", "load_w", "batt_w", "grid_w", "soc"] as const;
  const errs: Record<string, number[]> = Object.fromEntries(series.map((k) => [k, []]));
  let overlap = 0;
  for (const a of reader) {
    const r = spine.get(Number(a.ts));
    if (!r) continue;
    overlap++;
    for (const k of series) {
      const x = (r as any)[k], y = a[k];
      if (x != null && y != null) errs[k].push(Math.abs(Number(x) - Number(y)));
    }
  }
  const q = (xs: number[], p: number) => {
    if (!xs.length) return null;
    const v = [...xs].sort((a, b) => a - b);
    return v[Math.min(v.length - 1, Math.floor(p * v.length))];
  };
  return {
    spineMinutes: spine.size, readerMinutes: reader.length, overlap,
    error: Object.fromEntries(series.map((k) => [k, { n: errs[k].length, median: q(errs[k], 0.5), p90: q(errs[k], 0.9) }])),
  };
}
