// `notify`: builds and sends the emails Supabase Auth doesn't (SOLAR-157, SOLAR-183) and the
// pop-ups (SOLAR-244), from the message outbox (SOLAR-645).
//
// Cron calls notify-email and notify-push (0257), which use the passes exported here. This
// function's own run does all of it in one call: the sweep, alert and billing emails,
// the rest, then the pop-ups.
//
// Events are written to email_queue when their cause happens (poll, triggers, email_sweep);
// msg.outbox holds one row per event and channel (0261-0263), checked again at send time
// (msg.email_guard, msg.push_guard). The old queue path (email_claim, push_claim) is gone (0265).
//
// Nothing is sent unless the NOTIFY_LIVE secret is "1". Otherwise, and with ?dry=1, the run
// writes nothing. ?render=all&plant=<id> returns every template built from that plant's data,
// for checking by eye.
import { db } from "../_shared/db.ts";
import { denyUnlessServer } from "../_shared/server.ts";
import { noteError, reportError, serve, track } from "../_shared/errors.ts";
import {
  accountDeleted, type Email, type History, historySynced, type Period, plantEvent, type PlantEvent, loginEvent,
  REPLY_TO, report, type Report, type Change, senderFor, brandBack, brandDown, welcome, needAHand, addPlantReminder, feedback, APP,
} from "../_shared/email.ts";
import { outboxMail, FROM_BILLING, FROM_HELLO } from "../_shared/email.ts";
import { energyParts } from "../_shared/figures.ts";
import { EMAIL_READY, EMAIL_URL as RESEND_URL, msgKey, type Post, sendEmail as post, sendOutboxOne } from "../_shared/outbox.ts";
export { EMAIL_READY };
import { alertLine, alertPush, brandOf, clock as hhmm, invLabel, lasted, minutesText, mail as accountMail, type MailInput } from "../_shared/text.ts";
import { Pacer, readRate, retryAfterMs } from "../_shared/pace.ts";
import * as webpush from "jsr:@negrel/webpush@0.5.0";

export const LIVE = Deno.env.get("NOTIFY_LIVE") === "1";
// The cron call times out at 55 s; stop taking before that, the rest goes next minute.
export const BUDGET_MS = 40_000;
// The gap before the first reply's rate-limit headers set it (SOLAR-679 F14).
const START_GAP_MS = 550;
// exportVapidKeys() JSON: {publicKey, privateKey} as JWKs. The public half is VAPID_PUBLIC in public/config.js.
export const VAPID_KEYS = Deno.env.get("VAPID_KEYS") ?? "";
// Pop-ups sent at once; a stage change can queue thousands in one minute.
const PUSH_AT_ONCE = 50;

type Plant = { id: number; name: string; tz: string };

export const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b, null, 1), { status, headers: { "Content-Type": "application/json" } });

async function rpc<T>(fn: string, args: Record<string, unknown> = {}): Promise<T> {
  const { data, error } = await db.rpc(fn, args);
  if (error) throw new Error(`${fn}: ${error.message}`);
  return data as T;
}

// ------------------------------------------------------------------- dates

/** Local parts of an instant in a time zone: "2026-10-24", hour, weekday (1 = Monday). */
function local(tz: string, at = new Date()) {
  const p = Object.fromEntries(new Intl.DateTimeFormat("en-GB", {
    timeZone: tz, year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", hourCycle: "h23", weekday: "short",
  }).formatToParts(at).map((x) => [x.type, x.value]));
  return { date: `${p.year}-${p.month}-${p.day}`, hour: Number(p.hour), dow: "MonTueWedThuFriSatSun".indexOf(p.weekday) / 3 + 1 };
}
const addDays = (d: string, n: number) => new Date(Date.parse(d + "T00:00:00Z") + n * 86400e3).toISOString().slice(0, 10);
// en-GB writes "Sept"; the app and the mock write "Sep". Whole word only, so
// "September" stays whole.
const fmtDay = (d: string, o: Intl.DateTimeFormatOptions) =>
  new Intl.DateTimeFormat("en-GB", { timeZone: "UTC", ...o }).format(new Date(d + "T00:00:00Z")).replace(/\bSept\b/, "Sep");
/** "today", or the event's date when it was on another local day ("Tue 21 Oct"). */
function dayOf(epoch: number, tz: string): string {
  const d = local(tz, new Date(epoch * 1000)).date;
  return d === local(tz).date ? "today" : fmtDay(d, { weekday: "short", day: "numeric", month: "short" });
}
/** Battery % at an instant: the newest reading in the 10 minutes before it, as grid_down's
 *  chargePct (0151). Null when none. */
const socAt = (plant: number, at: number) => rpc<number | null>("soc_at", { p_plant: plant, p_at: at });   // R23

// ------------------------------------------------------------------- energy

type DayRow = { period: string; pv_kwh: number | null; load_kwh: number | null; imp_kwh: number | null };
// the screens' day rows with readings, kWh as shown (public.plant_days, SOLAR-715, SOLAR-807);
// months: a row a month
const dayEnergy = (plant: number, from: string, to: string, months = false) =>
  rpc<DayRow[]>("plant_days", { p_plant: plant, p_from: from, p_to: to, p_months: months });
// A span's made, home, bought, independence and saved: the app's figures and formula, from the
// database (plants.period_figures, plants.day_ratios; SOLAR-715), as shown (SOLAR-729).
// saved_rand null with no rate. Best and busiest day (plants.best_day, the app's rule, SOLAR-800), averages and currency: the server's too (SOLAR-807).
type Day = { day: string; kwh: number } | null;
type Span = { made_kwh: number; home_kwh: number; import_kwh: number; independence_pct: number; saved_rand: number | null;
  // SOLAR-976: Exported as shown, Earned at the export rate (null: none), the owner's "Show export" switch (0454)
  export_kwh?: number; earned_rand?: number | null; show_export?: boolean; unit_all?: string;
  currency: string | null; best_day: Day; busiest_day: Day; day_avg_kwh: number | null; month_avg_kwh: number | null; unit: string };
const spanFigures = (plant: number, from: string, to: string) =>
  rpc<Span>("period_figures", { p_plant: plant, p_from: from, p_to: to });

