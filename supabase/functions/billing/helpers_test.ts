// deno test supabase/functions/billing/helpers_test.ts
import { assertEquals } from "jsr:@std/assert@1";
import { cardNotSaved, commandFailed, heldRefunds, notFound, pool, refundIds, RUN_BUDGET_MS, RUN_CALLS, RUN_PARALLEL, verifyStatus } from "./helpers.ts";

Deno.test("pool stops starting work once the budget is spent and returns what is left", async () => {
  let t = 0;
  const r = await pool([1, 2, 3, 4, 5], 2, 10, async (x) => { t += 4; return x * 10; }, () => t);
  assertEquals(r.done.length + r.left.length, 5);
  assertEquals(r.left.length > 0, true);
  assertEquals(r.done.every((x) => x % 10 === 0), true);
});

Deno.test("pool runs everything inside the budget", async () => {
  const r = await pool([1, 2, 3], 2, 1_000, async (x) => x);
  assertEquals(r.done.sort(), [1, 2, 3]);
  assertEquals(r.left, []);
});

Deno.test("verify reports how a try already settled by the webhook ended", () => {
  assertEquals(verifyStatus({ action: "again", status: "success" }), "applied");
  assertEquals(verifyStatus({ action: "again", status: "not_applied" }), "refund");
  assertEquals(verifyStatus({ action: "again", status: "failed" }), "failed");
  assertEquals(verifyStatus({ action: "again", status: "reversed" }), "refund");
  assertEquals(verifyStatus({ action: "again", status: "void" }), "void");
  assertEquals(verifyStatus({ action: "applied" }), "applied");
  assertEquals(verifyStatus(null), "error");
  const card = { kind: "card_check", reason: "card_check" };
  assertEquals(cardNotSaved({ ...card, action: "refund" }), true);
  assertEquals(cardNotSaved({ ...card, action: "again", status: "not_applied" }), true);
  assertEquals(cardNotSaved({ ...card, action: "again", status: "reversed" }), false);
  assertEquals(cardNotSaved({ ...card, action: "refund", reason: "duplicate" }), false);
  assertEquals(verifyStatus({ kind: "card_check", action: "recorded" }), "refund");
});

Deno.test("refund ids: id and refund_reference apart", () => {
  assertEquals(refundIds({ id: 7, refund_reference: "RF_9" }), { provider_id: "7", provider_ref: "RF_9" });
  assertEquals(refundIds({ refund_reference: "RF_9" }), { provider_id: null, provider_ref: "RF_9" });
  assertEquals(refundIds({}), { provider_id: null, provider_ref: null });
});

Deno.test("a refused command is the answer and is not reported; anything else is reported (go-live review)", () => {
  const notes: string[] = [];
  const note = (kind: string) => { notes.push(kind); };
  const err = (message: string, code: string) => Object.assign(new Error(message), { code });
  assertEquals(commandFailed(err("upgrade: pay the failed payment first", "22023"), note), { status: 409, error: "pay the failed payment first" });
  assertEquals(commandFailed(err("pay_now: nothing to pay", "P0002"), note), { status: 409, error: "nothing to pay" });
  assertEquals(notes, []);
  // a lock clash (Postgres cancels one side) or any other database fault: 500, and reported
  assertEquals(commandFailed(err("cancel: deadlock detected", "40P01"), note), { status: 500, error: "deadlock detected" });
  assertEquals(notes, ["billing_command_failed"]);
});

Deno.test("only Paystack's own 'not found' voids a try; any other 400 leaves it to be asked again", () => {
  assertEquals(notFound(400, "paystack /transaction/verify 400: Transaction reference not found"), true);
  assertEquals(notFound(400, "paystack /transaction/verify 400: Invalid key"), false);
  assertEquals(notFound(400, "paystack /transaction/verify 400: "), false);
  assertEquals(notFound(404, "paystack /transaction/verify 404: Transaction reference not found"), false);
  assertEquals(notFound(0, "paystack /transaction/verify: timed out"), false);
});

// SOLAR-719: Paystack at 7.5 s a charge (the middle of the 5-10 s seen when slow), on a clock 100
// times faster: the daily window still charges 5,000 renewals (24 calls a day held ~4,300)
Deno.test("the daily run charges 5,000+ renewals at 7.5 s a charge", async () => {
  const r = await pool(Array.from({ length: 1_000 }, (_, i) => i), RUN_PARALLEL, RUN_BUDGET_MS / 100,
    () => new Promise((ok) => setTimeout(ok, 7_500 / 100)));
  const perWindow = r.done.length * RUN_CALLS;
  if (perWindow < 5_000) throw new Error(`${r.done.length} a call, ${perWindow} a window`);
});

Deno.test("a refund look-up that can't be trusted throws: nothing is sent on it (SOLAR-765)", () => {
  const tx = { id: 9, reference: "psh_a", amount: 4900 };
  const r = { id: 1, transaction: 9, amount: 4900, status: "Pending" };
  assertEquals(heldRefunds("psh_a", tx, [r]), { paid: 4900, listed: [{ id: "1", amount: 4900, status: "pending", dispute: false }] });
  assertEquals(heldRefunds("psh_a", tx, [{ ...r, dispute: 20 }]).listed[0].dispute, true);
  assertEquals(heldRefunds("psh_a", tx, []).listed, []);
  const bad: [Record<string, unknown>, unknown][] = [
    [{ ...tx, reference: "psh_b" }, []], [{ ...tx, id: undefined }, []], [{ ...tx, amount: 0 }, []], [tx, null],
    [tx, [{ ...r, transaction: 8 }]], [tx, [{ ...r, amount: "x" }]], [tx, [{ ...r, status: undefined }]], [tx, Array(100).fill(r)],
  ];
  for (const [t, l] of bad) {
    let threw = false;
    try { heldRefunds("psh_a", t, l); } catch { threw = true; }
    assertEquals(threw, true, JSON.stringify(l)?.slice(0, 80));
  }
});
