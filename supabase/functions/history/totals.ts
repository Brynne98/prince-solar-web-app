// A totals step (SOLAR-686 H2): the brand's kWh totals for a plant, moved from sync-plant-energy.
// These cover the plant's whole life, back to commissioning, so they cannot be derived from our
// minutes. Nightly: this year and the last 2 months (3 calls). In full (a link, a restart, the
// plant's Sunday, a mail that needs them): every year back to commissioning, the last 6 months of
// days, and the days of every older month back to the plant's first that has none yet, newest
// first, FULL_CALLS calls a step; what is left waits 5 minutes for the next step, which skips the
// years and the recent months it finds fetched within the hour (history.day_months). A finished
// month counts as held once every day has a row, or after 3 fetches (history.month_held).
//   * monthly rows for every year with data (Lifetime / Monthly / Year)
//   * daily rows back to the first month (Week, Month, Year and Daily trends, the Overview arrows)
import { db } from "../_shared/db.ts";
import { brandOf, stopsStep } from "../_shared/brands/index.ts";
import { noteError } from "../_shared/errors.ts";
import { jobs, type Result, type Step, write } from "./step.ts";

const DAILY_MONTHS = 6;
const NIGHTLY_MONTHS = 2;
const MAX_YEARS_BACK = 10;
/** a full step's calls, as history.cost reserves them */
const FULL_CALLS = 17;

type YM = { y: number; m: number };
const ymKey = (y: number, m: number) => `${y}-${String(m).padStart(2, "0")}`;
/**
 * The months a full step asks for day rows: the recent DAILY_MONTHS (after a step that did them,
 * `cont`, only those with no day row at all: `rows`), then older months back to `first` whose days
 * are not held (`have`, history.month_held), newest first, `budget` calls in all. `more`: older
 * months left for the next step; `recent`: how many of `months` are recent. "YYYY-MM" each.
 */
export function planMonths(now: YM, first: string | null, have: string[], budget: number, cont: boolean, rows: string[] = have) {
  const floor = first ? first.slice(0, 7) : null;
  const held = new Set(have.map((d) => d.slice(0, 7)));
  const any = new Set(rows.map((d) => d.slice(0, 7)));
  const back = (k: number) => { const a = now.y * 12 + (now.m - 1) - k; return ymKey(Math.floor(a / 12), (a % 12) + 1); };
  const recent: string[] = [], older: string[] = [];
  for (let k = 0; k < DAILY_MONTHS && (!floor || back(k) >= floor); k++) if (!cont || !any.has(back(k))) recent.push(back(k));
  if (floor) for (let k = DAILY_MONTHS; back(k) >= floor; k++) if (!held.has(back(k))) older.push(back(k));
  const take = older.slice(0, Math.max(0, budget - recent.length));
  return { months: [...recent, ...take], more: older.length > take.length, recent: recent.length };
}

/** The grid multiplier from q_grid_feed_scale. A failed lookup gives 1 and the error, so the
 *  day rows are still written (SOLAR-522); the next run puts the right figure back. Null: a
 *  parallel plant with no reading yet says nothing of which inverter holds the CT, so the step
 *  waits for one rather than store Bought/Sold at a fraction (SOLAR-788). */
export function gridScale(res: { data: unknown; error: { message: string } | null }) {
  if (res.error) return { gridMul: 1, gridErr: `q_grid_feed_scale: ${res.error.message}`, wait: false };
  return { gridMul: Number(res.data ?? 1) || 1, gridErr: undefined, wait: res.data == null };
}

/**
 * The grid multiplier by date from q_grid_scales (SOLAR-790 item 7): {parts: [{from, scale}], oldest
 * first, from the inverters' spans; now: q_grid_feed_scale, read as gridScale reads it, only to wait
 * (SOLAR-788)}. A day takes the part it falls in (before the first: the first). A month row takes
 * its days' scales averaged, to `today` (plant-local) in the month under way: in the month an
 * inverter came, the brand's month total mixes both counts (fixMonths puts the sum of its scaled day
 * rows in when the step has them all). A failed lookup gives 1 everywhere.
 */