/** One value per day (month) from `from` to `to`; null where the brand had nothing. */
function perDay(rows: DayRow[], from: string, to: string, k: keyof DayRow): (number | null)[] {
  const by = new Map(rows.map((r) => [r.period, r[k] as number | null]));
  const out: (number | null)[] = [];
  for (let d = from; d <= to; d = addDays(d, 1)) out.push(by.get(d) ?? null);
  return out;
}
const named = (d: Day, label: (d: string) => string) => (d ? { label: label(d.day), kwh: d.kwh } : undefined);
// the bar of the day the email names, in the bars from `from` (-1: none among them)
const barOf = (d: Day, from: string, n: number) => {
  const i = d ? Math.round((Date.parse(d.day) - Date.parse(from)) / 86400e3) : -1;
  return i >= 0 && i < n ? i : -1;
};

// off-grid is the plant's answer (plants.now, SOLAR-705 G3), the one the screens show
async function hasGrid(plant: number) {
  const { data: now } = await db.rpc("plant_now_get", { p_plant: plant });
  return (now as any)?.grid?.kind !== "off_grid";
}

/** Up to the 60 days the brand lets us backfill, ending yesterday, from the first day
 *  that has readings. Null when there is no solar in them. */
async function buildHistory(p: Plant): Promise<History | null> {
  const today = local(p.tz).date;
  const to = addDays(today, -1);
  const rows = await dayEnergy(p.id, addDays(today, -60), to);
  if (!rows.length) return null;
  const from = rows.reduce((d, r) => (r.period < d ? r.period : d), to);
  const grid = await hasGrid(p.id);
  const fig = await spanFigures(p.id, addDays(today, -60), to);
  const home = fig.home_kwh, imp = fig.import_kwh;
  const short = (d: string) => fmtDay(d, { day: "numeric", month: "short" });
  const bestDay = named(fig.best_day, short);
  if (!bestDay) return null;
  const daily = perDay(rows, from, to, "pv_kwh");
  return {
    plant: p.name, plantId: p.id, days: Math.round((Date.parse(to) - Date.parse(from)) / 86400e3) + 1, from: short(from), to: short(to),
    daily, best: barOf(fig.best_day, from, daily.length), madeKwh: fig.made_kwh, homeKwh: home,
    independencePct: fig.independence_pct, importKwh: grid ? imp : null,
    bestDay, highestUse: named(fig.busiest_day, short), avgKwh: fig.day_avg_kwh, unit: fig.unit,
  };
}

/** The finished week, month or year before `today`, against the one before it. Null when it has no readings.
 *  Counts every day the plant has data, as the app's periods do: a login linked again partway
 *  through cuts nothing (SOLAR-723). reports_due holds back a plant with too few days of data (SOLAR-725). */
async function buildReport(p: Plant, period: Period, today: string): Promise<Report | null> {
  let from: string, to: string, pFrom: string, pTo: string, label: string, prevLabel: string;
  const [y, m] = today.split("-").map(Number);
  if (period === "week") {
    to = addDays(today, -((new Date(today + "T00:00:00Z").getUTCDay() + 6) % 7 + 1)); from = addDays(to, -6);
    pTo = addDays(from, -1); pFrom = addDays(pTo, -6);
    label = `${fmtDay(from, { day: "numeric", ...(from.slice(5, 7) !== to.slice(5, 7) ? { month: "short" } : {}) })} – ${fmtDay(to, { day: "numeric", month: "short", year: "numeric" })}`;
    prevLabel = "last week";
  } else if (period === "month") {
    from = new Date(Date.UTC(y, m - 2, 1)).toISOString().slice(0, 10); to = addDays(`${today.slice(0, 7)}-01`, -1);
    pFrom = new Date(Date.UTC(y, m - 3, 1)).toISOString().slice(0, 10); pTo = addDays(from, -1);
    label = fmtDay(from, { month: "long", year: "numeric" }); prevLabel = fmtDay(pFrom, { month: "long" });
  } else {
    from = `${y - 1}-01-01`; to = `${y - 1}-12-31`; pFrom = `${y - 2}-01-01`; pTo = `${y - 2}-12-31`;
    label = String(y - 1); prevLabel = String(y - 2);
  }
  const all = await dayEnergy(p.id, pFrom, to);
  const cur = all.filter((r) => r.period >= from);
  const prev = all.filter((r) => r.period <= pTo);
  if (!cur.length) return null;
  const grid = await hasGrid(p.id);
  const fig = await spanFigures(p.id, from, to);
  const made = fig.made_kwh, home = fig.home_kwh, imp = fig.import_kwh;
  const exp = grid && fig.show_export === true;
  const dayLabel = (d: string) => fmtDay(d, period === "week" ? { weekday: "short", day: "numeric", month: "short" } : { day: "numeric", month: "short" });
  const days = perDay(cur, from, to, "pv_kwh");
  let daily: Report["daily"];
  if (period === "year") {
    const months = new Map((await dayEnergy(p.id, from, to, true)).map((r) => [Number(r.period.slice(5, 7)), r.pv_kwh]));
    daily = { from: "Jan", to: "Dec", values: Array.from({ length: 12 }, (_, i) => months.get(i + 1) ?? null), labels: [..."JFMAMJJASOND"] };
  } else {
    const dates = Array.from({ length: days.length }, (_, i) => addDays(from, i));
    daily = {
      from: dayLabel(from), to: dayLabel(to), values: days,
      labels: period === "week" ? dates.map((d) => fmtDay(d, { weekday: "short" })) : dates.map((_, i) => (i % 7 === 0 ? String(i + 1) : "")),
      titles: dates.map((d, i) => `${dayLabel(d)}: ${days[i] == null ? "no data" : energyParts(days[i]).join(" ")}`),
      // the green bar is the best day the email names (plants.best_day, the app's rule; SOLAR-800)
      best: barOf(fig.best_day, from, days.length),
    };
  }
  // each change by the app's rule and function, from the figures as shown (SOLAR-729): none unless
  // every day of both periods has figures (SOLAR-793)
  const t = await rpc<Record<"pv" | "load" | "imp" | "exp" | "earned" | "independence" | "saved", Change | null> | null>("period_trends",
    { p_plant: p.id, p_from: from, p_to: to, p_prev_from: pFrom, p_prev_to: pTo });
  // History that starts after the period starts gets a note (SOLAR-273); a gap after earlier days doesn't.
  const first = cur.reduce((d, r) => (r.period < d ? r.period : d), to);
  return {
    ...(first > from && !prev.length ? { partialFrom: fmtDay(first, { day: "numeric", month: "short" }) } : {}),
    plantId: p.id, period, label, prevLabel, plant: p.name,
    madeKwh: made, homeKwh: home, importKwh: grid ? imp : null,
    // Exported and Earned only with the owner's switch on and a grid, as the app (SOLAR-976)
    exportKwh: exp ? fig.export_kwh ?? 0 : null, earnedRand: exp ? fig.earned_rand ?? null : null,
    independencePct: fig.independence_pct, savedRand: fig.saved_rand, currency: fig.currency,
    change: t ? { made: t.pv, home: t.load, import: t.imp, export: t.exp, earned: t.earned, independence: t.independence, saved: t.saved } : {},
    bestDay: named(fig.best_day, dayLabel), highestUse: named(fig.busiest_day, dayLabel), daily,
    avgKwh: period === "year" ? fig.month_avg_kwh : fig.day_avg_kwh, unit: fig.unit_all ?? fig.unit,
  };
}

