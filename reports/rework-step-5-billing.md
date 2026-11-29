# Rework step 5: billing

SOLAR-683, part of SOLAR-678. **Draft 2, 29 Nov. Not signed. Not shown to Brynne yet.** Draft 1 was checked by Sol and Neon
(gpt-6.2-sol, gemini-4-neon) the same day; draft 2 takes their findings.

Owners see no change. Prices, plans, the free week, retries and every billing email stay as
they are. What changes: Billing keeps only money. Chosen plants, reading, history deletes and
history pace go to the parts that own them (Plants, History). Paystack goes behind one payment
interface, so a second payment service is one new file.

The questions for Brynne are at the end, labelled 1 and 2. Everything else is usual practice, a
rule already signed (pricing-shape, 31 Oct, 22 Nov redesign, 0279 interval moves, free week), or
today's behaviour moved unchanged.

Paths: `SF/` = `supabase/schemas/functions/`, `EF/` = `supabase/functions/`.

## Facts (main b45017a4, production read only 29 Nov)

- Production: 24 billing accounts, 6 plans (3 active, 1 past due, 2 ended), 14 bills, 14 payment
  tries, 2 refunds, 0 disputes, 2 grants, 31 chosen plants, 11 old-billing references.
- Code: schema `billing`, 20 tables, 115 functions, 3,375 lines of SQL. `EF/billing/index.ts`
  400 lines. Tests: `scripts/sql/billing-state-tests.sql` 4,266 lines.

## Today: what Billing does

| Area | Functions | Lines | Belongs to |
|---|---|---|---|
| Money: bills, tries, refunds, disputes, cards, the daily run | 39 | 1,224 | Billing |
| Plan: state, prices, offers, upgrade, downgrade, interval, cancel, delete | 28 | 975 | Billing |
| Chosen plants, reading, write guard, history deletes and pace | 30 | 684 | Plants, History |
| Billing emails: when they are put, their send-time check and facts | 16 | 461 | Billing (sent by Messages) |
| Old-billing switch leftovers | 2 (+3 tables, `is_live`) | 31 | nobody |

Who else calls into Billing today (outside `SF/billing/`):

| Called | By |
|---|---|
| `plant_state` | `plants.remove_login`, `private.plant_row_guard`, `EF/_shared/plants.ts`, `EF/poll` |
| `reading_routes`, `reading_routes_set`, `plants_read_now`, `write_allowed`, `guard_write` | the poller (`poll_jobs_v2`, `poll_commit_*`, `live_plants`) and History (`history.take`, `start`, `check_queue`, `held`, ...) |
| `is_live` | `poll_commit_batch`, `poll_commit_v2`, `private.purge_plant` (an old-billing branch in each) |
| `winback_return` (via `billing_jobs`) | `EF/billing/index.ts:118`: the `winback_resubscribed_done` PostHog event |
| `has_route`, `lock_plants`, `purge_now`, `account_state` | `plants.claim`, `unclaim`, `remove_login`, `link_allowed`, `list_seen`, `bump` |
| `accounts_live`, `reads_plant` | `plants.now_build`, `private.plant_live` |
| `set_chosen_plants`, `screen_state` | `api_choose_plants`, `api_account_state` |
| `mail_check`, `mail_facts`, `report_wanted` | Messages (`msg.email_guard`, `msg_email_take`) |
| `delete_due` | cron (`private.schedule_jobs`) |
| `has_route`, seats | `my_plant_ids`, `chosen_plant_ids` |
| `quote`, `price_for`, `offer_for`, `delete_account`, the jobs | `api_plan_quote`, `api_offer`, `api_account_delete`, `billing_jobs` (sweep, alerts, heartbeat, win-back), `billing_links` |
| writes to `billing.accounts` | `plants.*` (an account row on first link) |

