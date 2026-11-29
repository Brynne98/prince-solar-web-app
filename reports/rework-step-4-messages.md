# Message rules (SOLAR-682), for Brynne to sign

Draft 29 Nov. Rows marked **Owner** are product choices for Brynne. The rest are usual practice
or rules already signed (the plant state page, the 28 Nov ticket comments), written here so the
code can be checked against one list.

## How every message travels

- **One queue.** Every owner email and pop-up is one row in one queue, with one retry, one
  send history and one send pace. Billing emails move into it from their own outbox.
- **The part that knows decides.** Alerts are due when the stored plant answer (`plants.now`)
  says so. Billing decides when a billing email is due. The queue only sends, retries and drops.
- **Checked again at send.** Each row is checked just before it goes: plant still on the
  account, plant chosen and not paused, switch on, address not blocked. A row that fails is
  dropped with its reason, never sent late.
- **One send interface.** Email goes through one sender (today Resend). Pop-ups go through one
  sender (web push). A second email service is one new file behind the same interface.
- **Outside the queue on purpose.** Sign-up, password reset and password changed stay with
  Supabase Auth, which sends them through Infobip.
- **Tests never send.** Without the live switch (`NOTIFY_LIVE=1`) nothing leaves; local runs
  use the local stack's mail catcher. Local runs send nothing to PostHog (SOLAR-704).

## Alerts to plant owners (email and pop-up)

Every owner of the plant gets one each, unless the row says otherwise. Each "down" has at most
one "back". A "back" goes only when its "down" went (email and pop-up paired on their own), and
always goes when it did, even after 24 h. A down and its back carry the time of the last good
reading as "since".

| # | Message | Sends when | Back when | Combines with |
|---|---|---|---|---|
| A1 | Grid down / back | 3 straight minutes Off (G4) | 5 straight minutes On | Never for an off-grid plant, or "Uses the grid" off. Not-known minutes don't count. |
| A2 | Readings stopped / back | No reading from the plant for 30 min, while we can still reach the brand | 15 min of readings with no gap over 10 min | **Folded** (A6): not sent when the plant's reason is login refused, brand down or plant gone. |
| A3 | One inverter stopped / back | One inverter quiet 30 min while another reports | As A2, for that inverter | Not sent while A2 is open for the plant. |
| A4 | Brand down / back ("SunSynk isn't answering") | Over half the brand's logins failing for 10 min (at least 3) | Not down for 15 min | One per owner per outage. The brand's name comes from the brand table, not the words. |
| A5 | Reconnect your login / reconnected | The brand refuses the login | See **Q1** | To the login's owner only, one email per login listing every plant on it. |
| A6 | One outage, one message | — | — | The first true reason wins, in the plant page's order: login refused, plant gone, brand down, then readings stopped. A later "readings back" is not sent when a reconnected or brand-back went for the same gap. |
| A7 | Shared plant stopped / back | The share login is refused | It reads again | To each owner of the shared plant; the login's own account gets nothing. |
| A8 | Panels stopped / back | A string under 1.5 V for 12 samples while another makes over 200 W | 15 min with voltage, on a minute with voltage | One message per inverter when all its strings stop together. |
| A9 | Battery hot | Over 45 °C for 3 minutes | Back: in the app's bell and pop-up only, no email | — |
| A10 | Batteries uneven | Over 10 points apart for 1 h, not shared banks | Back: bell and pop-up only | — |
| A11 | Quiet hours | **Owner (Q2)** | | |

Rules A1 to A10 (except A6) are today's, moved unchanged. Changing their thresholds is a separate
decision.

## Emails to account holders (email only)

| # | Message | Sends when | Dropped at send when |
|---|---|---|---|
| B1 | Welcome | Sign-up confirmed | A plant is linked first |
| B2 | Need a hand | 24 h after sign-up, no login added | A login was added |
| B3 | Add a plant reminder | Login added, no plant yet | A plant was added |
| B4 | 60 days of history ready | The first import is done | The plant left the account |
| B5 | Week / month / year report | 07:00 plant time, Monday / the 1st / 1 Jan | Switch off, plan doesn't include it, plant not chosen |
| B6 | Sharing stopped / plant no longer on your login | It happens | — |
| B7 | Account deleted | The account is deleted | — (address kept on the row) |
| B8 | Feedback reply copy | Feedback sent | — |
| B9 | Billing (17 kinds: receipt, purchase, refund, payment failed or due, payment reminder, card update / expiring / changed, change booked / undone, renewal soon, plan ended, free week ends soon / ended, history delete soon / deleted) | Billing's own rules, unchanged | Billing's own check at send, unchanged. Reminder kinds obey the reminders switch and carry one-click unsubscribe. |

## Error emails to admin@

Chosen 28 Nov ("email only what needs action").

| # | Rule |
|---|---|
| E1 | Our own fault: an email when the same error repeats 3 times in an hour, or a job fails outright. A one-off goes in the summary only. |
| E2 | Outside-service errors (brand timeouts, 5xx, network, rate limit; Resend's too): no email of their own. They go in one daily summary. |
| E3 | No "came back" email for an error that comes and goes. |
| E4 | One email per burst: the first due error waits 10 minutes, and everything due in that time goes in the same email. A release's hiccups land in one email. |
| E5 | Errors from tester-only plants and local runs never count. |
| E6 | Daily summary: **Owner (Q3)**. |

These emails go through the same queue to admin@. PostHog keeps every error with its trace, but
stops emailing. If the queue itself is broken, Better Stack's heartbeat pages the phone (DEPLOY.md).

## Questions for Brynne

1. **When does "reconnected" go?** Today it goes the moment the login is accepted, then a second
   "readings back" can follow (the 28 Nov double email). Recommended: send it once readings
   arrive again, and name both ("Reconnected. Readings are back since 21:34"). No second email.
   Against: if the inverters stay quiet after a good sign-in, the owner hears nothing until they
   report; the screens still show "Reconnected".
2. **Quiet hours?** Today alerts go at any hour. Recommended: no quiet hours. A grid outage at
   02:00 matters for the battery, and phones have their own do-not-disturb. Against: a pop-up
   at night for a 4-minute dip can annoy; owners can switch grid alerts off.
3. **Daily error summary: when, and when empty?** Recommended: 07:00 SAST, only when there is
   something in it. Against: an empty day sends nothing, so a broken summary looks the same as a
   quiet day (Better Stack still pages for a dead queue).

## Taken by me (say if not)

- **Email service:** Resend stays the one email service for now, behind the new interface. The
  ticket says Infobip on live. Infobip's email API has no repeat-safe send key, so a retry after
  a lost answer could send twice; it would need its own dedupe first. It becomes one file when
  wanted.
- **Billing mail moves into the one queue** with its own rules kept in Billing. Its sends,
  retries and history move.
- **The error-alert function and PostHog's email-on-new-error hook are removed** once the new
  error emails are live.
