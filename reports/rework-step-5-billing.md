# Rework step 5: billing

SOLAR-683, part of SOLAR-678. **Draft 3 (v2 of the review round), 30 Nov. Not signed.** Draft 1 was checked by Sol and Neon
on 29 Nov; draft 2 by Astra, Fable and Neon on 30 Nov. Every finding of the second round is in
"Findings and how each was settled" at the end: fixed in the rules, fixed in live code
(SOLAR-683 live holes, migration 0297), shown wrong, or decided by Brynne.

Owners see no change. Prices, plans, the free week, retries and every billing email stay as
they are. What changes: Billing keeps only money. Chosen plants, reading, history deletes and
history pace go to the parts that own them (Plants, History). Paystack goes behind one payment
interface, so a second payment service is one new file.

No questions are open. Brynne's answers of 30 Nov and the signed rules they point to are under
"Decided". Everything else is usual practice, a rule already signed (pricing-shape, 31 Oct, 22 Nov
redesign, 0279 interval moves, free week), or today's behaviour moved unchanged.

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
- **B1a. Free week start and reuse.** Changed to the signed rule (15 Nov: "starts at the plant
  link"): linking the first plant starts the week, in the same transaction as the plant's first
  choice (`billing.seats_changing`). Today the week starts at the first choice; the link chooses
  that plant at once, and a test pins the two to the same moment. The week is given only when
  every chosen plant is unused: checked per chosen plant, not as one flag for the account. A
  plant that had its week on any account gives no new week; switching back inside one's own week
  works (`trial_used_by`). An account whose linked plants all had their week goes straight to the
  pay screen (state ended).
- **B2. Places:** the plan's places plus grants; 5 in the free week (`markets.trial_places`).
  More chosen plants than places: nothing is read until the owner picks (must choose).
- **B3. Grants** (comped places, set by hand) count as active with no billing.

**Prices and offers** (`price_for`, `offer_for`, `quote`)

- **B4. Prices are rows** per plan, market and interval. Yearly = 10 months. Amounts are copied
  onto the plan at purchase, so a later price change never touches a member.
- **B5. Launch offer:** first plan only. It stays on the plan through every change until the plan
  ends. A restart pays list price. Only `offers.valid_until` may end it; `prices.active_until` is
  never used for it (that would move members to list price at their next change).
- **B5a. Launch cap: 100 members** (Q2 A, signed 30 Nov), test accounts not counted. Live since
  0297: a quote or card page holds its place for 30 minutes from its start; after that only a
  payment under way holds it (a saved-card charge not answered, or a card page the service calls
  processing). A quote whose place lapsed and went to someone else is not reopened: the owner
  gets a new quote at today's price. A payment that lands after its place went keeps the price it
  was quoted: the only way past 100, alerted as `offer_over_cap`.
- **B6. Proration:** an upgrade pays the price difference for the days left, in the market's time
  zone, to the cent. Under R1 (`markets.min_charge_minor`) it is waived. On the same interval the
  billing date never moves; a bigger plan monthly to yearly starts a new year (B9).

**Buying and changing** (`start_checkout`, `upgrade`, `downgrade`, `switch_interval`, `cancel`)

- **B7. Checkout carries the plant choice.** The plants are applied with the payment, never before.
  A plant change after the quote makes it stale (see "One transaction across parts").
- **B8. Paying in the free week ends it.** Billing starts that day.
- **B9. A tap on Monthly or Yearly bills that interval** (0279), all three cases kept:
  - bigger plan, monthly to yearly: the year starts now, less the unused month;
  - bigger plan, yearly to monthly: the difference for the rest of the year is charged now, and
    monthly starts at renewal;
  - smaller plan and interval: booked together for the billing date.
  An interval given now replaces one booked before.
- **B9a. Past due with a booked change** (new, usual practice). While past due the owner may undo
  a booked interval switch or downgrade; the open renewal bill is then made again at the plan's
  current terms. So a booked monthly-to-yearly that declines can be paid as monthly before day 15.
- **B10. Downgrade waits for the billing date**, no refund. It cannot be booked until the plants
  to drop are picked. Later choices must still fit it. An upgrade clears a booked downgrade.
- **B11. Cancel:** the plan runs to its end date, then ends. Undo while it runs.

**Renewal and failed cards** (`run`, `run_one`, `past_due_cutoff`)

- **B12. The daily run** charges each plan due that day, between 04:00 and 06:00 UTC.
- **B13. Retries on days 0, 3, 7, 14.** Reading goes on while past due. Day 15: the plan ends as
  if cancelled. Paying inside that time keeps the price and the billing date. One exception,
  stated as the code does it: a payment made before the end of day 15 whose answer arrives up to
  24 hours later still counts, and the plan goes on as if paid on time. A payment made after day
  15 ends is refunded (stale), even on a page opened before. A renewal that the run cannot charge
  because another payment of the account is open goes past due a day after its due date, from
  the due date (live since 0297), so day 15 always comes.
- **B13a. Up to 15 unpaid days per failed cycle are accepted** (Q5 A, signed 30 Nov). Letting a
  card fail, ending on day 15 and restarting gives up to 15 days a cycle unpaid; only the launch
  price is lost by it. No extra rule.
- **B14. A card refused for good is not retried** (stolen, closed, expired). The owner is emailed
  to update it. Changed: the provider file decides "refused for good", not SQL.
- **B15. Pay now** charges at once whenever a bill is open to pay (a renewal, or money taken
  back, B19). No new charge on the account
  while any try on it may still take money (a bank check, an open card page, a charge with no
  answer); a 10-minute lease per try stops two at once.
- **B16. A try with no answer is asked about** before anything new is charged. Changed: a
  saved-card charge still pending after 24 hours is not failed on the clock; it stays open, holds
  every new charge on the account, and alerts (`attempt_pending`); only the service's final answer
  settles it. Day 15 still comes. A card page stays open until the service gives a final answer,
  except a renewal's or a money-back bill's card page: failed 24 hours after day 15. Only the
  service's own "not found" voids a try (live since 0297: any other refusal leaves it unanswered).

**Money back and disputes** (`money_back`, `refund_due`, `record_dispute`)

- **B17. A payment we should not keep refunds itself:** paid after the account changed (version
  check), a second payment on a paid bill, a wrong amount or currency, a deleted account, an
  unknown bill, an upgrade paid on a later day than its quote (any interval: live since 0297).
  So does the R1 card check. Every write that changes what a quote assumed bumps the account
  version, through Billing's front door: choosing plants (`seats_changing`), linking, removing a
  login, claiming or giving up a shared plant, and a login's plant list changing
  (`plants.remove_login`, `unclaim`, `claim`, `link_login`, `list_seen` write it directly today).
- **B18. Hand refunds** are made in the Paystack dashboard; the notice records the amount and the
  plan is kept (31 Oct), also when the notice arrives before the payment's own (live since 0297).
  A payment refunded in full by hand drops from Billing's payment list (31 Oct); a part refund
  shows the amount back on the payment. A hand refund never stops an automatic refund of the
  rest when the payment is not kept. Refund rows match on the service's refund id, which is
  unique: two notices of one refund make one row and one email.
- **B19. Money taken back is unpaid** (signed 31 Oct, Q3 confirmed 30 Nov). Changed: a lost
  dispute or a reversal, on any bill, current or past:
  - always records the amount owed on that bill; each dispute separately (its own id and
    amount), so two losses on one payment add up and never overwrite each other;
  - while a plan runs: a bill of its own for the amount (kind `owed`), the plan goes past due
    from that day, and the normal retries run (days 0, 3, 7, 14), the money-back bill before any
    renewal. Paid: the amount owed clears and the plan goes on (active again only when no other
    bill of it is open). Not paid: the plan ends on day 15 and the amount stays owed;
  - the card it came from is switched off (usual practice: charging a card that just charged back
    invites a second dispute). Retries charge a card added since; with no card it is the "no
    card" case of B14/B15, paid on a card page;
  - a renewal paid while a money-back bill is open does not end past due;
  - everything renewals have, money-back bills have too: held while a payment made before day 15
    may still land, the 24-hour card-page end, the failed and reminder emails (B23), a receipt,
    a payment-list line "Money taken back, <date>" (not the plan and interval);
  - with no plan running: owed only. Delete waits for it (B22); a new plan is not sold until it is
    paid (pay screen shows the amount).
  Today the code ends the plan at once on the current period and only records the amount on an
  older one. The rebuild of this rule was tried in 0297 and taken out: it needs every point above,
  which is this step's work, not a live patch.
- **B20. Failed automatic refunds are tried again** and alert admin@. Hand refunds are not retried.
  A refund's state only moves on the service's answer: the reply to our refund call never
  overwrites a notice that already arrived (a "failed" notice keeps its retry time). Pending
  refunds are matched by the service's refund id and alert after 2 days (`refund_pending`).
  Refunds and unanswered tries are retried every hour, not only in the daily run.

**Cards** (`save_method`, `start_card_check`)

- **B21. One card in use per account.** A new card replaces it. A card check charges R1 and
  refunds it; when a renewal is already due, the card check pays that bill instead. A card the
  service says cannot be reused is refunded and answered "this card can't be saved", never
  "applied". A card already saved on another account is never moved to this one.

**Account delete** (`delete_account`)

- **B22. Delete when no plan runs or its cancel is booked** (signed 31 Oct, Q4 confirmed 30 Nov;
  live since 0297): no refund. Delete waits while money is owed, the plan is past due, a dispute
  is open, or a payment may still take money (a charge not answered, a card page inside its hour
  or one the service calls processing). Bills, tries and refunds outlive the account, with the
  user link cleared. The delete closes the account's seats in the same
  transaction and hands the plants no one else protects to History (B25).

**Emails** (16 kinds, sent by Messages, step 4 B9)

- **B23. Two sources only.** Changed: today 7 table triggers and a sweep put billing emails, and
  `account_events` logs only some money steps. After, every try's end (paid, failed on any retry
  day, refused for good, no card on the due day) logs an event, and History reports a finished
  delete as an event on each holding account. Then:
  - things that happened come from `account_events` (one trigger): receipt, payment failed (a
    failed saved-card try on a renewal or money-back bill, never the owner's own card page, never
    on an upgrade, and not a second email when the card is refused for good: that one sends card
    update only), card update (a card refused for good),
    payment due (no card on the due day), card changed, refund, change booked, change undone,
    plan ended, history deleted (from History's purge marker). `record_refund_event` and
    `save_method` each log their event so the refund and card-changed emails have a source;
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
    (`billing.payment_hold`). A renewal bill names no plants: `payment_hold` reads that account's
    seats from Plants, so the hold covers it after the seats move.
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
  notice with no entity id falls back to our reference plus a hash of its data, so two part
  refunds are two notices. A notice that fails while being handled stays stored and is handled
  again on the service's next delivery, and by the daily run an hour on, least-tried first (live
  since 0297, `events_to_replay`); still unprocessed a day on, it alerts (`event_unprocessed`).