Paystack is called in one file (`EF/billing/index.ts`): charge a saved card
(`/transaction/charge_authorization`), open a card page (`/transaction/initialize`), ask about a
try (`/transaction/verify`), refund (`/refund`), and the signed webhook. Paystack's own words
leak into SQL: `is_hard_decline` reads its decline texts, `save_method` reads its card fields,
`paid_time` and `apply_payment` read its transaction JSON, `record_dispute` and `record_refund_event`
read its event and status names (`charge.dispute.resolve`, `needs-attention`, `already`), and
`'paystack'` is typed into several functions.

No live caller: `copy_funds_period`, `fetch_lane` (History reads `reading_routes`), `write_allowed_set`
(tests only).

## What Billing owns after this step

Tables: `markets`, `plans`, `prices`, `offers`, `accounts`, `subscriptions`, `invoices`,
`payment_attempts`, `payment_methods`, `refunds`, `payment_events`, `grants`, `account_events`,
`job_heartbeats`, `old_references` (and `payments_pause` until the move is done).

Moved out:

| Today | Goes to | Why |
|---|---|---|
| `billing.seats`, `set_chosen_plants`, `write_seats`, `has_seat`, `final_choice` | Plants (`plants.seats`) | Which plants an account reads is a plant fact. Billing gives the places and keeps the money rules on a choice (see "Choosing plants" below). |
| `only_plants` | Reading | It filters the poller's rows. |
| `readings_start`, `readings_resume`, `grant_readings_start`, `reading_held` | Alerts / Reading | They write `private.plant_alert_state` (the first state after a start is taken silently). |
| `plant_facts.trial_used_at`, `trial_used_by` | Plants (on `plants.plants`) | A plant fact. Billing reads it for B1a. |
| `plant_facts.history_purged_at`, `has_history`, `delete_due`, `purge_now`, `kept_elsewhere`, `kept_by_others_until` | History | History already owns the delete run (step 3). Rules in B25. |
| `payment_hold` | stays in Billing, read by History | Only Billing knows a payment is under way (B25). |
| `request_history` | History | Pace (H4) is History's. Billing's 7-day switch count stays an event in `account_events`. |
| `plant_state`, `plants_read_now`, `reading_routes*`, `reads_plant`, `write_allowed`, `guard_write`, `lock_plants`, `has_route`, `holds_plant`, `linked_plants`, `accounts_live`, `report_wanted` | Plants (`plants.now`, SOLAR-705) | "Read this plant now?" is answered once, by Plants, from Billing's one answer below. |
| `switch_over`, `is_live` (and its old branches in the 3 callers), `copy_funds_period`, `fetch_lane`, `write_allowed_set` | dropped | The switch from old billing is done (SOLAR-655, 24 Nov); the rest has no caller. |
| `payments_pause` | dropped after this step's move | It holds charges while the move runs (Proof). |
| `winback_return` | Messages (analytics) | Still feeds `winback_resubscribed_done` (`EF/billing/index.ts:119` moves with it). |
| `old_references` | kept | 11 rows. Without it a replayed old success would refund itself, and a late dispute on an old charge would not be matched. |
| `outbox_kinds` | `msg.kinds` (a `reminder` column) | One list of kinds. |

**Front door.** Every other part calls only these:

- `billing.entitlement(accounts[], at)`: per account the state (`none`, `trialing`, `active`,
  `past_due`, `ended`), places now and booked for the billing date, must choose, period end,
  access until (cancel date, free-week end or grant end: when access ends if nothing changes),
  access ended at, retention days, may add login, may choose, and the next time any of these
  changes. Batched, as `accounts_live` is today, so Plants builds `plants.now` for many plants in
  one call. Nothing else works out a state.
- `billing.payment_hold(plant, at)` for History (B25).
- `billing.screen(account, at)`: the billing half of today's `screen_state` and `quote`: prices
  and quotes, booked changes, the card, bills, next charge and retry dates, cancel date. The plant
  list on the same screens comes from Plants.
- The commands through `billing_v2`: checkout, upgrade, downgrade, switch interval, cancel,
  undo cancel, pay now, card check, delete account, and the payment results.
- `mail_check`, `mail_facts` for Messages.
- The jobs, unchanged: the daily run, the email sweep, alerts, heartbeat (`billing_jobs`).

