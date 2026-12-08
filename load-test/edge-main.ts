// Main service for the edge-runtime container (SOLAR-210). Each request runs the
// named function in a fresh worker with Supabase's hosted limits
// (docs: functions/limits): 2 s CPU per request, 256 MB, 400 s wall on paid plans.
// CPU_LIMIT_MS raises the CPU limit so a run can measure how far past 2 s it goes.
const CPU_LIMIT_MS = Number(Deno.env.get("CPU_LIMIT_MS") ?? 2000);
// WORKER_REUSE=1: keep each function's worker for later requests, as the Supabase CLI's own main
// service does (with --policy per_worker). Without it, every request gets a fresh worker that lives
// up to its 400 s wall: at 500+ calls a minute that grew past 5 GB and was OOM-killed (SOLAR-790).
const REUSE = Deno.env.get("WORKER_REUSE") === "1";

Deno.serve(async (req) => {
  const name = new URL(req.url).pathname.split("/").filter(Boolean)[0];
  const t0 = performance.now();
  try {
    // @ts-ignore EdgeRuntime is the runtime's global
    const worker = await EdgeRuntime.userWorkers.create({
      servicePath: `/home/deno/functions/${name}`,
      memoryLimitMb: 256,
      workerTimeoutMs: 400_000,
      cpuTimeSoftLimitMs: CPU_LIMIT_MS,
      cpuTimeHardLimitMs: CPU_LIMIT_MS,
      noModuleCache: false,
      forceCreate: !REUSE,
      envVars: Object.entries(Deno.env.toObject()),
    });
    const res = await worker.fetch(req);
    const body = await res.text();
    return new Response(body, {
      status: res.status,
      headers: { "Content-Type": "application/json", "X-Wall-Ms": String(Math.round(performance.now() - t0)) },
    });
  } catch (e) {
    return new Response(JSON.stringify({ error: String(e), wallMs: Math.round(performance.now() - t0) }), { status: 500 });
  }
});