New card pages use the market's provider. A saved card belongs to the provider that saved it:
a charge on it goes to that provider; if the market has moved, the owner is asked for a new card
instead (B14 "no card"). Everything about an old try (checks, refunds, notices) goes to the
provider and keys it was made with: `refunds` and the run's verify list carry the provider, so an
unknown-account refund routes too. A market can switch with tries still open.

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
  the service sends them again). The pause also fences every seat and free-week write: choosing
  plants, a waived upgrade, linking, removing a login, `delete_due` and the poller's plant-fact
  writes take the pause lock and wait. Then copy `billing.seats` and `plant_facts` to their new
  tables under exclusive locks, compare `plants.now` and every account's entitlement before and
  after, then pause off. The rehearsal runs a plant choice during the copy. A roll back copies
  them back the same way.
- Dropping `switch_over` and `plant_state` keeps `alerts` and `outbox_sweep` working: `job_quiet`
  counts from each job's first heartbeat, and the delete-soon emails read History's delete date
  through History's front door.

## Taken by me (say if not)

- **Comped plans stay grants**, set by hand with SQL; no screen.
- **No VAT.** `tax_minor` columns stay null; nothing is added.
- **Paystack's own receipt emails stay on** beside ours (decided 9 Nov).
- **Currency per market** is already rows (`markets`, `prices`); this step adds none.
- **The disputed card is switched off** (B19). Against: retries then need a new card, so fewer
  money-back bills are collected; a charge on the disputed card would often succeed.

