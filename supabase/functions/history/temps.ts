// Today's inverter temperatures (SOLAR-398), moved here from the reader's side jobs (SOLAR-686
// H12): each inverter's day so far once in 30 minutes (SOLAR-790 item 14), on its own minute,
// through the login that reads the plant now; and today's grid Hz once an hour (it only ran in
// recover before). Its calls fall in the side-job window (side_window.ts).
import { rpc } from "../_shared/db.ts";
import { type Account, brandOf, faultOf, type InverterInfo, saveAllCalls } from "../_shared/brands/index.ts";
import { accountFailed } from "../_shared/poller.ts";
import { pollJobs } from "../_shared/plants.ts";
import { dayClock, localDate } from "../_shared/localtime.ts";
import { noteError } from "../_shared/errors.ts";
import { PastCallWindow } from "../_shared/side_window.ts";

export const TEMP_EVERY_MIN = 30;
export const tempMinute = (sn: string) => [...sn].reduce((h, c) => h + c.charCodeAt(0), 0) % TEMP_EVERY_MIN;
const IN_FLIGHT = 10;

async function pool<T>(n: number, items: T[], work: (t: T) => Promise<void>) {
  let i = 0;
  await Promise.all(Array.from({ length: Math.min(n, items.length) }, async () => {
    while (i < items.length) await work(items[i++]);
  }));
}

const bank = async (inv: InverterInfo, version: number | null, rows: Record<string, unknown>[]) =>
  rows.length ? Number(await rpc("q_insert_inverter_history_v2", { p_plant: inv.plantId, p_version: version, p_sn: inv.sn, p_rows: rows }) ?? 0) : 0;

/** One minute's turn. `until`: the side-job window's end (side_window.ts); no call starts after it. */
export async function runTemps(ts: number, until?: number) {
  const out = { inverters: 0, rows: 0, gridHz: 0, failed: 0, cut: 0 };
  const minute = Math.floor(ts / 60);
  const dead = new Set<string>();   // a refused login is marked once a run, however many inverters fail (SOLAR-701)
  try {
    const jobs = await pollJobs(0, 1);
    const jobOf = new Map(jobs.map((j) => [j.plantId, j]));
    for (const j of jobs) j.account.callUntil = until;
    const accs = new Map<string, Account>(jobs.map((j) => [j.account.id, j.account]));
    const rows = (await rpc<any[]>("inverters_cached_many", { p_accounts: [...accs.keys()] })) ?? [];
    // a logger that sent something new in the last two minutes: its day so far is worth one call,
    // once, through the login that reads the plant now
    const seen = new Set<string>();
    const due = rows.filter((r) => tempMinute(r.sn) === minute % TEMP_EVERY_MIN && jobOf.has(Number(r.plant_id))
      && jobOf.get(Number(r.plant_id))!.account.id === r.account_id
      && r.last_reading && r.last_reading.carried === false && Number(r.last_reading.ts) >= ts - 120
      && !seen.has(r.sn) && seen.add(r.sn));
    await pool(IN_FLIGHT, due, async (r) => {
      const job = jobOf.get(Number(r.plant_id))!;
      const acc = accs.get(r.account_id) ?? job.account;
      const inv: InverterInfo = { sn: r.sn, plantId: Number(r.plant_id) };
      const b = brandOf(acc.brand);
      try {
        out.rows += await bank(inv, job.version, await b.todayTemps(inv, acc, job.timezone));
        out.inverters++;
        // the first turn of each hour also takes today's grid Hz (one call)
        if (minute % 60 < TEMP_EVERY_MIN) {
          const day = localDate(job.timezone);
          const x = await b.history.inverterExtras(acc, inv.sn, day, true);
          out.gridHz += await bank(inv, job.version, b.history.historyRows(x, dayClock(job.timezone, day)));
          if (x.failed?.length) {
            out.failed++;
            noteError("grid_hz_failed", new Error(`${inv.sn}: ${x.failed.join("; ")}`), { plant: inv.plantId!, hourly: true });
          }
        }
      } catch (e) {
        // the window ended first: this inverter waits for its next turn
        if (e instanceof PastCallWindow) { out.cut++; return; }
        out.failed++;
        // the brand refused the login's sign-in: Reconnect for the owner, as the reader does
        if (faultOf(e) === "relink") { if (!dead.has(acc.id)) { dead.add(acc.id); await accountFailed(acc, [], e); } }
        else noteError("temps_failed", e, { plant: inv.plantId!, hourly: true });
      }
    });
  } finally {
    await saveAllCalls();
  }
  return out;
}
