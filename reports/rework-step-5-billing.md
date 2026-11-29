# Rework step 5: billing

SOLAR-683, part of SOLAR-678. **Draft 1, 29 Nov. Not signed. Not shown to Brynne yet.**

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
- Code: schema `billing`, 19 tables, 115 functions, 3,490 lines of SQL. `EF/billing/index.ts`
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
| `reading_routes`, `reading_routes_set`, `plants_read_now`, `write_allowed`, `guard_write`, `is_live` | the poller (`poll_jobs_v2`, `poll_commit_*`, `live_plants`) and History (`history.take`, `start`, `check_queue`, `held`, ...) |
| `has_route`, `lock_plants`, `purge_now`, `account_state` | `plants.claim`, `unclaim`, `remove_login`, `link_allowed`, `list_seen`, `bump` |
| `accounts_live`, `reads_plant` | `plants.now_build`, `private.plant_live` |
| `set_chosen_plants`, `screen_state` | `api_choose_plants`, `api_account_state` |
| `mail_check`, `mail_facts`, `report_wanted` | Messages (`msg.email_guard`, `msg_email_take`) |
| `delete_due` | cron (`private.schedule_jobs`) |

Paystack is called in one file (`EF/billing/index.ts`): charge a saved card
(`/transaction/charge_authorization`), open a card page (`/transaction/initialize`), ask about a
try (`/transaction/verify`), refund (`/refund`), and the signed webhook. Paystack's own words
leak into SQL: `is_hard_decline` reads its decline texts, `save_method` reads its card fields,
`paid_time` and `apply_payment` read its transaction JSON.

No live caller: `copy_funds_period`, `fetch_lane`, `write_allowed_set` (tests only).

## What Billing owns after this step

Tables: `markets`, `plans`, `prices`, `offers`, `accounts`, `subscriptions`, `invoices`,
`payment_attempts`, `payment_methods`, `refunds`, `payment_events`, `grants`, `account_events`,
`job_heartbeats`.

Moved out:

| Today | Goes to | Why |
|---|---|---|
| `billing.seats`, `set_chosen_plants`, `write_seats`, `has_seat`, `final_choice`, `only_plants` | Plants (`plants.seats`) | Which plants an account reads is a plant fact. Billing gives the number of places. |
| `plant_facts.trial_used_at`, `trial_used_by` | Plants (on `plants.plants`) | A plant fact. |
| `plant_facts.history_purged_at`, `has_history`, `delete_due`, `purge_now`, `kept_elsewhere`, `kept_by_others_until`, `payment_hold` | History | History already owns the delete run (step 3). |
| `request_history`, `fetch_lane` | History | Pace (H4) is History's. Billing's 7-day switch count stays an event in `account_events`. |
| `plant_state`, `plants_read_now`, `reading_routes*`, `reads_plant`, `reading_held`, `readings_start`, `readings_resume`, `grant_readings_start`, `write_allowed`, `guard_write`, `lock_plants`, `has_route`, `holds_plant`, `linked_plants`, `accounts_live`, `report_wanted` | Plants (`plants.now`, SOLAR-705) | "Read this plant now?" is answered once, by Plants, from Billing's one answer below. |
| `payments_pause`, `switch_over`, `is_live`, `copy_funds_period`, `winback_return` | dropped | The switch from old billing is done (SOLAR-655, 24 Nov). |
| `old_references` | dropped on 2027-03-22 | Kept 120 days after the last old charge (22 Nov), so a late dispute on one still finds it. |
| `outbox_kinds` | `msg.kinds` (a `reminder` column) | One list of kinds. |

**Front door.** Every other part calls only these:

- `billing.entitlement(account, at)`: state (`none`, `trialing`, `active`, `past_due`, `ended`),
  places, period end, access ended at, retention days, and may add login / may choose. Plants,
  History and the screens read it. Nothing else works out a state.
- The commands through `billing_v2`: checkout, upgrade, downgrade, switch interval, cancel,
  undo cancel, pay now, card check, delete account, and the payment results.
- `mail_check`, `mail_facts` for Messages.

## Rules

Each rule is today's, moved unchanged, unless it says "changed". The step is done when each
rule's test in `billing-state-tests.sql` passes under its new name (B1, B2, ...).

**States** (`SF/billing/account_status.sql`)

- **B1. One state per account, worked out, never stored:** none, trialing, active, past due,
  ended. The clock wins over stored status: a plan whose cancel date passed is ended even if the
  job has not run.
- **B2. Places:** the plan's places plus grants; 5 in the free week (`markets.trial_places`).
  More chosen plants than places: nothing is read until the owner picks (must choose).
- **B3. Grants** (comped places, set by hand) count as active with no billing.

**Prices and offers** (`price_for`, `offer_for`, `quote`)

- **B4. Prices are rows** per plan, market and interval. Yearly = 10 months. Amounts are copied
  onto the plan at purchase, so a later price change never touches a member.
- **B5. Launch offer:** first plan only. It stays on the plan through every change until the plan
  ends. A restart pays list price.
- **B6. Proration:** an upgrade pays the price difference for the days left, in the market's time
  zone, to the cent. Under R1 (`markets.min_charge_minor`) it is waived. The billing date never
  moves.