/** A report waits while the plant's history is still loading or the user's 60-days
 *  email hasn't gone, so it isn't built from a few days (SOLAR-273). Two days on it
 *  goes anyway: a plant whose history never finishes still gets its reports. */
async function historyPending(row: Row): Promise<boolean> {
  if (!row.user_id || !row.plant_id || local(row.tz).date > addDays(row.data.today, 2)) return false;
  const [{ data: link }, { data: cfg }, open] = await Promise.all([
    db.rpc("plant_link", { p_user: row.user_id, p_plant: row.plant_id }),
    db.rpc("history_jobs", { p_cmd: "loading", p_args: { plant: row.plant_id } }),
    historyOpen(row.user_id, row.plant_id),
  ]);
  // Right after a link the import isn't queued yet and reads as done.
  return (link != null && Date.now() - Date.parse(link.linked_at) < 600e3) || cfg === true || open;
}

/** A report sums the screens' day rows (plants.day_energy): it waits until the job has the
 *  day before the report's day with its last uploads (SOLAR-715). Two days on it goes anyway. */
async function dayRowsPending(row: Row): Promise<boolean> {
  if (!row.plant_id || !row.data.today || local(row.tz).date > addDays(row.data.today, 2)) return false;
  return !(await rpc<boolean>("day_rows_ready", { p_plant: row.plant_id, p_day: addDays(row.data.today, -1) }));
}

/** The plant's 60-days email is still on its way (0263). */
const historyOpen = (user: string, plant: number) => rpc<boolean>("email_history_open", { p_user: user, p_plant: plant });

/** The 60-days email waits for the plant's day totals (plant_energy). Without them
 *  it counts only the 15 days agg_minute covers (SOLAR-522). Two hours after it was
 *  queued it goes anyway. */
export const HISTORY_HOLD_MS = 2 * 3600e3;
export const historyHeld = (dayRows: number, queuedAt: string, now = Date.now()) =>
  dayRows === 0 && now - Date.parse(queuedAt) < HISTORY_HOLD_MS;

async function historyWaits(row: Row): Promise<boolean> {
  const [{ count }, { data: q }] = await Promise.all([
    db.from("plant_energy").select("plant_id", { count: "exact", head: true }).eq("plant_id", row.plant_id).eq("bucket", "day"),
    db.from("email_queue").select("created_at").eq("id", row.id).maybeSingle(),
  ]);
  return !!q && historyHeld(count ?? 0, q.created_at);
}

// The runtime keeps the isolate for this after the response.
const background = (p: Promise<unknown>) => (globalThis as any).EdgeRuntime?.waitUntil?.(p);

/** Asks History for a plant's kWh totals again when its link wrote none (SOLAR-686 H2). */
const resync = (plant: number) => background((async () => {
  const { error } = await db.rpc("history_jobs", { p_cmd: "totals_now", p_args: { plant } });
  if (error) noteError("history_resync_failed", new Error(error.message), { plant, hourly: true });
})());

// ------------------------------------------------------------------- building

export type Row = {
  id: number; user_id: string | null; to_email: string; plant_id: number | null; plant_name: string | null; tz: string;
  kind: string; key: string; data: Record<string, any>; tries: number; switch: string | null; unsub_token: string | null;
  batch_key: string | null;
};