export function gridScales(res: { data: unknown; error: { message: string } | null }, today = "9999-12-31") {
  if (res.error) return { atDay: (_: string) => 1, atMonth: (_y: number, _m: number) => 1, fixMonths: (_: unknown[]) => {}, gridErr: `q_grid_scales: ${res.error.message}`, wait: false };
  const got = (res.data ?? {}) as { parts?: { from: string | null; scale: number | null }[]; now?: number | null };
  const wait = gridScale({ data: got.now ?? null, error: null }).wait;
  const scales = (got.parts ?? []).map((p) => ({ from: p.from ?? "", scale: Number(p.scale) || 1 }));
  const atDay = (day: string) => {
    let s = scales[0]?.scale ?? 1;
    for (const p of scales) if (p.from <= day) s = p.scale;
    return s;
  };
  const daysOf = (ym: string) => {
    const n = ym === today.slice(0, 7) ? Number(today.slice(8, 10)) : new Date(Date.UTC(Number(ym.slice(0, 4)), Number(ym.slice(5, 7)), 0)).getUTCDate();
    return Array.from({ length: n }, (_, i) => `${ym}-${String(i + 1).padStart(2, "0")}`);
  };
  const atMonth = (y: number, m: number) => {
    const days = daysOf(`${y}-${String(m).padStart(2, "0")}`);
    return days.reduce((a, d) => a + atDay(d), 0) / days.length;
  };
  /** month rows ("YYYY-MM-01") of a month whose scale changes take their grid from its scaled day
   *  rows when every day is there: the days' average scale is only a guess at where the grid fell */
  const fixMonths = (rows: { bucket: string; period: string; imp_kwh: number | null; exp_kwh: number | null }[]) => {
    for (const r of rows) {
      if (r.bucket !== "month") continue;
      const days = daysOf(r.period.slice(0, 7));
      if (days.every((d) => atDay(d) === atDay(days[0]))) continue;
      const got = rows.filter((x) => x.bucket === "day" && x.period.startsWith(r.period.slice(0, 8)));
      if (new Set(got.map((x) => x.period)).size !== days.length) continue;
      const sum = (k: "imp_kwh" | "exp_kwh") => got.some((x) => x[k] != null) ? Math.round(got.reduce((a, x) => a + (x[k] ?? 0), 0) * 10) / 10 : null;
      r.imp_kwh = sum("imp_kwh");
      r.exp_kwh = sum("exp_kwh");
    }
  };
  return { atDay, atMonth, fixMonths, gridErr: undefined, wait };
}

function localParts(tz: string, d = new Date()) {
  const s = new Intl.DateTimeFormat("en-CA", { timeZone: tz, year: "numeric", month: "2-digit", day: "2-digit" }).format(d);
  const [y, m, day] = s.split("-").map(Number);
  return { y, m, day };
}

/**
 * Older months left: the next step goes on in 5 minutes, also when this one's calls all went to the
 * years and the recent months; a step whose older months all came back empty stops (no loop).
 */
export const goOn = (more: boolean, olderAsked: number, olderGot: number) => more && (olderAsked === 0 || olderGot > 0);

