# Message rules (SOLAR-682)

**Signed by Brynne, 2026-11-29: 1A, 2A, 3A, and Resend stays (Q4).** (Q2 corrected by Brynne the same day, from 2B to 2A.) The answers are under
"Signed answers" below; the questions as put stay after them.

Draft 29 Nov, checked by Sol and Neon the same day and changed after their findings. The
questions for Brynne are at the end, labelled 1 to 3. Everything else is usual practice, a rule
already signed (the plant state page, the 28 Nov ticket comments), or today's behaviour moved
unchanged. It is written here so the code can be checked against one list.

## How every message travels

- **One queue.** Every owner email and pop-up is one row in one queue, with one retry, one
  send history and one send pace. Billing emails move into it from their own outbox. Billing
  keeps its own rules: when a billing email is due, what holds it, and what drops it at send.
- **Checked again at send.** Each row is checked just before it goes. A row that fails is
  dropped with its reason, never sent late. The checks: plant still on the account, plant chosen
  and not paused, the owner's switch for that kind on, address not blocked, not too old.
- **"Back" pairs with "down".** A "back" goes only when its "down" went to that person, on that
  channel (email and pop-up pair on their own). It waits while its "down" is still queued. The
  same send checks apply to it: an owner who switched an alert off, removed the plant or paused
  it gets no "back" either.
- **One send interface each.** Email through one sender (today Resend), pop-ups through one
  sender (web push). A second email service is one new file behind the same interface.
- **Outside the queue on purpose.** Sign-up, password reset and password changed stay with
  Supabase Auth (sent through Infobip). Error emails to admin@ (E below) send directly, so a
  stuck queue can't hide its own errors.
- **Tests never send.** Without the live switch (`NOTIFY_LIVE=1`) nothing leaves; local runs use
  the local stack's mail catcher. Local runs send nothing to PostHog (SOLAR-704).

## Alerts to plant owners

Email and pop-up unless the row says otherwise. Every owner of the plant gets one each, unless
the row says otherwise. A "down" and its "back" carry the time of the last good reading as
"since". Thresholds are today's, moved unchanged; changing one is a separate decision.

| # | Message | Sends when | Back when |
|---|---|---|---|
| A1 | Grid down / back | 3 straight minutes Off. The first state seen after a link is taken silently. Never for an off-grid plant, or with "Uses the grid" off. | 5 straight minutes On. Not-known minutes don't count. |
| A2 | Readings stopped / back | No reading from the plant for 30 min, while a login on it was tried in the last 3 min. Not during the brand's outage, nor 15 min after it. | 15 min of readings with no gap over 10 min |
| A3 | One inverter stopped / back | One inverter quiet 30 min while another reported in the last 15 min | As A2, for that inverter |
| A4 | Brand down / back | Over half the brand's logins failing for 10 min, at least 3 of them (or all, when fewer than 3 were tried). One per owner per outage. | Not down for 15 min |
| A5 | Reconnect your login / reconnected | The brand refuses the login. To the login's owner only, one email listing every plant on it. | The first plant on the login reads again (1A) |
| A7 | Shared plant stopped / back | The share login is refused. To each owner of the shared plant; the company login's own account gets nothing. Email and pop-up, on the same switch as "Reconnect your login" (3A). | The share login is accepted again |
| A8 | Panels stopped / back | A string under 1.5 V and 5 W for 12 samples, while another string makes over 200 W, and only once the string itself has made over 200 W. One message per inverter when all its strings stop together. | 15 min with voltage, sent on a minute with voltage |
| A9 | Battery hot | Over 45 °C for 3 minutes | 15 min at 43 °C or below. The "back" is a pop-up and a bell line, no email. |
| A10 | Batteries uneven | 10 points or more apart for 1 h; not for shared banks | 15 min under 8 points. Pop-up and bell, no email. |

**A6. One outage, one message** (28 Nov comment). The stored plant answer (`plants.now`) names
the reason, in the signed order: plant gone, login refused, reconnected, brand down, our side,
then inverters not uploading.

- "Readings stopped" (A2, A3) is not sent while the plant's reason is any of the first five.
  Each of those has its own message, or is ours to fix.
- A "readings back" is not sent when a "reconnected", "shared plant back" or "brand back" for the
  same gap went to the same person from 30 min before the readings returned, or is still queued.
  That other "back" already says it. When readings return later than that, the "readings back"
  is news and goes.
- "Reconnect your login" always goes, even when "readings stopped" went first: the owner must act.

A brand's name in the words comes from the brand list, not the template ("SunSynk isn't
answering" stays as it reads today for SunSynk plants).

## Emails to account holders (email only)