/** The email for one queued row; null = nothing to say (an empty report), skip it. */
export async function build(r: Row): Promise<Email | null> {
  const d = r.data, tz = r.tz;
  const p: Plant = { id: r.plant_id ?? 0, name: r.plant_name || "your plant", tz };
  // the plant's brand, or the default brand's with no plant (msg_email_take, SOLAR-731)
  const brand = brandOf(d);
  const ev = (e: PlantEvent, at: number | null) => plantEvent(p.name, p.id, brand, e, at == null ? "today" : dayOf(at, tz));
  // the plant's inverters, read once when an alert names one
  let invList: Promise<{ sn: string; name: string; last_dev: number | null }[]> | null = null;
  const invs = () => invList ??= rpc<{ sn: string; name: string; last_dev: number | null }[]>("email_plant_inverters", { p_plant: p.id });
  // SOLAR-975: an inverter as emails name it, its app name and its serial: "Inverter 2 (2508290476)";
  // a name that holds its serial already, or one no longer on the plant, stays as it is
  const snName = (name: string, sn?: string) => sn && !name.includes(sn) ? `${name} (${sn})` : name;
  // sn: the serial the alert's key holds; else the one inverter by that name (two of one name: none)
  const withSn = async (name: string | null | undefined, sn?: string | null): Promise<string | undefined> => {
    if (!name) return undefined;
    const by = (await invs()).filter((i) => i.name === name);
    return snName(name, sn || (by.length === 1 ? by[0].sn : undefined));
  };
  // string_dead|string_back:<plant>:<sn>:<no>:..., logger_back:<plant>:<sn>:<last_dev> (a whole plant's has no sn)
  const keySn = () => { const k = String(r.key).split(":"); return k.length >= 4 ? k[2] : undefined; };
  if (d.billing) {
    const m = accountMail({ ...d, key: r.kind } as MailInput);
    return m && outboxMail(m, unsubUrl(r));
  }
  switch (r.kind) {
    case "grid_down": return ev({ kind: "grid_down", at: hhmm(d.since, tz), from: d.from == null ? undefined : hhmm(d.from, tz), chargePct: d.chargePct ?? undefined }, d.since);
    case "grid_back": return ev({ kind: "grid_back", since: hhmm(d.since, tz), sinceDay: dayOf(d.since, tz), at: hhmm(d.at, tz), lasted: lasted(d.since, d.at),
      chargePct: (await socAt(p.id, d.at)) ?? undefined }, d.at);
    case "batt_hot":
      // Counted only when the email goes: a 30-day scan, not one per minute while it stays hot.
      return ev({ kind: "batt_hot", at: hhmm(d.at, tz), tempC: d.tempC, limitC: d.limitC, hotDays: await rpc<number>("email_hot_days", { p_plant: p.id }) }, d.at);
    // Kept in the app's bell, no email (SOLAR-415).
    case "batt_hot_back": case "bank_drift_back": return null;
    case "bank_drift": return ev({ kind: "bank_drift", banks: await Promise.all((d.banks ?? []).map(async (b: { name: string; chargePct: number }) =>
      ({ ...b, name: (await withSn(b.name)) ?? b.name }))) }, null);
    case "battery_low": return ev({ kind: "battery_low", at: hhmm(d.at, tz), chargePct: d.chargePct, levelPct: d.levelPct,
      reservePct: d.reservePct ?? undefined, left: d.toEmpty == null ? undefined : minutesText(d.toEmpty) }, d.at);
    case "string_back": return ev({ kind: "string_back", string: d.string, inverter: await withSn(invLabel(d.inverter), keySn()), since: hhmm(d.since, tz), sinceDay: dayOf(d.since, tz), at: hhmm(d.at, tz), lasted: lasted(d.since, d.at) }, d.at);
    case "string_dead": return ev({ kind: "string_dead", string: d.string, inverter: await withSn(invLabel(d.inverter), keySn()), since: hhmm(d.since, tz) }, d.since);
    case "logger_stale": {
      // Every inverter by its name in the app with its last reading, so the owner sees which one
      // stopped (SOLAR-415, 0162, SOLAR-937). The whole plant's alert shows each one's own last time.
      const list = await invs();
      const stale = d.inverter ? String(r.key).split(":").slice(2, -1).join(":") : null; // logger_stale:<plant>:<sn>:<last_dev>
      // One stopped: the others send ("null"). The whole plant stopped: each its own last time.
      // the one that stopped by the name the alert holds, as in the list and its Readings back (SOLAR-560)
      return ev({ kind: "logger_stale", since: hhmm(d.since, tz), inverter: stale ? await withSn(invLabel(d.inverter), stale) : undefined,
        inverters: list.map((i) => ({ name: snName(i.name, i.sn),
          last: stale ? (i.sn === stale ? hhmm(d.since, tz) : null) : `${hhmm(i.last_dev ?? d.since, tz)} ${dayOf(i.last_dev ?? d.since, tz)}` })) }, d.since);
    }
    case "logger_back": {
      return ev({ kind: "logger_back", since: hhmm(d.since, tz), sinceDay: dayOf(d.since, tz), at: hhmm(d.at, tz), lasted: lasted(d.since, d.at),
        inverter: await withSn(invLabel(d.inverter), d.inverter ? keySn() : null) }, d.at);
    }
    // one email per login, naming it and every plant on it (0158); old rows have neither
    case "needs_relink": return loginEvent({ kind: "needs_relink", plants: d.plants ?? (r.plant_name ? [r.plant_name] : []),
      at: d.since == null ? undefined : hhmm(d.since, tz) }, p.id, brand, d.since == null ? "today" : dayOf(d.since, tz));
    case "relinked": return loginEvent({ kind: "relinked", plants: d.plants ?? [], since: d.since == null ? undefined : hhmm(d.since, tz), sinceDay: d.since == null ? undefined : dayOf(d.since, tz), at: hhmm(d.at, tz),
      lasted: lasted(d.since, d.at), login: d.login ?? undefined, plant: d.plant ?? undefined }, p.id, brand, dayOf(d.at, tz));
    case "share_removed": return loginEvent({ kind: "share_removed", plants: d.plants ?? [] }, p.id, brand);
    case "plant_off_login": return loginEvent({ kind: "plant_off_login", plants: d.plants ?? [], login: d.login ?? undefined }, p.id, brand);
    case "share_down": return loginEvent({ kind: "share_down", plants: d.plants ?? [], at: hhmm(d.since, tz) }, p.id, brand, dayOf(d.since, tz));
    case "share_back": return loginEvent({ kind: "share_back", plants: d.plants ?? [], since: hhmm(d.since, tz), sinceDay: dayOf(d.since, tz), at: hhmm(d.at, tz),
      lasted: lasted(d.since, d.at) }, p.id, brand, dayOf(d.at, tz));
    case "brand_down": return brandDown(p.name, p.id, brand, hhmm(d.since, tz), dayOf(d.since, tz));
    case "brand_back": return brandBack(p.name, p.id, brand, hhmm(d.since, tz), hhmm(d.at, tz), lasted(d.since, d.at), dayOf(d.at, tz), dayOf(d.since, tz));
    case "welcome": return welcome(brand);
    case "history": { const h = await buildHistory(p); return h && historySynced(h); }
    case "report_week": case "report_month": case "report_year": {
      const rep = await buildReport(p, r.kind.slice(7) as Period, d.today);
      return rep && report(rep);
    }
    case "account_deleted": return accountDeleted(r.to_email);
    case "need_a_hand": return needAHand(brand, d.choose === true);
    case "add_plant_reminder": return addPlantReminder(brand);
    case "feedback":
      return feedback({ email: String(d.email ?? ""), message: String(d.message ?? ""), page: String(d.page ?? ""),
        version: String(d.version ?? ""), user: String(d.user ?? ""), image: !!d.image });
  }
  throw new Error(`unknown kind ${r.kind}`);
}

// ------------------------------------------------------------------- sending

// Resend: 400 and 422 are the email itself (bad address, bad field), so it will
// never pass. Anything else (429, 5xx, a network failure, and our own 401/403/404
// from a bad key or address) is tried again.
const refused = (status: number) => status === 400 || status === 422;

