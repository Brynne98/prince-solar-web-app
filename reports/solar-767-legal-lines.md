# Legal page lines for SOLAR-767 (approved, 3 Dec 2026)

Approved by Brynne and on the pages of t3/release-rehearsal-2. They go live with R-F, not before. "Last updated" on both pages is set on R-F's release day. Checked against the code on t3/release-rehearsal-2. No lawyer has read them.

## 1. Privacy, Emails, Offers and reminders

Present:

> **Offers and reminders:** 2 days before your free week ends, the day it ends, and when you have no plan: 14 days after your free week or paid plan ended, 3 days before your history is deleted, and after it is deleted. Each has an unsubscribe link.

Approved:

> **Offers and reminders:** 2 days before your free week ends, the day it ends, 14 and 2 days before a free plan ends if you haven't booked a plan, the day it ends, and when you have no plan: 14 days after your free week, free plan or paid plan ended, 3 days before your history is deleted, and after it is deleted. Each has an unsubscribe link.

Why: 767 sends these mails as reminders, so they carry the unsubscribe link (`outbox_sweep`, `text.ts`: `free_ends_soon`, `free_ended`). None of the two early ones when a plan is booked. The 14-day and 3-day mails go after any ended plan.

## 2. Privacy, How long we keep it, Readings with no plan

Present:

> the free week is 7 days from when you add your first plant. When it ends, or when a paid plan ends, we stop reading your plant. We keep the readings we have for 30 days, then delete them. If another account has the same plant, they stay while that account has a plan or a free week, and for 30 days after it ends.

Approved:

> the free week is 7 days from when you add your first plant. When it ends, or when a free or paid plan ends and no other plan goes on, we stop reading your plant. We keep the readings we have for 30 days, then delete them. If another account has the same plant, they stay while that account has a plan or a free week, and for 30 days after it ends.

Why: a free plan's end stops readings and starts the same 30 days. A paid plan cancelled while a free plan runs doesn't stop them (`screen_state`: `free_after`). In the last sentence "a plan" already covers a free one.

## 3. Terms, Plans and payment, how a plan is started

Present:

> Each plan shows its price. Starting a plan opens Paystack's payment page with the total. Close that page to back out. Nothing is charged until you pay there. Moving to a bigger plan or to yearly with a saved card shows you the total and the card first. Nothing is charged until you confirm.

Approved (one line more after it):

> On a free plan you book a paid plan. It starts, and its first payment is taken, on the day the free plan ends. We show you the price and the date first. With no saved card, Paystack's page takes R1 to save your card, which is paid straight back. Cancel the booking in the app before that day and the price is never charged.

Why: `book_plan` writes the plan for the free plan's end; with a card it books at once, without one it makes a card check first (R1, refunded). The price and any launch price are kept from the booking.

## 4. Terms, No refunds and the cooling-off line

Present:

> No refunds, except for a yearly plan ended early (below). A paid plan starts as soon as you pay, at your request, so the 7-day cooling-off period in section 44 of the Electronic Communications and Transactions Act does not apply (section 42(2)(d)). Use the free week before you pay.

Approved:

> No refunds, except for a yearly plan ended early (below) or where the law gives you one. A plan you buy starts as soon as you pay, at your request. You can cancel a booked plan free until it starts. The 7-day cooling-off period ends when the plan starts. Use the free week or the free plan before you pay.

Why: a booked plan starts at the free plan's end and is charged by the daily run on that day. Until then it can be cancelled at no cost (`billing.cancel`). The cooling-off sentence is Brynne's wording, with no act named; the code can't prove it.

## 5. Terms, Cancel any time

Present:

> Cancel any time in the app (Settings, Billing). Your plan runs to your billing date, then ends. Nothing more is charged. Your readings are deleted 30 days later.

Approved:

> Cancel any time in the app (Settings, Billing). Your plan runs to your billing date, then ends. Nothing more is charged. Your readings are deleted 30 days later, unless a free plan goes on. If the first payment of a booked plan has failed, cancelling ends that plan at once, and we stop reading your plant. Nothing is owed for it. While a payment is still being processed, you can cancel once it has been answered.

Why: `billing.cancel` deletes a plan whose first charge was never paid and voids its bill; the free plan then ends at that moment and the 30 days start. It refuses while a try is open (`try_open`). A payer who also has a free plan keeps readings until it ends.

## 6. Privacy, Account changes (the log)

Present:

> We log each change to your plants, logins and plan: what changed, when, and who made it (you, our systems or support), with no readings and no card details. We use it to answer questions about your account and to slow history loading when plants are switched often. The log stays after you delete your account. It holds your account's ID, your plants' IDs and names, and your bills' IDs and plan changes.

Approved (last sentence only):

> It holds your account's ID, your plants' IDs and names, your bills' IDs and plan changes, and, if we gave you a free plan, its dates, number of plants and why we gave it.

Why: `given_plan` writes the end, places and reason ("launch tester") to the account log, which stays after a delete (`delete_account` removes the plan itself). Never put a name in the reason.

## Also approved

Terms:
- Free week: "After it, with no free or paid plan, we stop reading your plant and delete its readings 30 days later."
- New: "We may give you a free plan until a date we show you. It costs nothing and ends on that date. We may extend it, which moves the start of a booked plan, or end it early if no plan is booked." (`given_plan`)
- "If a renewal, or the first payment of a booked plan, fails, we email you the date to pay by..." (rest as it was; `run_one`)
- "Paid plans are charged monthly or yearly, in rands, at the price shown when you buy or book (see the pricing page)." The link is on "pricing page" (`price_shown`).

Privacy, Payments:
- "When you buy or book a paid plan, Paystack takes your card details"
- "Booking with no saved card, or changing your card, takes R1 on the new card, which Paystack pays straight back."
- "If you buy or book at an offer price, such as the launch price, we keep which offer..." (a cancelled booking's offer stays in the account log)

Every line was checked against the code of t3/release-rehearsal-2; none was left out as untrue. "On the day the free plan ends" holds for plans given by scripts/given-plan.mjs: it ends them at midnight, and the job runs that morning.

Privacy, offer line: "If your paid plan ends, the offer ends with it. If the first payment of a booked plan failed and you cancel, you can still get the offer while it runs and has places left." (`cancel` deletes the plan, `offer_for`)