**Billing reads from Plants** only counts, through one call `plants.account_counts(account)`:
chosen, linked, and whether every linked plant had its free week. Plants reads Billing's
entitlement. Counts one way, state the other: no loop.

**Choosing plants.** Plants owns the seats and the choose command. Before it writes, it calls
`billing.seats_changing(account, plants, at)` in the same transaction: that starts the free week
if this is the first choice (B1a), refuses more than the places now or the places booked for the
billing date (B10), and bumps the account version (B17). Billing's own commands that change
seats (apply payment, downgrade at renewal, delete account) write them through
`plants.seats_set(account, plants, reason)`, in the same lock order.

Plants owns its own front door for the rest: routes (which login reads a plant), the versioned
write guard (today `guard_write`, `write_allowed`) and the seats. History reads the login lane and
the plant version from Plants in one call, as one snapshot.

**One transaction across parts.** A command that touches both money and plants (checkout with
its plant choice, a downgrade with its drop list, apply payment, delete account, choosing plants)
runs in one transaction and locks in one order: the billing account, then plants by id
(today's `lock_account`, then `lock_plants`). Each such command bumps the account version, so a
checkout or upgrade quoted before a plant change goes stale and refunds itself (B17).

## Rules

Each rule is today's, moved unchanged, unless it says "changed". Each has its test in
`billing-state-tests.sql` under its id (B1, B2, ...). How the step is proven is under "Proof".

**States** (`SF/billing/account_status.sql`)

- **B1. One state per account, worked out, never stored:** none, trialing, active, past due,
  ended. The clock wins over stored status: a plan whose cancel date passed is ended even if the
  job has not run.
- **B1a. Free week start and reuse.** Choosing the first plants starts the week, in the same
  transaction (`billing.seats_changing`, called by Plants' choose command). A plant that had its week on
  any account gives no new week; switching back inside one's own week works (`trial_used_by`). An
  account whose linked plants all had their week goes straight to the pay screen (state ended).
- **B2. Places:** the plan's places plus grants; 5 in the free week (`markets.trial_places`).
  More chosen plants than places: nothing is read until the owner picks (must choose).
- **B3. Grants** (comped places, set by hand) count as active with no billing.

**Prices and offers** (`price_for`, `offer_for`, `quote`)

- **B4. Prices are rows** per plan, market and interval. Yearly = 10 months. Amounts are copied
  onto the plan at purchase, so a later price change never touches a member.
- **B5. Launch offer:** first plan only. It stays on the plan through every change until the plan
  ends. A restart pays list price.
- **B6. Proration:** an upgrade pays the price difference for the days left, in the market's time
  zone, to the cent. Under R1 (`markets.min_charge_minor`) it is waived. On the same interval the
  billing date never moves; a bigger plan monthly to yearly starts a new year (B9).

**Buying and changing** (`start_checkout`, `upgrade`, `downgrade`, `switch_interval`, `cancel`)

- **B7. Checkout carries the plant choice.** The plants are applied with the payment, never before.
  A plant change after the quote makes it stale (see "One transaction across parts").
- **B8. Paying in the free week ends it.** Billing starts that day.
- **B9. A tap on Monthly or Yearly bills that interval** (0279): bigger plan monthly to yearly
  starts the year now, less the unused month; yearly to monthly at renewal; smaller plan and
  interval booked together for the billing date.
- **B10. Downgrade waits for the billing date**, no refund. It cannot be booked until the plants
  to drop are picked. Later choices must still fit it. An upgrade clears a booked downgrade.
- **B11. Cancel:** the plan runs to its end date, then ends. Undo while it runs.

**Renewal and failed cards** (`run`, `run_one`, `past_due_cutoff`)

- **B12. The daily run** charges each plan due that day, between 04:00 and 06:00 UTC.
- **B13. Retries on days 0, 3, 7, 14.** Reading goes on while past due. Day 15: the plan ends as
  if cancelled. Paying inside that time keeps the price and the billing date. One exception: a
  card page opened before day 15 and not answered holds the end for up to 24 hours after it; if
  it is paid in that time, the plan goes on as if paid on time.
- **B14. A card refused for good is not retried** (stolen, closed, expired). The owner is emailed
  to update it. Changed: the provider file decides "refused for good", not SQL.
- **B15. Pay now** charges at once whenever a bill is open to pay. No new charge on the account
  while any try on it may still take money (a bank check, an open card page, a charge with no
  answer); a 10-minute lease per try stops two at once.
- **B16. A try with no answer is asked about** before anything new is charged. A saved-card
  charge still pending after 24 hours is failed. A card page stays open until the service gives a
  final answer, except a renewal's card page: failed 24 hours after day 15. A card page the
  service has never heard of is voided, not failed.

**Money back and disputes** (`money_back`, `refund_due`, `record_dispute`)

- **B17. A payment we should not keep refunds itself:** paid after the account changed (version
  check), a second payment on a paid bill, a wrong amount or currency, a deleted account, an
  unknown bill. So does the R1 card check.
- **B18. Hand refunds** are made in the Paystack dashboard; the notice records them and the plan
  is kept.
- **B19. A lost dispute or a reversal** on the current period ends the plan at once, with no
  retries, and switches that card off; on an older period it records an amount owed.
- **B20. Failed automatic refunds are tried again** and alert admin@. Hand refunds are not retried.

**Cards** (`save_method`, `start_card_check`)

- **B21. One card in use per account.** A new card replaces it. A card check charges R1 and
  refunds it; when a renewal is already due, the card check pays that bill instead.

**Account delete** (`delete_account`)

- **B22. Delete only when no plan runs** (none, trialing or ended), nothing is owed and no
  dispute is open. A booked cancel must run out first. Bills, tries and refunds outlive the
  account, with the user link cleared. The delete closes the account's seats in the same
  transaction and hands the plants no one else protects to History (B25).

**Emails** (16 kinds, sent by Messages, step 4 B9)

- **B23. Two sources only.** Changed: today 7 table triggers and a sweep put billing emails, and
  `account_events` logs only some money steps. After, every try's end (paid, failed on any retry
  day, refused for good, no card on the due day) logs an event, and History reports a finished
  delete as an event on each holding account. Then:
  - things that happened come from `account_events` (one trigger): receipt, payment failed (each
    failed try that is not the owner's own card page), card update (a card refused for good),
    payment due (no card on the due day), card changed, refund, change booked, change undone,
    plan ended, history deleted (from History's purge marker);
  - dates coming up come from the sweep: free week ends soon (2 days before), free week ended,
    history delete soon (days 14 and 27 after access ends), renewal soon (yearly, 7 days
    before), card expiring (before the next charge), payment reminder (past due).
- **B24. Checked again at send** (`mail_check`): a failed-card email is dropped once that bill is
  paid; "plan ended" waits up to 24 hours while a payment made before the end may still land;
  "change booked" waits 2 minutes so quick changes go as one email; free-week and delete emails obey the reminders switch and carry one-click unsubscribe.
  The words come from `mail_facts` at send time; a receipt reads its fixed bill. Messages'
  check for a chosen plant (`report_wanted`, `msg.email_guard`) asks Plants, not Billing's seats.

**Data kept**

- **B25. When a plant's history is deleted** (today `plant_state`, `write_seats`,
  `payment_hold`; after: History, from Plants' seats and Billing's entitlement):
  - kept while any seat on it belongs to an account trialing, active or past due;
  - otherwise kept until the latest "access ended + 30 days" (`markets.retention_days`) of the
    ended accounts still holding a seat, so a co-owner extends it;
  - no seat left at all (switched out, login removed, account deleted): deleted at once;
  - never while a payment try under 24 hours old names that plant or its account's seats
    (`billing.payment_hold`).
  The login, settings and choices are kept with no end date.

## The payment interface

One file per service behind one shape, in `EF/_shared/pay/`. Paystack is `paystack.ts`.
`markets.payment_provider` picks it.

| Operation | Today (Paystack) |
|---|---|
| `chargeSaved(reference, amount, currency, card, email)` | `/transaction/charge_authorization` |
| `openCardPage(reference, amount, currency, email, returnUrl)` | `/transaction/initialize` |
| `check(reference)` | `/transaction/verify` |
| `refund(reference, amount)` | `/refund` |
| `readNotice(request)` | HMAC check, then the event |

Every operation answers in our words, never the service's:

- a result: `paid`, `failed`, `refused_for_good`, `processing`, `needs_owner` (a bank check: with
  the page to finish it on the same try), `abandoned`, `not_found`, `no_answer` (the service did
  not answer), `reversed`; with amount, currency and paid time;
- a card: reference, customer code, type, last 4, expiry, reusable, email;
- a refund: amount (none = all), and "already refunded" when the service says so;
- a notice, one shape per kind: payment (our reference, result); refund (refund id, our
  reference, amount, status, reason); dispute (dispute id, our reference, amount, status,
  resolved, won or lost). Each provider has its own webhook address.
  Its dedupe key is provider + event type + entity id + status (Paystack sends no event id); a
  notice with no entity id falls back to our reference. A notice that fails while being handled
  stays stored and is handled again on the service's next delivery.

New tries use the market's provider. Everything about an old try (its card, checks, refunds,
notices) goes to the provider and keys it was made with, so a market can switch with tries
still open.

SQL stores the provider's name and reference on each try and never reads its JSON. Tests run
against `mock-paystack.mjs` behind the same interface.

## Proof

As step 3: one check per rule, then a rehearsal before the switch.

- Each rule B1-B25 has its test (SQL for the state and money rules; the billing function's tests
  against `mock-paystack.mjs` for the card page, the webhook and the daily run's charges).
- Rehearsal on a copy of production (local): open tries, due refunds and queued billing emails
  before the move are each settled, refunded or sent once after it, and once again after a roll
  back.
- The billing simulator (SOLAR-680) runs clean on the new front door.
- `owners.json`: every billing table has Billing as its one writer; `plants.seats` and the plant
  facts move to Plants and History in the same change. `owners-check` passes.
- The `billing` schema stays closed to the browser (`anon`, `authenticated`); screens read only
  through the `api_*` functions. The grants test passes.
- The move: `payments_pause` on (no charge, no payment applied, notices answered with an error so
  the service sends them again), copy `billing.seats` and `plant_facts` to their new tables,
  compare `plants.now` and every account's entitlement before and after, then pause off. A roll
  back copies them back the same way.

## Taken by me (say if not)

- **Places above Family stay data only** until Question 1 is answered; no new code either way.
- **Comped plans stay grants**, set by hand with SQL; no screen.
- **No VAT.** `tax_minor` columns stay null; nothing is added.
- **Paystack's own receipt emails stay on** beside ours (decided 9 Nov).
- **Currency per market** is already rows (`markets`, `prices`); this step adds none.

## Questions for Brynne

1. **Selling more than 5 plants later: any number, or fixed sizes?** Today Family carries a price per extra place
   (R49/month, R588/year at list price: 12 months, not the plans' 10) and checkout, upgrade and downgrade each take an "extra
   places" number. No plan has extras (production, 29 Nov) and the app does not sell them.
   - **A.** Keep the extra-places code, ready to switch on.
   - **B.** Drop it. Past 5 is sold later as fixed sizes, each a new plan row (e.g. "Family 10"),
     or a grant by hand.

   Recommended: B. It removes one input from three commands and their tests; a new plan is one
   row. Against: a plan row sells fixed sizes only, not "5 plus any number".
2. **Launch offer limit.** Today the launch price stops after 100 members (test accounts not
   counted; 6 plans on it now). A checkout holds a place for an hour, or longer while its
   payment is under way.
   - **A.** Keep the 100-member limit.
   - **B.** End the offer on a date you pick, no member count. New members after that date pay
     list price; members already on it keep it until their plan ends (B5).

   Recommended: B. No race for the 100th place and no hold rule. Against: no hard cap on how many
   pay the launch price before that date.