// Feedback (SOLAR-428): a reply goes to the user who sent it, with their screenshot attached.
type Out = { row: Row; mail: Email };
const fb = (o: Out) => o.row.kind === "feedback";
// A billing reminder (free week, history delete) carries the reminders switch's page, one click (SOLAR-569).
const unsubUrl = (r: Row) => r.data.reminder && r.unsub_token ? `${APP}/unsubscribe.html?t=${r.unsub_token}&k=reminders` : undefined;
const payload = (o: Out) => {
  const d = o.row.data, unsub = unsubUrl(o.row);
  return { from: d.billing ? (d.reminder ? FROM_HELLO : FROM_BILLING) : senderFor(o.row.kind),
           reply_to: fb(o) && d.email ? d.email : REPLY_TO, to: [o.row.to_email],
           subject: o.mail.subject, html: o.mail.html, text: o.mail.text,
           ...(fb(o) && d.image ? { attachments: [{ filename: "screenshot.jpg", content: d.image }] } : {}),
           ...(unsub ? { headers: { "List-Unsubscribe": `<${unsub}>`, "List-Unsubscribe-Post": "List-Unsubscribe=One-Click" } } : {}) };
};

// Resend allows a few calls a second; batches of up to 100 keep a burst inside it. One pace
// for every Resend call in a run; a 429 holds them all until its Retry-After (SOLAR-645).
const pacer = new Pacer(START_GAP_MS);

/** One call under the run's pace: each reply's rate-limit headers set the gap to the next
 *  call (F14); a 429 holds every lane until its Retry-After. */
async function paced(postFn: Post, url: string, o: { id: number; payload: unknown }, key: string) {
  const out = await sendOutboxOne(postFn, url, o, key);
  pacer.learn(out.rate);
  if (out.status === 429) pacer.hold(out.retryAfter);
  return out;
}

// ------------------------------------------------------------------- pop-ups

// The database sends an alert's facts and the words come from text.ts (SOLAR-645, 0264):
// data, created (epoch s), tz, the plant's name and how many plants the user has.
export type PopupFacts = {
  kind: string; data: Record<string, any> | null; created: number; tz: string; plant_name?: string | null; plants?: number;
};
/** A pop-up's title, body, and the page and day a tap opens. */
export function popup(r: PopupFacts): { title: string | null; body: string | null } {
  const t = alertLine({ kind: r.kind, data: r.data, created: Number(r.created), tz: r.tz });
  if (!t) return { title: null, body: null };
  return alertPush(r.kind, t, r.plant_name ?? null, Number(r.plants ?? 1), brandOf(r.data));
}

let pushServer: Promise<webpush.ApplicationServer> | null = null;
// A key that fails to load is tried again next run, not kept as a failure.
const server = () => pushServer ??= webpush.importVapidKeys(JSON.parse(VAPID_KEYS)).then((vapidKeys) =>
  webpush.ApplicationServer.new({ contactInformation: "mailto:hello@princesolarhub.co.za", vapidKeys }))
  .catch((e) => { pushServer = null; throw e; });

// The push services browsers issue addresses on; the same test as push_subs_endpoint_ok (0194).
const PUSH_HOST =
  /^https:\/\/(fcm\.googleapis\.com|updates\.push\.services\.mozilla\.com|[a-z0-9-]+\.push\.apple\.com|[a-z0-9.-]+\.notify\.windows\.com)\/\S+$/;

// Pop-ups (SOLAR-645 step 3, 0261): msg_push_take hands over one send per
// device under a claim; msg_push_done takes each push service status back. The database
// decides from it: 2xx sent, 404/410 device removed, 429/5xx/0 tried again inside the hour.
export type PushSend = PopupFacts & {
  id: number; claim: string; event_id: number; plant_id: number; endpoint: string; p256dh: string; auth: string;
};
export type PushResult = { id: number; code: number; retry_s?: number; error?: string };
type Deliver = (s: PushSend, msg: string) => Promise<unknown>;

const deliver: Deliver = async (s, msg) =>
  (await server()).subscribe({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } })
    .pushTextMessage(msg, { ttl: 3600, urgency: webpush.Urgency.High });

/** One send: the push service's status (0 = no answer), and its Retry-After in seconds. */
export async function pushSend(s: PushSend, send: Deliver = deliver): Promise<PushResult> {
  if (!PUSH_HOST.test(s.endpoint)) return { id: s.id, code: 410, error: "bad address" };
  const w = popup(s);
  const msg = JSON.stringify({
    // no line: no body at all, or the phone shows "null" (SOLAR-727)
    title: w.title, body: w.body ?? undefined, tag: `${s.plant_id}:${s.kind === "relinked" ? "needs" : s.kind.split("_")[0]}`,
    // a tap opens the app on Live and marks it read; no page of its own (SOLAR-727)
    data: { id: s.event_id },
  });
  try {
    await send(s, msg);
    return { id: s.id, code: 201 };
  } catch (e) {
    if (!(e instanceof webpush.PushMessageError)) {
      noteError("push_failed", e, { plant: s.plant_id, hourly: true });
      return { id: s.id, code: 0, error: String(e instanceof Error ? e.message : e).slice(0, 200) };
    }
    const code = e.response.status;
    if (code !== 404 && code !== 410) {
      noteError("push_failed", new Error(`push service ${code}`), { plant: s.plant_id, hourly: true });
    }
    const after = e.response.headers.get("retry-after");
    return { id: s.id, code, error: `push service ${code}`,
             ...(after ? { retry_s: Math.ceil(retryAfterMs(after, Date.now()) / 1000) } : {}) };
  }
}

type Rpc = <T>(fn: string, args?: Record<string, unknown>) => Promise<T>;
export async function outboxPushPass(deadline: number, call: Rpc = rpc, send: Deliver = deliver) {
  const count = { ok: 0, gone: 0, again: 0, failed: 0 };
  if (send === deliver) await server();   // bad keys stop here, before anything is leased
  while (Date.now() < deadline) {
    const rows = await call<PushSend[]>("msg_push_take", { p_limit: 200 });
    if (!rows.length) break;
    const res: PushResult[] = [];
    for (let i = 0; i < rows.length; i += PUSH_AT_ONCE) {
      res.push(...await Promise.all(rows.slice(i, i + PUSH_AT_ONCE).map((s) => pushSend(s, send))));
    }
    for (const r of res) {
      const k = r.code >= 200 && r.code < 300 ? "ok" : r.code === 404 || r.code === 410 ? "gone"
        : r.code === 0 || r.code === 429 || r.code >= 500 ? "again" : "failed";
      count[k]++;
    }
    await call("msg_push_done", { p_claim: rows[0].claim, p_results: res });
  }
  return count;
}

// ------------------------------------------------------------------- emails, outbox (SOLAR-645 steps 4, 5)