## Decided

| # | Question | Answer | Where |
|---|---|---|---|
| Q1 | Extra places | Keep the data and the hook (`billing_room`, extra-places value); room above Family is set by hand with SQL and never sold in the app (pricing-shape, 6 and 22 Nov). Customers can't send extras: live since 0297. | B2, B4 |
| Q2 | Launch cap or date | A: keep the 100-member cap (30 Nov), with the hold and overflow fixes. | B5a |
| Q3 | Lost dispute | Past due with normal retries, then the plan ends; any bill, current or past (31 Oct, confirmed 30 Nov). | B19 |
| Q4 | Delete after a booked cancel | Allowed at once (31 Oct, confirmed 30 Nov); waits while money is owed or a charge is open. | B22 |
| Q5 | 15 free days per failed cycle | A: accepted (30 Nov). | B13a |

## Findings and how each was settled

Second review round, 30 Nov: Astra (gpt-6.2-astra), Fable (claude-fable-5-2), Neon (gemini-4-neon).
"Live" = a hole in production code, fixed in migration 0297 (SOLAR-683 live holes, test LH*).

| Reviewer | Finding | Settled |
|---|---|---|
| Astra 1 | Pending upgrade blocks the renewal; past due never starts | Live, fixed (LHf). B13 |
| Astra 2 | Reversal before success grants a plan | Live, fixed (LHe1) |
| Astra 3 | Part refund before success swallows the rest | Live, fixed (LHe2, LHr2). B18 |
| Astra 4a | Lease expiry fails a saved-card charge that may still settle | Rule changed: B16 waits for a final answer |
| Astra 4b | Any HTTP 400 on verify voids a try | Live, fixed (helpers_test). B16 |
| Astra 5 | Failed refund notice overwritten by the refund call | Rule: B20 |
| Astra 6 | Two disputes on one charge overwrite each other | Rule: B19, each dispute separately |
| Astra 7 | B13 promises an extra day to pay | Shown wrong in the draft's words; B13 reworded to what the code does |
| Astra 8 | B19, B22 contradict 31 Oct | Decided: Q3, Q4. B19, B22 |
| Astra 9 | B9 hides the yearly-to-monthly charge now | Rule: B9 lists the three 0279 cases |
| Astra 10 | Free week starts at link (signed) vs first choice | Rule: B1a follows the signed rule; per-plant check |
| Astra 11 | Provider and card must travel together | Rule: payment interface |
| Astra 12 | Pause leaves seat changes exposed | Rule: Proof, the move |
| Astra Q1, Q2 | A, A | Decided |
| Fable 1 | Lost dispute on a past bill keeps the plan, nothing collects | Decided Q3; rule B19; rebuild in this step (taken out of 0297) |
| Fable 2 | B19 contradicts 31 Oct | Decided Q3 |
| Fable 3 | B22 contradicts 31 Oct | Decided Q4; live, fixed (LHq4) |
| Fable 4 | Version bumps lost when seats move | Rule: B17 lists every writer |
| Fable 5 | Unprocessed notices never replayed | Live, fixed (LHi, LHr3); alert `event_unprocessed` |
| Fable 6 | Past-due owner stuck on a booked interval | Rule: B9a |
| Fable 7 | Provider switch breaks saved cards | Rule: payment interface |
| Fable 8 | Hand refund recorded twice | Shown wrong: `refunds.provider_refund_id` is unique; the second insert fails and the resend updates the one row (LHd) |
| Fable 9 | Dedupe fallback drops a part refund | Not seen live (Paystack always sends `data.id`); rule: fallback key adds a hash |
| Fable 10 | Extras can be bought by POST | Live, fixed (LHa). Q1 |
| Fable 11 | B23 widens "payment failed" | Rule: B23 |
| Fable 12 | 15 free days per cycle | Decided Q5 A. B13a |
| Fable Q1, Q2 | B, B | Decided A, A by Brynne |
| Neon 1 | Same-interval upgrade quote goes stale and overcharges | Live, fixed (LHj). B17 |
| Neon 2 | Delete during a charge | Live, fixed (LHh). B22 |
| Neon 3 | Reversal webhooks dropped with 200 | Shown wrong: Paystack sends no reversal event; a reversal is only seen through verify, which `apply_payment` handles |
| Neon 4 | Provider switch: cards, verify, refunds | Rule: payment interface |
| Neon 5 | Any 400 voids a try | Live, fixed (= Astra 4b) |
| Neon 6 | Concurrent notices duplicate hand refunds and refund calls | Shown wrong for refunds (= Fable 8); a second refund call is refused by Paystack ("already"), counted as sent |
| Neon 7 | Non-reusable card check answers applied | Rule: B21 |
| Neon 8 | `payment_hold` loses renewal holds after the seats move | Rule: B25 |
| Neon 9 | `account_counts` too thin for B1a, B10, routes | Rule: B1a per plant; `seats_changing` takes the plant list and asks Plants for routes and deletes |
| Neon 10 | B23 trigger drops refund and card emails | Rule: B23 |
| Neon 11 | Pause does not freeze seats and plant facts | Rule: Proof (= Astra 12) |
| Neon 12 | B13 24-hour hold wording; late revive after failed | B13 reworded; a revive after "plan ended" was emailed is kept (the plan comes back, a "back" email follows: today's rule) |
| Neon 13 | B22 vs 31 Oct | Decided Q4 |
| Neon 14 | B19 vs 31 Oct | Decided Q3 |
| Neon 15 | B9, B17 omissions | Rule: B9; B17 (any interval, live) |
| Neon 16 | Dropping `switch_over`, `plant_state` breaks alerts and sweep | Rule: Proof |
| Neon 17a | Pending refunds never alert | Rule: B20 |
| Neon 17b | Second dispute overwrites | Rule: B19 |
| Neon 17c | `save_method` moves another account's card | Rule: B21 |
| Neon 17d | Refunds retried only in the daily window | Rule: B20, hourly |
| Neon 17e | Hand refunds stay in the payment list | Rule: B18 follows 31 Oct |
| Neon Q1, Q2 | B, B | Decided A, A by Brynne |

Found by the live-holes reviews (Sol twice, code review):
- fixed live: a saved-card charge holds its launch place while pending; a lapsed quote is not
  reopened and takes the offer lock; a stale payment after a part hand refund refunds only the
  rest; a processed notice stays processed; replays go least-tried first, under a time budget,
  without repeating error alerts; job-check reports `offer_over_cap` and `event_unprocessed`;
- into the rules: money-back bills need every renewal protection, email and label (B19);
- new rule B15a: `/pay` takes the amount the owner was shown and refuses a charge at another
  amount ("the price changed"), so a saved-card confirm open while the last launch place goes
  never charges list price unasked;
- new rule B7a: a new checkout does not replace a bill whose card page the service calls
  processing; it waits (a payment is already in progress). Today the replaced page's payment is
  refunded as stale, so no money is kept, but the owner is charged twice for a while;
- kept by the signed rule: a full hand refund that arrives before the payment's own notice keeps
  the plan (31 Oct: a hand refund keeps the plan).

## The lost-dispute rebuild (B19): what is left

Built in this step, after the front door; tests first:
1. `invoices.kind` gains `owed`; `money_back` records each dispute's amount (by dispute id) and
   makes the bill while a plan runs; switches the disputed card off.
2. `run_one` charges an open money-back bill before the renewal, on the retry days; `apply_owed`
   clears the amount and ends past due only when no other bill is open; a renewal paid meanwhile
   keeps past due.
3. Renewal protections take `owed` too: `renewal_hold`/`plan_ended_held`, the revive path, the
   24-hour card-page end, `verify_unanswered`, `begin_attempt`, `pay_now`, `renewal_state`,
   `money_state`.
4. Emails and screens: payment failed, payment due, reminder, receipt, plan ended for `owed`;
   Payments line "Money taken back, <date>"; no `plan_started_done` on paying it.
5. A new plan is refused while an amount is owed with no plan running.
6. Tests: past and current bill, two losses on one payment, a renewal paid during it, a payment
   made before day 15 that lands after, no card, end on day 15.
