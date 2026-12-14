// Small pure pieces of the billing function, kept apart so helpers_test.ts can run them.

// The daily run's charges (SOLAR-719): the card service takes 1.1 s a charge at the median in test mode,
// 5-10 s when slow. 30 at a time for 40 s is 120+ a call at 10 s; billing-run is called every 3
// minutes from 04:01 to 05:58 UTC (40 calls, cron in private.schedule_jobs), so 4,800+ renewals a
// window at 10 s, 7,000 at 7.5 s. A charge not started
// keeps its try for 10 minutes; the next call verifies it (not found: void) and charges again.
export const RUN_PARALLEL = 30;
export const RUN_BUDGET_MS = 40_000;
export const RUN_CALLS = 40;

/** Run `fn` over `items`, `parallel` at a time, starting nothing after `budgetMs`.
 *  Returns the results of what ran and the items never started. */
export async function pool<T, R>(items: T[], parallel: number, budgetMs: number,
                                 fn: (item: T) => Promise<R>, now = () => Date.now()) {
  const start = now();
  const done: R[] = [];
  let next = 0;
  const worker = async () => {
    while (next < items.length && now() - start < budgetMs) done.push(await fn(items[next++]));
  };
  await Promise.all(Array.from({ length: Math.max(1, parallel) }, worker));
  return { done, left: items.slice(next) };
}

/** What /verify tells the app. "again" means the webhook settled the try first: say how it ended
 *  (a card page closed without paying: "void", every time it is asked).
 *  No answer from Paystack: "error" (the app says it couldn't check, not that it is still checking). */
type Verification = { action: string; status?: string; kind?: string; reason?: string };
export function cardNotSaved(r: Verification | null): boolean {
  return r?.kind === "card_check" && r.reason === "card_check" &&
    (r.action === "refund" || (r.action === "again" && r.status === "not_applied"));
}
export function verifyStatus(r: Verification | null): string {
  if (r?.kind === "card_check" && r.action === "recorded") return "refund";
  if (!r) return "error";
  if (r.action !== "again") return r.action;
  return r.status === "success" ? "applied"
    : r.status === "not_applied" || r.status === "reversed" ? "refund"
    : r.status === "failed" ? "failed" : r.status === "void" ? "void" : "pending";
}

/** The provider's answer that it holds no payment under a reference: a 400 that says so. Any other
 *  400 (a bad key, a malformed call) says nothing about the try, so it is not voided on it. */
export function notFound(status: number, message: string): boolean {
  return status === 400 && /not found/i.test(message);
}

/** A refund.* webhook's ids: Paystack's refund id, and its refund_reference. With no id the
 *  database matches the refund on the payment's reference and keeps refund_reference. */
export function refundIds(d: Record<string, unknown>): { provider_id: string | null; provider_ref: string | null } {
  const str = (v: unknown) => v != null && v !== "" ? String(v) : null;
  return { provider_id: str(d.id), provider_ref: str(d.refund_reference) };
}

export const REFUND_PAGE = 100;

/** The provider's list of a payment's refunds, for billing.refund_checked. Throws when the list can't be
 *  trusted to be this payment's and whole (another payment's refund, a full page, an odd sum): a
 *  refund missing from it would be sent twice. */
export function heldRefunds(reference: string, tx: Record<string, unknown>, list: unknown) {
  const whole = (v: unknown) => v != null && v !== "" && Number.isSafeInteger(Number(v)) && Number(v) > 0 ? Number(v) : null;
  const paid = whole(tx.amount), txId = whole(tx.id);
  const bad = (why: string) => new Error(`refund look-up: ${why}`);
  if (tx.reference !== reference || !paid || !txId) throw bad("the payment does not match");
  if (!Array.isArray(list) || list.length >= REFUND_PAGE) throw bad("not a whole list");
  const listed = list.map((x: Record<string, any>) => {
    const amount = whole(x?.amount), id = whole(x?.id);
    if (String(x?.transaction?.id ?? x?.transaction) !== String(txId)) throw bad("a refund of another payment");
    if (!amount || !id || typeof x.status !== "string") throw bad("a refund with no sum, id or status");
    // made by a dispute (the bank's money back), not by us
    return { id: String(id), amount, status: x.status.toLowerCase(), dispute: !!x.dispute };
  });
  return { paid, listed };
}

/** A failed billing command's answer. 22023 and P0002: a refusal the owner reads ("pay the
 *  failed payment first"), 409, not reported. Anything else (a lock clash, 40P01, or another
 *  database fault): 500, and reported, so a repeated one shows in error tracking. */
export function commandFailed(e: unknown, note: (kind: string, e: unknown) => void): { status: number; error: string } {
  const code = (e as { code?: string })?.code;
  const error = e instanceof Error ? e.message.replace(/^\w+: /, "") : String(e);
  if (code === "22023" || code === "P0002") return { status: 409, error };
  note("billing_command_failed", e);
  return { status: 500, error };
}