// msg_email_take (0262) leases due rows of one lane under one claim, after the guard at send
// time, with the event row's fields; the email is built by build(). Up to
// 100 go in one Resend batch call, its key saved on the rows first (msg_email_bind): a retry
// after a lost answer, or after this worker died, sends the same rows under the same key, and
// Resend answers from the first send. A row alone goes in its own call under ms-<id>; feedback
// always goes alone (Resend's batch call takes no attachment). msg_email_done takes each answer
// back; the database decides from it.
// Bulk (SOLAR-645 step 5, 0263): the holds come first (bulkHold): a hold hands the
// row back for a while, the try given back, without building it.
export type MsgEmail = {
  id: number; claim: string; tries: number; batch_key: string | null; event_id: number; user_id: string | null;
  to_email: string; plant_id: number | null; plant_name: string | null; tz: string; kind: string; key: string;
  data: Record<string, any>; unsub_token?: string | null;
};
export type MsgResult = {
  id: number; code?: number; retry_s?: number; error?: string; untried?: boolean; skip?: string; keep?: boolean;
  hold_s?: number;
};
/** Why an email waits before it is built: back in hold_s seconds. null: build it now. */
export type Hold = (row: Row) => Promise<{ hold_s: number; error: string } | null>;
const MSG_BATCH = 100;
let msgMissingNoted = false;
/** The RPC isn't there yet: the functions went out before the migration. */
export const missingRpc = (e: unknown) => /Could not find the function|PGRST202/.test(String((e as Error)?.message ?? e));

type Built = { m: MsgEmail; row: Row; mail: Email };
type Ctx = {
  stop: boolean; deadline: number; call: Rpc; postFn: Post; make: (r: Row) => Promise<Email | null>; newKey: () => string;
  hold: Hold;
};

const rowOf = (m: MsgEmail): Row => ({ id: m.event_id, user_id: m.user_id, to_email: m.to_email, plant_id: m.plant_id,
  plant_name: m.plant_name, tz: m.tz, kind: m.kind, key: m.key, data: m.data ?? {}, tries: m.tries, switch: null,
  unsub_token: m.unsub_token ?? null, batch_key: null });

/** The holds: a report waits for its plant's history (SOLAR-273); the
 *  60-days email waits for the day totals, and each check runs the day sync again (SOLAR-522). */
export const bulkHold: Hold = async (row) => {
  if (row.kind.startsWith("report_") && await historyPending(row)) {
    return { hold_s: 600, error: "waits for history" };
  }
  if (row.kind.startsWith("report_") && await dayRowsPending(row)) {
    return { hold_s: 600, error: "waits for day rows" };
  }
  if (row.kind === "history" && row.plant_id && await historyWaits(row)) {
    resync(row.plant_id);
    return { hold_s: 600, error: "waits for day totals" };
  }
  return null;
};

/** One Resend answer for the rows of one call (paced() has held the pace on a 429). Resend in trouble (not a
 *  refusal, nor a 409 still in progress) stops the pass. keep: the call may have gone. */
function answer(ctx: Ctx, ids: number[], out: Awaited<ReturnType<Post>>, keep: boolean, what: string,
                user: string | null = null): MsgResult[] {
  if (!out.error) return ids.map((id) => ({ id, code: out.status }));
  if (out.status === 429) noteError("mail_service_429", new Error(out.error), { hourly: true });
  else if (refused(out.status)) noteError("email_failed", new Error(`${what}: ${out.error}`), { user, hourly: true });
  else noteError(`mail_service_${out.status || "network"}`, new Error(out.error), { hourly: true });
  if (!refused(out.status) && out.status !== 409) ctx.stop = true;
  const retry_s = out.retryAfter ? Math.ceil(retryAfterMs(out.retryAfter, Date.now()) / 1000) : undefined;
  return ids.map((id) => ({ id, code: out.status, error: out.error, ...(retry_s !== undefined ? { retry_s } : {}),
                            ...(keep ? { keep: true } : {}) }));
}

/** One email call for one row under `key`. keep: the row stays bound to its key. */
async function sendOne(ctx: Ctx, b: Built, key: string, keep: boolean): Promise<MsgResult> {
  if (ctx.stop || !await pacer.slot(ctx.deadline)) { ctx.stop = true; return { id: b.m.id, untried: true, ...(keep ? { keep: true } : {}) }; }
  const out = await paced(ctx.postFn, RESEND_URL, { id: b.m.id, payload: payload(b) }, key);
  return answer(ctx, [b.m.id], out, keep, `${b.m.kind} outbox ${b.m.id}`, b.m.user_id)[0];
}

/** A row alone, under ms-<id>, saved on the row first (SOLAR-682): a retry after a lost
 *  answer goes alone under it again, never in a batch under another key. from: the batch key
 *  it held, when that batch was refused and so none of it went. */
async function sendAlone(ctx: Ctx, b: Built, from: string | null = null): Promise<MsgResult> {
  try {
    await ctx.call("msg_email_bind", { p_claim: b.m.claim, p_key: msgKey(b.m.id), p_ids: [b.m.id], ...(from ? { p_from: from } : {}) });
  } catch (e) {
    noteError("msg_email_bind_failed", e, { hourly: true });
    return { id: b.m.id, untried: true };
  }
  return sendOne(ctx, b, msgKey(b.m.id), true);
}

/** One group: new rows (key null), or rows bound to `key` by an earlier call. A bound row
 *  only ever goes under its key, alone or with what is left of its group: Resend answers from
 *  the first send if it reached it (a smaller body gets 409 invalid_idempotent_request,
 *  counted as sent), else it is a first send. Holds are for new rows only: a bound row's call
 *  may have gone. */