| # | Message | Sends when | Dropped at send when |
|---|---|---|---|
| B1 | Welcome | Sign-up confirmed | A plant is linked first |
| B2 | Need a hand | 24 h after sign-up | A login was added, unless plants are still waiting to be chosen |
| B3 | Add a plant reminder | 7 days after sign-up | A login or a plant was added |
| B4 | 60 days of history ready | The first import is done | Plant left the account, not chosen or not read |
| B5 | Week / month / year report | From 07:00 plant time, Monday / the 1st / 1 Jan, for plants linked before the period began | Switch off, plan doesn't include it, plant not chosen |
| B6 | Sharing stopped / plant no longer on your login | The plant has been missing from the login's list past the grace time | — |
| B7 | Account deleted | The account is deleted (address kept on the row) | — |
| B9 | Billing, 16 kinds: receipt, payment failed, payment due, payment reminder, card update, card expiring, card changed, refund, change booked, change undone, renewal soon, plan ended, free week ends soon, free week ended, history delete soon, history deleted | Billing's own rules, unchanged | Billing's own check, unchanged. Free-week and history-delete kinds obey the reminders switch and carry one-click unsubscribe. |

To hello@ (staff): **B8** a user's feedback, reply-to the user, screenshot attached.

## Error emails to admin@

Chosen 28 Nov ("email only what needs action"). Sent directly, not through the owner queue.

| # | Rule |
|---|---|
| E1 | Our own fault: one email when the same error comes 3 times in an hour, or a job fails outright (an uncaught crash, or a new web-app error). Then not again for that error for 24 h. A one-off goes in the summary only. |
| E2 | Outside-service errors (the brand's timeouts, 5xx, network and rate limit; Resend's too; history the brand no longer has): no email of their own. They go in the daily summary. |
| E3 | No "came back" email. A fixed error that returns is counted like any other. |
| E4 | One email per burst: the first due error waits 10 minutes, and everything due in that time goes in the same email. A release's hiccups land in one email. |
| E5 | Errors from tester-only plants and local runs never count. Counting happens before the hourly cap on PostHog reports, so repeats are seen. |
| E6 | Daily summary at 07:00 SAST: every error of the last 24 h with its count, only when there is one. |
| E7 | Kept as is: PostHog's own alert on `job_check_failed` (DEPLOY.md), and Better Stack's paging. |

PostHog keeps every error with its trace and still calls `error-alert` for web-app errors;
`error-alert` now counts them instead of mailing each one.

## Signed answers (2026-11-29)

1. **1A.** "Reconnected" goes when the first plant on that login reads again, naming the login
   and that plant ("Reconnected. Readings are back since 21:34"). One email per gap, never a
   second. A login with no plant sends it at once.
2. **2A. No quiet hours.** Alerts go at any hour, email and pop-up; none is held.
3. **3A.** Shared plant stopped / back also sends a pop-up, on the same switch as "Reconnect your
   login".
4. **Q4.** Resend stays behind the send interface.

## Questions for Brynne (as put, 29 Nov)

1. **When does "reconnected" go?** Today it goes the moment the login is accepted. A second
   "readings back" can follow (the 28 Nov double email).
   Recommended: send it once the first plant on that login reads again, naming both
   ("Reconnected. Readings are back since 21:34"). A login with no plant sends it at once.
   Against: if the inverters stay quiet after a good sign-in, the owner hears nothing until they
   report; the screens still show "Reconnected".
2. **Quiet hours?** Today alerts go at any hour, email and pop-up.
   Recommended: no quiet hours. A grid outage at 02:00 matters for the battery, and phones have
   their own do-not-disturb.
   Against: a pop-up at night for a short dip can annoy; owners can switch grid alerts off.
3. **Pop-ups for a shared plant?** Today "shared plant stopped / back" is email only, unlike
   every other outage alert.
   Recommended: pop-up too, same switch as "Reconnect your login".
   Against: shared-plant owners can't fix it, so a pop-up only tells them earlier.

## Taken by me (say if not)

- **Email service: Resend stays** behind the new interface. The ticket says Infobip on live.
  Infobip's email API has no repeat-safe send key, so a retry after a lost answer could send
  twice, and its bounce webhook differs. It is one file plus a dedupe when wanted. For the
  control thread to confirm.
- **Billing mail moves into the one queue**, with its holds, its send-time check, its facts and
  its unsubscribe kept in Billing. A billing email with no end date gets 7 days. It is tried
  again until then, as every other email is, not 5 times; a refused address fails at once.
  An email already tried under the old billing key goes again under that key, so it is never
  sent twice.
- **A3 then A2:** an inverter stopped and then the whole plant: both are sent, as today; they are
  different facts.