**Buying and changing** (`start_checkout`, `upgrade`, `downgrade`, `switch_interval`, `cancel`)

- **B7. Checkout carries the plant choice.** The plants are applied with the payment, never before.
- **B8. Paying in the free week ends it.** Billing starts that day.
- **B9. A tap on Monthly or Yearly bills that interval** (0279): bigger plan monthly to yearly
  starts the year now, less the unused month; yearly to monthly at renewal; smaller plan and
  interval booked together for the billing date.
- **B10. Downgrade waits for the billing date**, no refund. It cannot be booked until the plants
  to drop are picked. An upgrade clears a booked downgrade.
- **B11. Cancel:** the plan runs to its end date, then ends. Undo while it runs.

**Renewal and failed cards** (`run`, `run_one`, `past_due_cutoff`)

- **B12. The daily run** charges each plan due that day, between 04:00 and 06:00 UTC.
- **B13. Retries on days 0, 3, 7, 14.** Reading goes on while past due. Day 15: the plan ends as
  if cancelled. Paying inside that time keeps the price and the billing date.
- **B14. A card refused for good is not retried** (stolen, closed, expired). The owner is emailed
  to update it. Changed: the provider file decides "refused for good", not SQL.
- **B15. Pay now** charges at once, any time. Never two charges on one bill at once (a 10-minute
  lease per try).
- **B16. A try with no answer is asked about** before anything new is charged. Still pending
  after 24 hours: failed.

**Money back and disputes** (`money_back`, `refund_due`, `record_dispute`)

- **B17. A stale payment refunds itself:** paid after the account changed (version check), for a
  deleted account, or for an unknown bill. So does the R1 card check.
- **B18. Hand refunds** are made in the Paystack dashboard; the notice records them and the plan
  is kept.
- **B19. A lost dispute** on the current period ends the plan at once, with no retries; on an
  older period it records an amount owed.
- **B20. Failed refunds are tried again** and alert admin@.

**Cards** (`save_method`, `start_card_check`)

- **B21. One card in use per account.** A new card replaces it. A card check charges R1 and
  refunds it.

**Account delete** (`delete_account`)

- **B22. Delete only when no plan runs** (none, trialing or ended), nothing is owed and no
  dispute is open. A booked cancel must run out first. Bills, tries and refunds outlive the
  account, with the user link cleared.

**Emails** (16 kinds, sent by Messages, step 4 B9)

- **B23. Two sources only.** Changed: today 7 table triggers and a sweep put billing emails. After:
  - things that happened come from `account_events` (one trigger): receipt, payment failed,
    payment due, card changed, refund, change booked, change undone, plan ended, history deleted;
  - dates coming up come from the sweep: free week ends soon (2 days before), free week ended,
    history delete soon (days 14 and 27 after access ends), renewal soon (yearly, 7 days
    before), card expiring (before the next charge), payment reminder (past due).
- **B24. Checked again at send** (`mail_check`): a failed-card email is dropped once that bill is
  paid; free-week and delete emails obey the reminders switch and carry one-click unsubscribe.
  The words come from `mail_facts` at send time; a receipt reads its fixed bill.

**Data kept**

- **B25. History deleted 30 days after access ends** (`markets.retention_days`). The login,
  settings and choices are kept with no end date. Billing only gives "access ended at"; History
  deletes.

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

- a result: `paid`, `failed`, `refused_for_good`, `pending`, `bank_check`, with amount, currency
  and paid time;
- a card: reference, last 4, expiry, reusable, email;
- a notice: kind (payment, refund, dispute), our reference, the result, and a key for dedupe.

SQL stores the provider's name and reference on each try and never reads its JSON. Tests run
against `mock-paystack.mjs` behind the same interface.

## Taken by me (say if not)

- **Places above Family stay data only** until Question 1 is answered; no new code either way.
- **Comped plans stay grants**, set by hand with SQL; no screen.
- **No VAT.** `tax_minor` columns stay null; nothing is added.
- **Paystack's own receipt emails stay on** beside ours (decided 9 Nov).
- **Currency per market** is already rows (`markets`, `prices`); this step adds none.
- **The billing simulator (SOLAR-680)** is fixed after the moves, against the new front door.

## Questions for Brynne

1. **Selling more than 5 plants later.** Today Family carries a price per extra place
   (R49/month, R588/year at list price) and checkout, upgrade and downgrade each take an "extra
   places" number. No plan has extras (production, 29 Nov) and the app does not sell them.
   - **A.** Keep the extra-places code, ready to switch on.
   - **B.** Drop it. Selling past 5 later is a new plan row (e.g. "Family 10"), or a grant by hand.

   Recommended: B. It removes one input from three commands and their tests; a new plan is one
   row. Against: a plan row sells fixed sizes only, not "5 plus any number".
2. **Launch offer limit.** Today the launch price stops after 100 members (test accounts not
   counted; 6 plans on it now), and a checkout holds a place for an hour.
   - **A.** Keep the 100-member limit.
   - **B.** End the offer by date only (`valid_until`), no member count.

   Recommended: B. No race for the 100th place and no hold rule. Against: no hard cap on how many
   pay the launch price until the date is set.