async function sendGroup(ctx: Ctx, g: MsgEmail[], key: string | null): Promise<MsgResult[]> {
  const bound = key !== null;
  const back = (ms: MsgEmail[]) => ms.map((m) => ({ id: m.id, untried: true, ...(bound ? { keep: true } : {}) }));
  if (ctx.stop || Date.now() > ctx.deadline) return back(g);
  const res: MsgResult[] = [], built: Built[] = [];
  for (const m of g) {
    // reports cost several reads each: a new row not built in time goes back untouched
    if (!bound && Date.now() > ctx.deadline) { res.push(...back([m])); continue; }
    const row = rowOf(m);
    let mail: Email | null;
    try {
      const held = bound ? null : await ctx.hold(row);
      if (held) { res.push({ id: m.id, ...held }); continue; }
      mail = await ctx.make(row);
    } catch (e) {
      noteError("email_build_failed", e, { user: m.user_id, hourly: true });
      const error = `build: ${e instanceof Error ? e.message : e}`.slice(0, 200);
      // tried again later; a bound row keeps its key and goes under it then
      res.push({ id: m.id, code: 0, error, ...(bound ? { keep: true } : {}) });
      continue;
    }
    // History waits for the day sync to land: again in an hour, until its expiry. Anything
    // else with nothing to say (an empty report) is final.
    if (!mail && m.kind === "history" && !bound) { res.push({ id: m.id, hold_s: 3600, error: "nothing to say yet" }); continue; }
    if (!mail) { res.push({ id: m.id, skip: "nothing to say" }); continue; }
    built.push({ m, row, mail });
  }
  if (!built.length) return res;
  if (Date.now() > ctx.deadline) return [...res, ...back(built.map((b) => b.m))];
  // a row bound to its own key (ms-<id>, or ob-<id> from the old billing outbox) goes alone under
  // it; a batch's rows go again in a batch call under the batch's key, never under ms-<id>
  if (bound && !key!.startsWith("mb-")) {
    const one: MsgResult[] = [];
    for (const b of built) one.push(await sendOne(ctx, b, key!, true));
    return [...res, ...one];
  }
  if (!bound && built.length === 1) return [...res, await sendAlone(ctx, built[0])];
  if (!await pacer.slot(ctx.deadline)) { ctx.stop = true; return [...res, ...back(built.map((b) => b.m))]; }
  const ids = built.map((b) => b.m.id);
  const k = key ?? ctx.newKey();
  if (!bound) {
    try {
      await ctx.call("msg_email_bind", { p_claim: g[0].claim, p_key: k, p_ids: ids });
    } catch (e) {
      noteError("msg_email_bind_failed", e, { hourly: true });
      return [...res, ...back(built.map((b) => b.m))];
    }
  }
  const out = await paced(ctx.postFn, `${RESEND_URL}/batch`, { id: ids[0], payload: built.map(payload) }, k);
  // Refused: Resend sent none of them. Each alone, so a bad address fails only itself.
  if (refused(out.status)) {
    const one: MsgResult[] = [];
    for (const b of built) one.push(await sendAlone(ctx, b, k));
    return [...res, ...one];
  }
  return [...res, ...answer(ctx, ids, out, true, `batch ${k}`)];
}

const newBatchKey = () => `mb-${crypto.randomUUID()}`;
export async function msgEmailPass(until: number, deadline = until, call: Rpc = rpc, postFn: Post = post,
                                   make: (r: Row) => Promise<Email | null> = build, newKey = newBatchKey,
                                   lane: "urgent" | "bulk" = "urgent", hold: Hold = bulkHold) {
  const count = { sent: 0, again: 0, failed: 0, dropped: 0, held: 0 };
  const ctx: Ctx = { stop: false, deadline, call, postFn, make, newKey, hold };
  while (Date.now() < until) {
    let rows: MsgEmail[];
    try {
      rows = await call<MsgEmail[]>("msg_email_take", { p_limit: MSG_BATCH, p_lane: lane });
    } catch (e) {
      if (!missingRpc(e)) throw e;
      if (!msgMissingNoted) noteError("msg_email_take_missing", e, { hourly: true });
      msgMissingNoted = true;
      return { ...count, missing: true };
    }
    if (!rows.length) break;
    // rows bound to a key go again together; feedback alone; new rows in calls of up to 100
    const groups = new Map<string, MsgEmail[]>(), fresh: MsgEmail[] = [], alone: MsgEmail[] = [];
    for (const m of rows) {
      if (m.batch_key) groups.set(m.batch_key, [...(groups.get(m.batch_key) ?? []), m]);
      else (m.kind === "feedback" ? alone : fresh).push(m);
    }
    const res: MsgResult[] = [];
    for (const [key, g] of groups) res.push(...await sendGroup(ctx, g, key));
    for (const m of alone) res.push(...await sendGroup(ctx, [m], null));
    for (let i = 0; i < fresh.length; i += MSG_BATCH) res.push(...await sendGroup(ctx, fresh.slice(i, i + MSG_BATCH), null));
    await call("msg_email_done", { p_claim: rows[0].claim, p_results: res });
    for (const r of res) {
      const c = r.code ?? 0;
      const k = r.untried ? "again" : r.hold_s ? "held" : r.skip ? "dropped" : c >= 200 && c < 300 ? "sent" : refused(c) ? "failed" : "again";
      count[k]++;
      // after the answer is saved: a lost event costs a count, never a second email
      const m = k === "sent" ? rows.find((x) => x.id === r.id) : undefined;
      if (m) await trackSent(rowOf(m)).catch(() => {});
    }
    if (ctx.stop) break;
  }
  return count;
}

/** The bulk lane (0263): welcome, reports, history, feedback, ... */
export const msgBulkPass = (until: number, deadline = until) =>
  msgEmailPass(until, deadline, rpc, post, build, newBatchKey, "bulk", bulkHold);

/** SOLAR-328: counted once an email has gone, by user id only, keyed on its event row. */
export async function trackSent(row: Row, send = track) {
  if (!row.user_id) return;
  const id = String(row.id), at = new Date().toISOString();
  if (row.data.billing) await send("account_email_sent_done", row.user_id, `msg:${id}`, at, { kind: row.kind });
  // SOLAR-319
  if (row.kind === "need_a_hand") await send("need_a_hand_email_sent_done", row.user_id, id, at, { choose: row.data?.choose === true });
  // SOLAR-474
  if (row.kind === "add_plant_reminder") await send("add_plant_reminder_email_sent_done", row.user_id, id, at, {});
}

/** What only the clock can tell: no readings, the brand down, reports. */
export const sweep = async () => {
  const billing = await rpc("billing_jobs", { p_cmd: "outbox_sweep" }).catch((e) => {
    noteError("outbox_sweep_failed", e, { hourly: true });
    return { error: String(e?.message ?? e) };
  });
  const alerts = await rpc<Record<string, unknown>>("email_sweep").catch((e) => {
    noteError("email_sweep_failed", e, { hourly: true });
    return { error: String(e?.message ?? e) };
  });
  return { alerts, billing };
};

