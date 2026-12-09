// A day step (SOLAR-686 H1, H11, H12; SOLAR-790): a past day of each inverter, one web call per
// inverter (official calls as the fallback):
//   * each inverter's samples (power in the brand's own sign, SOC, temperatures, volts, Hz, relay,
//     import/export) banked in inverter_history, then the plant-day's 5-minute blocks rebuilt from
//     them (history.build_day, plants.blocks_build);
//   * for a day the plant feed still holds, the feed's minutes for the 5-minute slots no block covers
//     (history.missing), calibrated against that day's own slots read live (thin days borrow a recent
//     day's scale, then their own brand-history slots: SOLAR-887), banked in plants.feed_minute and made into blocks (SOLAR-790 plan 3b). The last 10
//     minutes are the reader's.
// It runs when the day has a slot no block covers, a hole in an inverter's blocks, or lacks its
// temperatures.
import { rpc } from "../_shared/db.ts";
import { brandOf, type FeedScale, stopsStep } from "../_shared/brands/index.ts";
import { dayClock, localDate } from "../_shared/localtime.ts";
import { noteError } from "../_shared/errors.ts";
import { jobs, type Result, type Step, write } from "./step.ts";

const H = (s: Step) => brandOf(s.login.brand).history;

/** Inverter serials stored for a plant (the first poll or the link stores them). */
const plantSns = async (plant: number) =>
  (((await rpc("plant_inverters", { p_plant: plant })) ?? []) as any[]).map((r) => String(r.sn ?? r));

/**
 * A recent feed scale for a plant, for days with too little of our own data to calibrate against.
 * Today's, or yesterday's while today is still thin (under 6 rows: just after midnight, when the
 * 22:06 UTC check runs; SOLAR-845). Cached only when it is today's. Null when it cannot be: both days
 * thin, a failed call or sign-in, an empty feed. No feed minutes are banked unscaled (dayScale).
 */
const scaleCache = new Map<number, FeedScale>();
async function currentFeedScale(s: Step): Promise<FeedScale | null | "failed"> {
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
    return "failed";
  }
}

/** The calendar day before a YYYY-MM-DD (no clock arithmetic, so a clock change cannot skip it). */
export const dayBefore = (day: string) => new Date(Date.parse(`${day}T00:00:00Z`) - 86400_000).toISOString().slice(0, 10);

/**
 * The plant feed's scale for a day: its own slots read live (36: 3 hours of the day), else a recent
 * day's (currentFeedScale), else its own slots from the brand's history (36, every inverter; a day not
 * read live, SOLAR-887). Null when none of them gives one; "failed" when the recent day's call failed
 * and the day's history gives none (the step is tried again).
 */
export async function dayScale<A>(
  live: () => Promise<A[] | null>,
  recent: () => Promise<FeedScale | null | "failed">,
  history: () => Promise<A[] | null>,
  scaleOf: (agg: A[]) => FeedScale,
): Promise<FeedScale | null | "failed"> {
  const ours = await live();
  if ((ours?.length ?? 0) >= 36) return scaleOf(ours!);
  const got = await recent();
  if (got && got !== "failed") return got;
  const hist = await history();
  if ((hist?.length ?? 0) >= 36) return scaleOf(hist!);
  return got === "failed" ? "failed" : null;
}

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
  const clock = dayClock(s.timezone, s.day!);

  // 1. per-inverter history, one inverter at a time (4 calls in flight, not 4 x inverters)
  let failed = 0;
  const fetched: { sn: string; d: any }[] = [];
  try {
    for (const sn of sns) {
      const d = await H(s).inverterDay(s.login, sn, s.day!, true);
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
  }
  // each inverter's own samples stand on their own (the blocks are per inverter): banked whatever
  // the others did. A write that fails (a lock held over 1 s, H21) fails the step, so it is tried again
  if (await bankSamples(s, fetched, clock) === "refused") return { result: "refused" };
  // past the days the feed keeps, a day where an endpoint failed is tried again whole (SOLAR-525)
  if (!s.feed && failed > 0) return { result: "failed", note: `${failed} history endpoint(s) did not answer` };
  // a recent day whose history failed still takes the feed's minutes below, but ends failed: the feed
  // fills neither inverter_history nor the inverters' blocks, so the day is tried again (3 tries, H7)
  const unbanked = `${failed} history endpoint(s) did not answer; blocks not built`;
  // what the blocks leave now: the minutes of the 5-minute slots no block covers
  const gaps = await missingMinutes(s);
  if (!gaps.length) return failed > 0 ? { result: "failed", note: unbanked } : { result: "ok" };
  if (!s.feed) return { result: "ok", note: `${gaps.length} minutes not in the brand's history` };

  // 2. the plant feed for what is left
  const feed = await H(s).plantDay(s.login, s.vendor_plant_id, s.day!);
  if (!feed) return failed > 0 ? { result: "failed", note: "cloud no longer has this day" } : { result: "ok" };
  const slots = (source: string) => rpc("q_day_agg", { p_plant: s.plant, p_day: s.day, p_source: source });
  // the day's history scales only when every inverter's history came: one inverter's would halve the feed
  const scale = await dayScale(() => slots("poller"), () => currentFeedScale(s), async () => failed > 0 ? null : await slots("history"),
    (ours) => H(s).feedScale(feed, H(s).bucketsOf(ours)));
  if (scale === "failed") return { result: "failed", note: "the recent feed could not be read to scale this day's" };
  // nothing to scale by (SOLAR-887): the gaps stay empty and the day ends ok, not given up
  if (!scale) return failed > 0 ? { result: "failed", note: unbanked } : { result: "ok", note: `${gaps.length} minutes not filled: no live or history slots to scale the plant feed` };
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
  const banked = rows.length ? await write(s, "minutes", { rows, source: "plantfeed" }) : 0;
  if (s.refused) return { result: "refused" };
  const left = gaps.length - banked;
  return failed > 0
    ? { result: "failed", note: left > 0 ? `${left} of ${gaps.length} minutes unfilled; history did not answer` : unbanked, banked }
    : { result: "ok", banked };
}
