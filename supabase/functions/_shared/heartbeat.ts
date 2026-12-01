// Paging (SOLAR-679 F12): Better Stack's heartbeat. Its URL is a secret, HEARTBEAT_URL_<NAME>;
// unset, nothing is sent (local runs, tests). A beat that stops arriving, or a /fail beat, alarms.
// Errors are swallowed: a missed beat is the alarm. One beat since SOLAR-711, job-check's: every
// check, the reader's and billing's included, alarms through it, so one problem is one email.
export type Beat = "job_check";

export async function heartbeat(name: Beat, ok = true, fetchFn: typeof fetch = fetch): Promise<void> {
  const url = Deno.env.get(`HEARTBEAT_URL_${name.toUpperCase()}`);
  if (!url) return;
  try {
    await fetchFn(ok ? url : `${url.replace(/\/+$/, "")}/fail`, { method: "POST", signal: AbortSignal.timeout(5000) });
  } catch { /* the next beat, or its absence, says it */ }
}