// All of notify-email and notify-push in one call (the cron job until 0257).
async function run(dry: boolean, push: boolean) {
  const started = Date.now();
  // The cron call times out at 55 s.
  const pushes = () => push ? outboxPushPass(started + 50_000).catch((e) => {
    noteError("push_outbox_failed", e, { hourly: true });
    return { error: String(e?.message ?? e) };
  }) : null;
  // pop-ups don't need Resend: they go in an email dry run too, as notify-push's do
  if (dry) return { live: false, pushed: await pushes() };
  const swept = await sweep();
  const alerts = await msgEmailPass(started + BUDGET_MS, started + BUDGET_MS + 5_000).catch((e) => {
    noteError("msg_email_pass_failed", e, { hourly: true });
    return { error: String(e?.message ?? e) };
  });
  const bulk = await msgBulkPass(started + BUDGET_MS + 5_000).catch((e) => {
    noteError("msg_email_bulk_failed", e, { hourly: true });
    return { error: String(e?.message ?? e) };
  });
  return { live: true, swept, alerts, bulk, pushed: await pushes() };
}

// Every template from one plant's real numbers; event values are samples.
async function renderAll(plantId: number, today?: string) {
  const { data: pu } = await db.rpc("plant_link", { p_user: null, p_plant: plantId });
  if (!pu) throw new Error(`no users on plant ${plantId}`);
  const p: Plant = { id: plantId, name: pu.plant_name || "your plant", tz: await rpc<string>("plant_tz", { p_plant: plantId }) };
  // the plant's brand as its answer names it (plants.now)
  const brand = brandOf({ brandName: (await rpc<any>("plant_now_get", { p_plant: plantId }))?.brand });
  const now = Math.floor(Date.now() / 1000);
  const out: Record<string, Email> = { welcome: welcome(brand), "need-a-hand-choose": needAHand(brand, true), "add-plant-reminder": addPlantReminder(brand), "account-deleted": accountDeleted("you@example.com") };
  const h = await buildHistory(p);
  if (h) out["history-synced"] = historySynced(h);
  today ??= local(p.tz).date;
  for (const period of ["week", "month", "year"] as Period[]) {
    const r = await buildReport(p, period, today);
    if (r) out[`report-${period}`] = report(r);
  }
  out["brand-down"] = brandDown(p.name, p.id, brand, hhmm(now - 1500, p.tz));
  out["brand-back"] = brandBack(p.name, p.id, brand, hhmm(now - 1500, p.tz), hhmm(now, p.tz), lasted(now - 1500, now));
  const ev: [string, PlantEvent][] = [
    ["grid-down", { kind: "grid_down", at: hhmm(now - 240, p.tz), chargePct: 62 }],
    ["grid-down-in-gap", { kind: "grid_down", from: hhmm(now - 3720, p.tz), at: hhmm(now - 240, p.tz), chargePct: 62 }],
    ["grid-back", { kind: "grid_back", since: hhmm(now - 5580, p.tz), at: hhmm(now, p.tz), lasted: lasted(now - 5580, now), chargePct: 41 }],
    ["battery-hot", { kind: "batt_hot", at: hhmm(now, p.tz), tempC: 47, limitC: 45, hotDays: 3 }],
    ["battery-low", { kind: "battery_low", at: hhmm(now, p.tz), chargePct: 28, levelPct: 30, reservePct: 20, left: "1h 40m" }],
    ["batteries-uneven", { kind: "bank_drift", banks: [{ name: "Inverter 1", chargePct: 72 }, { name: "Inverter 2", chargePct: 60 }] }],
    ["panels-stopped", { kind: "string_dead", string: "String 3", inverter: "Inverter 1", since: hhmm(now - 1200, p.tz) }],
    ["panels-back", { kind: "string_back", string: "String 3", inverter: "Inverter 1", since: hhmm(now - 7800, p.tz), at: hhmm(now, p.tz), lasted: lasted(now - 7800, now) }],
    ["no-readings", { kind: "logger_stale", since: hhmm(now - 1200, p.tz) }],
    ["readings-back", { kind: "logger_back", since: hhmm(now - 6420, p.tz), at: hhmm(now, p.tz), lasted: lasted(now - 6420, now) }],
    ["inverter-no-readings", { kind: "logger_stale", since: hhmm(now - 1200, p.tz), inverter: "Inverter 2",
      inverters: [{ name: "Inverter 1", last: null }, { name: "Inverter 2", last: hhmm(now - 1200, p.tz) }] }],
  ];
  for (const [name, e] of ev) out[name] = plantEvent(p.name, p.id, brand, e);
  out["reconnect"] = loginEvent({ kind: "needs_relink", plants: [p.name, "Second plant"], at: hhmm(now - 1500, p.tz) }, p.id, brand);
  out["reconnected"] = loginEvent({ kind: "relinked", plants: [p.name, "Second plant"], since: hhmm(now - 7500, p.tz), at: hhmm(now, p.tz), lasted: lasted(now - 7500, now), login: "you@example.com", plant: p.name }, p.id, brand);
  out["sharing-stopped"] = loginEvent({ kind: "share_removed", plants: [p.name] }, p.id, brand);
  out["plant-off-login"] = loginEvent({ kind: "plant_off_login", plants: [p.name], login: "you@example.com" }, p.id, brand);
  out["share-no-readings"] = loginEvent({ kind: "share_down", plants: [p.name], at: hhmm(now - 1500, p.tz) }, p.id, brand);
  out["share-readings-back"] = loginEvent({ kind: "share_back", plants: [p.name], since: hhmm(now - 7500, p.tz), at: hhmm(now, p.tz), lasted: lasted(now - 7500, now) }, p.id, brand);
  return out;
}

if (import.meta.main) serve("notify", async (req) => {
  const denied = denyUnlessServer(req);
  if (denied) return denied;
  const url = new URL(req.url);
  try {
    if (url.searchParams.get("render") === "all") return json(await renderAll(Number(url.searchParams.get("plant")), url.searchParams.get("today") ?? undefined));
    const dryParam = url.searchParams.get("dry") === "1";
    const dry = !LIVE || !EMAIL_READY || dryParam;
    return json(await run(dry, !!VAPID_KEYS && LIVE && !dryParam));
  } catch (e) {
    await reportError("notify", e);
    console.error("notify failed:", e);
    return json({ error: String(e instanceof Error ? e.message : e) }, 500);
  }
});
