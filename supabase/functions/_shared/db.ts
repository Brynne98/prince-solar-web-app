// The database handle the brand and reading code writes through (SOLAR-656).
//
// Today every edge function uses PostgREST (supabase-js, service role): `postgrest` below.
// A host with a direct Postgres connection (poller v3: lanes, the worker) gives its own
// handle to useDb() once at start; plants.ts and poller.ts then call through it. Only
// what those two need is here: database functions by name, and the two plant settings
// calls syncPlants makes (through the plants part's functions, SOLAR-681 R2).
import { createClient } from "jsr:@supabase/supabase-js@2.118.0";
import { isStatementTimeout, noteError } from "./errors.ts";

// SOLAR-870: every call the statement timeout cut is noted for the capacity watch, a retried one
// too, whoever made it (postgrest.rpc below, or a direct db.rpc / db.from caller). errors.ts sends
// its notes with its own fetch, so a cut note send is not noted again.
const notingFetch: typeof fetch = async (input, init) => {
  const res = await fetch(input, init);
  if (!res.ok && (res.headers.get("content-type") ?? "").includes("json")) {
    const body = await res.clone().json().catch(() => null);
    // 57014 by its timeout text: a query cancelled on purpose (user request) is not a capacity sign
    if (body?.code === "57014" && isStatementTimeout(String(body.message))) {
      const path = new URL(input instanceof Request ? input.url : String(input)).pathname.replace(/^\/rest\/v1\//, "");
      noteError("statement_timeout", new Error(`${path}: ${body.message}`), { hourly: true });
    }
  }
  return res;
};

export const db = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  { global: { fetch: notingFetch } },
);

export type Db = {
  /**
   * A database function by name, named arguments. Throws `fn: message` on failure. Answers
   * as PostgREST does: a set-returning function as an array (one row too), a scalar as the
   * value, json/jsonb as parsed. JS arrays go to jsonb or array parameters by the
   * function's declared type, so a direct handle reads pg_proc (proretset, argument types).
   */
  rpc<T = any>(fn: string, args: Record<string, unknown>): Promise<T>;
  /** Which of these plants already have a plant_config row. Throws `plant_config: message`. */
  configuredPlants(ids: number[]): Promise<number[]>;
};

// Reads the reader makes every minute: a gateway that answered 502/503/504 is asked once more,
// so one hiccup does not cost the minute (SOLAR-681 R22: 4 plant-minutes in 14,500 were lost to
// "invalid response from the upstream server"). Writes are not retried here.
const READS = new Set(["inverters_cached", "inverters_cached_many", "poll_jobs_v2", "plants_of_login", "plant_vendor",
  "account_refresh_get", "sync_logins", "sync_logins_due", "temps_due"]);
const gatewayFailed = (status: number) => status === 502 || status === 503 || status === 504;

// SOLAR-1007: order and seek on immutable, unique keys. An OFFSET would skip a
// still-due row if an earlier login disappeared while we read the previous page.
const PAGE_SIZE = 1000;
const INV_ACCOUNT_CHUNK = 200;
const PAGED_KEYS = new Map([
  ["poll_jobs_v2", "plant_id"],
  ["inverters_cached_many", "account_id"],
  ["sync_logins", "id"],
  ["sync_logins_due", "id"],
  ["temps_due", "sn"],
]);

type Cursor = { key: string; last?: Record<string, string | number> };

async function rpcPageOnce(fn: string, args: Record<string, unknown>, cursor?: Cursor) {
  const run = () => {
    if (!cursor) return db.rpc(fn, args);
    const { key, last } = cursor;
    const q = db.rpc(fn, args, { count: "exact" }).order(key).limit(PAGE_SIZE);
    if (fn !== "inverters_cached_many") return last ? q.gt(key, last[key]) : q;

    // One serial can be visible through several accounts. Quote arbitrary serials
    // in the PostgREST logic expression; account_id is a database UUID.
    q.order("sn");
    if (!last) return q;
    const id = last.account_id;
    return q.or(`account_id.gt.${id},and(account_id.eq.${id},sn.gt.${JSON.stringify(last.sn)})`);
  };
  let { data, error, status, count } = await run();
  if (error && READS.has(fn) && gatewayFailed(status)) ({ data, error, count } = await run());
  // the Postgres error code goes along (57014: statement timeout), as pgdb.ts DbError does
  if (error) throw Object.assign(new Error(`${fn}: ${error.message}`), { code: error.code });
  return { data, count };
}

async function rpcPaged(fn: string, args: Record<string, unknown>, key: string) {
  // Bound the work of inverters_cached_many. A single account can still span pages.
  const accounts = fn === "inverters_cached_many" && Array.isArray(args.p_accounts)
    ? [...new Set<string>(args.p_accounts)].sort() : null;
  const out: any[] = [];
  for (let i = 0; i < (accounts?.length ?? 1); i += INV_ACCOUNT_CHUNK) {
    const params = accounts ? { ...args, p_accounts: accounts.slice(i, i + INV_ACCOUNT_CHUNK) } : args;
    const cursor: Cursor = { key };
    for (;;) {
      const { data, count } = await rpcPageOnce(fn, params, cursor);
      if (!Array.isArray(data)) throw new Error(fn + ": expected rows");
      if (!data.length) break;
      const last = data[data.length - 1];
      if (cursor.last && last[key] === cursor.last[key] && last.sn === cursor.last.sn) {
        throw new Error(fn + ": pagination did not advance");
      }
      out.push(...data);
      // Exact count is for the remaining keys on THIS request. The server's cap
      // may be lower than PAGE_SIZE. Without a count, seek until an empty page.
      if (count != null && data.length >= count) break;
      cursor.last = last;
    }
  }
  // Restore SQL priority before the temperature pool's cutoff. The stable sort
  // keeps the database's serial order for ties, without paging on mutable ord.
  if (accounts || fn === "temps_due") out.sort((a, b) => a.account_id === b.account_id
    ? (a.ord ?? 9999) - (b.ord ?? 9999) : a.account_id < b.account_id ? -1 : 1);
  return out;
}

export const postgrest: Db = {
  async rpc(fn, args) {
    const key = PAGED_KEYS.get(fn);
    if (key) return rpcPaged(fn, args, key);
    return (await rpcPageOnce(fn, args)).data;
  },
  async configuredPlants(ids) {
    const { data, error } = await db.rpc("plants_configured", { p_plants: ids });
    if (error) throw new Error(`plants_configured: ${error.message}`);
    return (data ?? []).map((r: any) => Number(r));
  },
};

let current: Db = postgrest;

/** Send the shared code's database calls through `handle` from now on. */
export const useDb = (handle: Db) => { current = handle; };

/** The handle in use. */
export const dbHandle = (): Db => current;

/** A database function through the handle in use. Throws `fn: message`. */
export const rpc = <T = any>(fn: string, args: Record<string, unknown> = {}): Promise<T> => current.rpc<T>(fn, args);
