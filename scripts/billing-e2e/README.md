# Billing end-to-end and stress suite (SOLAR-683)

Local only. Never production, never the live key. Rules it checks: `reports/rework-step-5-billing.md`
(B1-B25). Each check names its rule.

## One command

    scripts/billing-e2e/run.sh <file with PAYSTACK_SECRET_KEY=sk_test_...> [real|mock|stress|all]

It starts what is missing, runs the parts, prints PASS/FAIL per check and one table per load level,
and exits non-zero on any failure. `real` waits for card pages to be paid by hand (below).

## What runs where

| Part | Paystack | Billing function |
|---|---|---|
| `functional-real.mjs` | real TEST mode | the stack's edge runtime (`supabase functions serve`, env has the test key) |
| `functional-mock.mjs` | `load-paystack.mjs` on :4700 | `deno run` of `supabase/functions/billing` on :8710 |
| `stress.mjs` | `load-paystack.mjs` | the same `deno run` |

- Stack: this worktree's `supabase start` with its own `project_id` and ports 514xx (edit
  `supabase/config.toml` locally; do not commit it), so it runs beside other worktrees' stacks.
- Emails: `RESEND_URL` points at a capture server (`mail-capture`, in run.sh); `functional-mock.mjs emails`
  reads the capture file (`E2E_MAIL`).
- Webhooks: signed with the test key and posted to the local function (real Paystack records for the
  real part). The Paystack dashboard's test webhook URL is not changed.
- Card pages (real part): Paystack's checkout puts a bot check in front of headless browsers, so
  `checkout.mjs` writes each page and the option to pick (Success, Bank Authentication, Declined) to
  `E2E_PAGES` and waits until Paystack says the try ended. Pay them in a normal browser.
- Time: `lib.shift(name, interval)` moves one account's billing times back (renewals, retries, day 15).
- Screens: `serve-app.mjs` serves `public/` on :3023 against the stack; `/e2e-signin?email=` signs in.

## Clean up

`run.sh stop` stops the servers it started. `supabase stop` stops the stack. Test users are
`e2e-*@example.com` on the local database only.
