# Prince Solar Hub billing review

[Open the state gallery](billing-states.html). The index and numbered captions are review controls. Cancel plan, Keep Home and Change card link to examples. Other buttons are static. “new” marks proposed interface copy. Dates, plants and card details are illustrative. The examples use launch prices and the R1 card check from the market default. Read actual amounts and deadlines from the server.

## Recommendations

| # | Today | Change | Familiar pattern | Why |
|---|---|---|---|---|
| 1 | A rule splits the plan and its facts. The card number appears twice. | Shade the plan header, put its action top right and right-align plants and next payment below. Leave the masked number in Card. | [Notion](https://www.notion.com/help/billing) leads with plan, price, frequency and renewal. | The owner can find the next charge in one glance. |
| 2 | An allowance says Change plan and Next payment / None. | Keep Free plant allowance and its end date. Use See plans and a standalone “No payment scheduled” only when no charge is booked. | [Spotify](https://support.spotify.com/cg-en/article/cancel-premium/) distinguishes free access from a paid subscription. | Free access can end without a charge. |
| 3 | Change card opens Paystack immediately. | Keep one masked card and expiry. Explain the refundable check and its amount before Add or Change card. | [Linear](https://linear.app/docs/billing-and-plans) and [Stripe](https://docs.stripe.com/customer-management) expose payment updates in billing. | Owners know why Paystack requests money. |
| 4 | Desktop separates date, plan, amount and a frequently empty refund column. | Stack date over plan, align amount right with refund beneath and rule only between payments. Keep the last six. | [Vercel](https://vercel.com/docs/pricing/understanding-my-invoice) lists invoices by entry. | A single layout works on phones and laptops without implying PDF support. |
| 5 | Cancellation repeats Cancel plan / Cancel, then Ending, None and a note. | Use one Cancel plan action, retain the dated confirmation and show one end notice with Keep Home until expiry. | [Apple](https://support.apple.com/en-us/118428) replaces cancellation with expiry. [Spotify](https://support.spotify.com/cg-en/article/cancel-premium/) explains remaining access. | Owners can tell whether cancellation took effect and reverse it. |
| 6 | Failure appears below plant counts. | Put the amount, retry status, cutoff and one recovery action first. Keep checking quiet and actionless. | [Netflix](https://help.netflix.com/en/node/54896) explains payment holds and [Notion](https://www.notion.com/help/billing) documents collection retries. | Owners can distinguish waiting from needing to pay. |
| 7 | Keep preselects the first plants that fit. The full history impact appears after booking. | In the same picker, preview the names, stop date and deleted or retained history before Move to Home. Keep undo beside the booking. | [Netflix](https://help.netflix.com/en/node/123279) resolves incompatible extra members before a plan change and allows reversal before expiry. | Owners can correct a default selection before risking history. |
| 8 | New-card purchases skip the in-app review. Some scheduled changes use Continue to commit. | Show due today and the next amount and date before Paystack. For scheduled changes show the effective terms above a named action in the existing step. | [Stripe](https://docs.stripe.com/customer-management) separates payment and subscription actions. | Owners know which click commits and when they pay. |

## Current owner screens and states

Based on Setup in public/app.jsx, PlanSection through PlansDialog in public/tabs.jsx, the payment and selection flows in public/link.jsx and AccountText in supabase/functions/_shared/text.ts. Independent states below can coexist.

### Entry and access

- Loading — Billing shows a plan skeleton and Plans shows two placeholder rows.
- No plan yet — Billing offers See plans and setup offers a first connection.
- Free plan link — sign in or create an account, accept the offer, switch accounts or retry a failed claim.
- Link unavailable — invalid, used, cancelled, expired, ineligible, already linked, payment pending or rate limited.
- Claimed link — add a plant by the deadline to start, ahead of the ordinary paywall.
- Started link — free duration, end date and plant capacity.
- Free week — end weekday, chosen count and See plans.
- Free week ending — Live and bell show a reminder and a fitting monthly plan when available.
- After trial or trial used elsewhere — paywall asks to choose a plan without saying the week ended.
- Paid plan ended — paywall names the plan, stopped readings and any history deadline.
- Allowance ended — paywall names the free plant allowance and stopped readings.
- Retention — one shared date, separate plant dates, deleted history or no retention line.
- Dispute after access ends — Pay replaces See plans until the bank reversal is settled.
- Account menu — payment due, payment failed or combined login and billing warning.
- Account deletion blocked — go to cancellation, settle overdue payment or repay owed money first.

### Billing plan

- Active Home or Family — monthly or yearly price, chosen capacity, next payment and saved card if available.
- No plants chosen — shows open places instead of a fraction.
- Paid plus free — separate paid and free contributions under total capacity.
- Free plant allowance only — dated or indefinite, Change plan and no next charge.
- Allowance ending soon — Live and bell warn about readings, alerts and reports.
- Paid start booked after allowance — future plan, period, first amount, date, dropped plants and Cancel plan.
- Smaller plan booked — new plan, optional interval change, effective date, next payment, losses and Keep current plan.
- Interval booked — new frequency, date and Stay monthly or Stay yearly.
- Cancellation booked — Ending, end date, retained history or remaining free coverage and Keep plan.
- Cancellation approaching — Live and bell link back to Billing to keep the plan.
- Too many chosen — readings pause until Choose plants resolves the limit.
- Ended — No plan, previous paid plan or allowance end date where applicable, retained history and See plans unless owed.

### Unpaid and card states

- Past due — no plan changes or normal next payment, and no independent card update.
- Bank checking — no payment action while awaiting an answer.
- Refused — saved card will not be retried.
- Missing card — amount due, cutoff and Pay.
- Retrying — failed amount, next attempt date and cutoff.
- Final attempt failed — no further retries and a deadline.
- Overdue fallback — amount and cutoff without an assumed retry.
- Unpaid downgrade — the smaller billed plan can differ from the plan still running.
- Lost dispute while running — bank reversal, applicable retry wording and cutoff.
- Settlement — Pay with another card when a usable card exists, otherwise Pay, both open Paystack.
- Card absent with no past plan — section hidden.
- Saved card — brand, last four and optional expiry, read-only outside an eligible active plan or booking.
- Expiring card — warning replaces ordinary expiry when it expires before renewal.
- Refused card — visible as Can't be charged when there is no usable card.
- No card with a past plan — No card saved, with Add card when eligible.
- Add or change — opening Paystack, refundable verification and return or opening error.
- Empty history — section hidden.
- Paid history — last six monthly, yearly, upgrade or recovered dispute payments.
- Refunded history — full refund or partial Rand amount under the corresponding payment state.

### Plans, plants and payment

- Plans, Choose a plan or Change plan — monthly and yearly switch, two plans, capacities, shared features and renewal terms.
- Plan selection — current, recommended, launch discount or standard price, with current choice disabled when unchanged.
- Website selection — a preselected plan can enter checkout directly.
- Start free week — choose eligible plants up to the trial limit.
- Choose plants — grouped by login, current choices, open places and Save, with existing plants locked during linking.
- Picker limits — over capacity, empty required choice, deleting history or a plant needing a paid plan.
- Ordinary save — unchanged closes, additions save directly and stops or switches require confirmation.
- Checkout pick — chosen plants first, then others that fit, or skip when no plants exist.
- Checkout switch — confirm what starts, stops or loses history when payment succeeds.
- Keep picker — chosen plants only, seeded to capacity, with a stop date and named plan action.
- Smaller plan — books at renewal, including any simultaneous interval change.
- Free allowance booking — keep step only when over capacity, review first charge and save card if needed.
- Purchase or restart — new card goes to Paystack after quoting, saved-card path reviews due today and future charge.
- Upgrade — remaining days, zero due or a new year with any unused time credited.
- Monthly to yearly — starts a year immediately through the payment flow.
- Yearly to monthly — books directly at renewal.
- Review — Cancel or proceed, with saved card when applicable and a fresh review if the quoted amount changes.
- Processing — checking price, taking payment or opening Paystack.
- Saved card declined — enter another card on Paystack.
- Payment in progress — redirect to checking or show a busy notice.
- Return success — payment received, renewal continued or changed, booking confirmed or card changed.
- After payment — optional Choose plants when places and eligible plants remain.
- Pending return — automatic checks then Check again, also available if verification fails.
- Failed or abandoned return — payment failed, incomplete or could not start.
- Plan changed during payment — refund notice or expired price requiring reselection.
- Email payment link — opens a specific outstanding bill or Billing, with already paid and no longer due outcomes.
- Save refused — capacity, history deletion, stale plan, payment, availability or retry guidance.

### Cancellation and reversal

- Eligible running plan — Cancellation is last and opens a confirmation.
- Paid cancellation — unchanged through the period, then readings stop with a deletion date when applicable.
- Remaining free places — confirmation explains continued capacity and duration.
- Eligible unpaid first charge — immediate end, no additional charge and possible history deadline.
- Confirmation dismissed — Keep plan leaves the subscription unchanged.
- Confirmed — booked end, or immediate return to the paywall for an unpaid start that ends access.
- Undo — Keep plan or Stay interval removes the booking, including a combined plan and interval move.
- Cancel future paid start — removes that booking while free coverage continues.
- Busy or refused change — disable repeat submission and refresh state after success or error.