export async function runTotals(s: Step & { refused?: boolean }): Promise<Result> {
  const h = brandOf(s.login.brand).history;
  // the brand counts grid only on CT-bearing inverters (the slave has none): scale it up so
  // these rows share the live grid tile's convention
  // by date: a plant that added an inverter keeps its older totals at the scale it had then
  const now = localParts(s.timezone);
  const { atDay, atMonth, fixMonths, gridErr, wait } = gridScales(await db.rpc("q_grid_scales", { p_plant: s.plant }),
    `${ymKey(now.y, now.m)}-${String(now.day).padStart(2, "0")}`);
  if (wait) return { result: "wait", note: "no reading yet: which inverter counts the grid is not known" };
  if (gridErr) noteError("grid_scale_failed", new Error(gridErr), { plant: s.plant, hourly: true });
  const syncedAt = new Date().toISOString();
  const rows: any[] = [];
  // each month whose days were asked, with the days that came back (history.month_held)
  const months: Record<string, number> = {};
  let answered = 0;   // calls the brand answered this step
  const dayRows = async (yr: number, mo: number) => {
    const got = (await h.monthRows(s.login, s.vendor_plant_id, yr, mo, atDay)).filter((r) => /^\d{4}-\d{2}-\d{2}$/.test(String(r.time)));
    for (const r of got) {
      rows.push({ plant_id: s.plant, bucket: "day", period: r.time, pv_kwh: r.pv, load_kwh: r.load, imp_kwh: r.imp,
        exp_kwh: r.exp, chg_kwh: r.chg, dischg_kwh: r.dischg, synced_at: syncedAt });
    }
    answered++;
    if (s.full) months[ymKey(yr, mo)] = got.length;
    return got.length;
  };
  const at = s.full ? await jobs<{ first: string | null; have: string[]; rows: string[]; fresh: boolean }>("day_months", { plant: s.plant }) : null;
  const cont = !!at?.fresh;
  let calls = 0, first: string | null = null;

  if (!s.full) {
    for (let k = 0; k < NIGHTLY_MONTHS; k++) {
      const mAbs = now.y * 12 + (now.m - 1) - k;
      await dayRows(Math.floor(mAbs / 12), (mAbs % 12) + 1);
    }
  }
  // monthly rows back to the commission year: data is contiguous, so the first empty older year
  // is the floor. Nightly: only this year (and last year in January). A full step that follows
  // another within the hour has them already.
  if (!cont) {
    let foundAny = false;
    const lastYear = s.full ? now.y - MAX_YEARS_BACK : now.m === 1 ? now.y - 1 : now.y;
    for (let yr = now.y; yr >= lastYear; yr--) {
      calls++;
      const got = (await h.yearRows(s.login, s.vendor_plant_id, yr, (t) => atMonth(yr, Number(t))).then((x) => { answered++; return x; }))
        .filter((r) => (r.pv ?? 0) > 0 || (r.load ?? 0) > 0 || (r.imp ?? 0) > 0 || (r.exp ?? 0) > 0);
      if (!got.length) { if (foundAny) break; continue; }
      foundAny = true;
      for (const r of got) {
        const mi = Number(r.time);
        if (!Number.isFinite(mi) || mi < 1 || mi > 12) continue;
        const period = `${yr}-${String(mi).padStart(2, "0")}-01`;
        if ((r.pv ?? 0) > 0 && (!first || period < first)) first = period;
        rows.push({ plant_id: s.plant, bucket: "month", period, pv_kwh: r.pv,
          load_kwh: r.load, imp_kwh: r.imp, exp_kwh: r.exp, chg_kwh: r.chg, dischg_kwh: r.dischg, synced_at: syncedAt });
      }
    }
  }
  // the days of each month back to the first (SOLAR-787 release): newest first, within the step's calls
  let more = false, olderAsked = 0, olderGot = 0;
  if (s.full) {
    // the earliest first month known: a brand year past the walk's reach still counts
    const firstAll = [first, at?.first].filter((x): x is string => !!x).sort()[0] ?? null;
    // a continuation keeps one call for the probe below
    const plan = planMonths(now, firstAll, at?.have ?? [], Math.max(DAILY_MONTHS, FULL_CALLS - calls - (cont ? 1 : 0)), cont, at?.rows ?? at?.have ?? []);
    more = plan.more;
    // a month the brand keeps refusing while it answers others counts as a fetch that got nothing, so
    // it is held after 3 and the older months still come (history.month_held). A refusal before any
    // answer this step (a continuation starts with months) is checked with one call for this year:
    // refused too (the brand down, a broken login) and the step fails with no try spent, before
    // the other months are asked. A 429 always ends the step.
    const refused: { ym: string; e: unknown }[] = [];
    for (const [i, ym] of plan.months.entries()) {
      const n = await dayRows(Number(ym.slice(0, 4)), Number(ym.slice(5, 7))).catch(async (e) => {
        if (stopsStep(e)) throw e;
        if (answered === 0) await h.yearRows(s.login, s.vendor_plant_id, now.y).then(() => { answered++; }, (e2) => { throw stopsStep(e2) ? e2 : e; });
        refused.push({ ym, e });
        return 0;
      });
      if (i >= plan.recent) { olderAsked++; olderGot += n; }
    }
    for (const { ym, e } of refused) {
      noteError("totals_month_failed", e, { plant: s.plant, hourly: true });
      months[ym] = 0;
    }
  }
  fixMonths(rows);
  // written only while the plant is read and the claim holds (H8)
  const banked = rows.length || Object.keys(months).length ? await write(s, "totals", { rows, months }) : 0;
  if (s.refused) return { result: "refused" };
  return goOn(more, olderAsked, olderGot) ? { result: "wait", note: "more months of day rows to fetch", banked } : { result: "ok", banked };
}
