# SOLAR-372 end-to-end test, 13 Dec 2026

Production at v0.78.175 to 180 (no payment made). Billing in depth on a local stack with the Paystack test key.
Screens: `reports/solar-372-shots/`. Times SAST.

## A. Production (app.princesolarhub.co.za)

| # | Step | Result | Proof |
|---|------|--------|-------|
| A1 | Sign in by one-time link (+test2, +test) | Pass | pane |
| A2 | Sign-in screen, 390 and 1280, light and dark | Pass | sheet-signin.png |
| A3 | Wrong password | Pass on production by hand in the pane (bot check finished): "Email or password is wrong". Also pass on local stack | prod-wrong-pw.png (local only, shows test address) |
| A4 | 12 pages x 390/1280 x light/dark (+test2, 46 shots) | Pass: 0 console errors, no sideways scroll, no NaN/undefined/null, no stuck loading | sheet-390-*.png, sheet-1280-*.png, sheet-tall-*.png |
| A5 | Ended plan account (+test) | Pass: "Your Home plan has ended" cover, billing "Home ended on 18 Nov 2026", R49 refund listed, history kept until 7 Jan 2027 | sheet-t1-*.png |
| A6 | Link a SunSynk login (beach@mock) | Pass: "Login added", Beach house chosen 3 of 5, history loading %, live in ~2 min | pane |
| A7 | Just-linked plant before first reading | Fail: reads "Paused", then "Offline" | SOLAR-968 |
| A8 | Remove a login | Pass: pop-up "Beach house: history deleted now", plant gone, 2 of 5 chosen | pane |
| A9 | Bell list | Pass: No readings / Readings back pairs for away@mock, "Nothing came in for 1h 11m" | pane |
| A10 | Notifications switches | Fail: switch reads on while that alert's emails are off | SOLAR-967, fixed in v0.78.177 |
| A11 | Emails (Gmail, +test2) | Pass: 60-days, weekly and monthly reports, No readings / Readings back; fresh pair 13 Dec 23:16 and 23:25 after the readings switch went back on | Gmail, msg.outbox |
| A12 | Billing up to pay: plans pop-up, Continue, confirm "Start Family: R199 a month from 12 Mar 2027, Visa 4081" | Pass, Cancel pressed, no payment | pane |
| A13 | Low battery alert (Away home, away@mock, charge 20%) | Pass: level set to "Below 25%" in Notifications 23:35; email "Battery at 20% at Away home" sent 23:37 and in Gmail; bell "Battery low, 20%, below your 25%"; push dropped "no device" (expected). Level set back to Off | prod-battery-low-bell.png, msg.outbox |
| A14 | Grid down / back alert (gridoff@mock, Grid test home, v0.78.180, SOLAR-972) | Pass: fake outage 01:15 to 01:20 on 14 Dec. Email "Grid down at Grid test home" (Off since 01:15, battery 50%) sent 01:16; "Grid back at Grid test home" (off for 5 min, 01:15 to 01:20) sent 01:21; both in Gmail. Bell "Grid off, Battery 50%" and "Grid back, Off for 5 min". Push dropped "no device" (expected). Login removed after | prod-grid-string-bell.png, msg.outbox |
| A15 | Panel string dead / back alert (string@mock, String test home, v0.78.180, SOLAR-972) | Pass: string 2 at 0 W from 01:15 to 01:20 while string 1 made 300 W. Email "Some panels stopped producing at String test home" (String 2, no power since 01:15) sent 01:16; "Panels producing again at String test home" (String 2 off for 5 min) sent 01:21; both in Gmail. Bell "Panels stopped, String 2 stopped" and "Panels back, String 2 back after 5 min". Login removed after | prod-grid-string-bell.png, msg.outbox |

## B. Billing, local stack, Paystack test key

| # | Step | Result | Proof |
|---|------|--------|-------|
| B1 | functional-mock suite: renewals, retries day 0/3/7/14, day 15, hard decline, card update, pay now, pending, upgrade/downgrade/booked/undo, monthly to yearly, cancel/undo, delete refused while paid or past due and allowed after cancel, restart at list price, refunds, notices, launch cap, emails, disputes, booked plan | Pass 136/136, run twice | mock-run logs |
| B2 | functional-real with Paystack test cards paid in the pane: Home yearly R490, Family monthly with bank check, declined card, renewal on saved card, invalid authorization, prorated upgrade, R1 card check refunded, hand refund, 10x notice | Pass 13/13 | real-run log |
| B3 | billing-state-test on a clean database (free week, plant places) | Pass 1,732 checks, 0 failed | state log |
| B4 | billing-state-test on a database left dirty by B1/B2 | 6 fail (Y6, P10b x2, P13, O1, O6). Test needs a clean database; not an app bug | state2 log |
| B5 | Billing screens per state, 390/1280 light/dark: Home monthly, Home yearly, Family yearly, past due with card, past due no card, refund shown, ended, ended with dispute owed, no plant | Pass: 36 shots, no errors, no sideways scroll | sheet-bill-phone.png, sheet-bill-desk.png |
| B6 | SOLAR-967 fix on local: email off + no push row reads off, other alerts read on | Pass | solar-967-after.png |

## Bugs

- SOLAR-967 Notifications switch reads on while emails are off. Released in v0.78.177 (9368226), reviewed by Sol, Neon and Qwen: no problems. npm test 0. Done.
- SOLAR-968 Just-linked plant reads Paused then Offline before its first reading. Server side, with w67.
