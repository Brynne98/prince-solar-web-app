// The reader's side jobs, each its own cron call of the poll function (SOLAR-681 R18), so the
// every-minute read only reads and saves:
//   task sync   each login's inverter list and plant list (or the share login's list) once a day,
//               on its own minute of the day (SOLAR-790 item 14), and the share login's retry.
//               Linking and Check sync at once on their own path (plants.ts); a plant missing
//               from the list is dropped when the next list, at least 50 min later, still misses it
//               (plants.list_seen).
// Alerts and plant checks run in SQL (private.alerts_minute, private.plant_checks).
import { noteError } from "./errors.ts";
import { db, rpc } from "./db.ts";
import { type Account, brandOf, faultOf, saveAllCalls } from "./brands/index.ts";
import { liveInverters, shareAccount, shareSync, syncPlants } from "./plants.ts";
import { accountFailed } from "./poller.ts";
import { PastCallWindow } from "./side_window.ts";

const IN_FLIGHT = 10;

/** Runs `work` over `items`, at most `n` at a time. */
async function pool<T>(n: number, items: T[], work: (t: T) => Promise<void>) {
  let i = 0;
  await Promise.all(Array.from({ length: Math.min(n, items.length) }, async () => {
    while (i < items.length) await work(items[i++]);
  }));
}

/** One minute's sync. `until`: the side-job window's end (side_window.ts); no call starts after it. */
export async function runSync(ts: number, until?: number) {
  const out = { lists: 0, plantLists: 0, failed: 0, cut: 0 };
  try {
    // every working login whose daily sync minute is now (SOLAR-1007: filtered in SQL so the
    // PostgREST 1,000-row cap never omits logins past row 1,000; paused logins stay included)
    const logins = ((await rpc<any[]>("sync_logins_due", { p_ts: ts })) ?? []).map((r): Account => ({
      id: r.id, user_id: r.user_id, username: r.username, brand: r.brand, access_token: r.access_token, access_expires_at: r.access_expires_at,
      callUntil: until,
    }));
    await pool(IN_FLIGHT, logins, async (acc: Account) => {
      try {
        // the login-wide list only, no own-list asks (SOLAR-794): a read plant the brand leaves off it
        // is asked for its own list by the reader on its list minute (readAccount, SOLAR-778); asking
        // here too would spend a second call, and for a plant the login no longer routes, one forever
        const invs = (await liveInverters(acc)).filter((i) => i.plantId != null);
        if (invs.length) await rpc("inverters_seed", { p_rows: invs.map((i) => ({ sn: i.sn, plant_id: i.plantId, account_id: acc.id })) });
        out.lists++;
        if (brandOf(acc.brand).isShare(acc)) await shareSync(acc);
        else await syncPlants(acc);
        out.plantLists++;
      } catch (e) {
        // the window ended first: this login waits for tomorrow's minute (rare: a minute's logins
        // are about 1 in 1,440 of the fleet)
        if (e instanceof PastCallWindow) { out.cut++; return; }
        out.failed++;
        // a dead login is marked here too, as the reader marks it (SOLAR-701)
        if (faultOf(e) === "relink") await accountFailed(acc, [], e);
        else noteError("plant_sync_failed", e, { user: acc.user_id, hourly: true });
      }
    });
    if (until == null || Date.now() <= until) await retryShareLogin();
  } finally {
    await saveAllCalls();
  }
  return out;
}

// The brand refused the share login: try the secret again an hour after the last try, so
// shared plants restart without an owner pressing Check (SOLAR-451).
async function retryShareLogin() {
  try {
    const { data: id, error } = await db.rpc("share_retry_due");   // 0177
    if (error) throw new Error(error.message);
    if (!id) return;
    try {
      if (await shareAccount()) console.log("share login: signed in again");
    } catch (e) {
      // Logged as another stop, which the next try is timed from. Already stopped, so no email.
      const msg = e instanceof Error ? e.message : String(e);
      await db.rpc("account_mark", { p_account: id, p_status: "needs_reconnect", p_error: msg });
      noteError("share_login_retry_failed", e, { hourly: true });
    }
  } catch (e) {
    noteError("share_login_retry_skipped", e, { hourly: true });
  }
}
