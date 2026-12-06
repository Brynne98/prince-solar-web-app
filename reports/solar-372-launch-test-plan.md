# Launch test plan (SOLAR-372)

Updated 6 Dec 2026 on v0.78.28 (migrations to 0383). Replaces the 2 Dec plan (branch t3/solar-372-launch-test-plan,
e45e9274, never merged). Plan only: nothing here has been run since 2 Dec.

**What changed since 2 Dec.** Every branch that plan listed is on main except t3/spread-midnight-rebuild (742, 3 commits),
so its part A (merge a release candidate) is gone: main is the candidate. +test4 and +test5 were deleted on 6 Dec
(SOLAR-750); +test and +test2 stay until launch day. Sign-up links (SOLAR-768) are live; their live test passed on 5 Dec
except Google sign-up. The go-live clean-up now keeps real testers (any address that isn't brynneprince98+test/+testN).

**Money.** Live runs on the Paystack LIVE key since 10 Nov. No test card works there. Any payment on live is real money.
Billing rules are proved locally (stand-in and TEST key); live gets only the smallest real-money set (G), paid by Brynne.

**Accounts.** +test (T1: pages, linking, alerts; in private.test_users and TESTER_USERS) and a fresh
brynneprince98+testN for payments (T2, added to private.test_users before it pays, or it takes a launch place).
Never plants 538820, 495944 or logins d0adadfe, ac230374, 8b2d208c. Leave real testers' accounts alone.
**Marks.** W worker, B Brynne. L local stack, T live tester, P live read only. `!` writes tester rows on live.

## 1. Billing without money (local, first)

| # | Do | Expected | Proof | Who | Where | Suite |
|---|---|---|---|---|---|---|
| 1 | `npm test`, `test:deno`, `test:state` on a stack built from every migration, near 02:00, 11:30 and 23:50 SAST | Exit 0 each time | Exit codes | W | L | all |
| 2 | `billing-e2e/run.sh` mock | Renewals, retries 0/3/7/14, day 15, pending, upgrade, downgrade, cancel, undo, refunds, disputes | Exit code | W | L | functional-mock |
| 3 | `run.sh` real (TEST key, card pages paid in the pane) | Bank check; declined then paid; same plan yearly; refund looked up before a resend | Exit code | W | L | functional-real |
| 4 | `run.sh` stress 500 and 5,000; offer and refund races 20 times | 0 double charges; launch cap 40 of 40 | Exit codes | W | L | stress, offer-race-test, refund-race-test |
| 5 | Every billing state on screen, 390 and 1280 px, light and dark: free week, last day, Home, Family, yearly, booked change, past due, refused card, ended, owed, refund, dispute, sign-up link waiting | Words, price and date true; each button does what it says | Shots | W | L | billing-screen-test (rules only) |
| 6 | Monthly to yearly on day 0, 10, last day; repeat tap; two tabs; booked cancel; past due; open checkout; yearly to monthly | One charge, year from payment; yearly to monthly waits | Shots + exit code | W | L | billing-state-tests |
| 7 | Pop-up opened 23:58, paid 00:02; year paid 23:59 on the last day | New sum shown then charged; year kept, month refunded once | Recording, exit code | W | L | S762, S763 |
| 8 | Owed refund with a dispute: won, lost, never closed; yearly renewal mail at day 61/60/59 | Waits; sent once or not; one mail at 60 days | Exit code, email shot | W | L | RF5-RF7, renewal_mail_test |
| 9 | Delete while paid; delete with unshared and shared plant, `LET_GO_ON` 0 then 1 | Refused while paid; 1: settings, location, name, tariff go, a shared plant keeps them | Exit code | W | L | plant-let-go-test (63 checks) |

## 2. Real money, live (Brynne's own card, one sitting, on T2)

The worker reads screen, webhook log and email after each step. Another sum on the page: stop. Launch price R49; list
price on T2 means R99 + R891 + R1: stop and ask.

| # | Do | Amount | Expected | Who |
|---|---|---|---|---|
| 10 | Pay Home monthly `!` | R49 | Home, receipt, webhook 200 | B |
| 11 | Same day: Home yearly on the saved card `!` | R441 | Pop-up and charge equal; year from today; one receipt | B |
| 12 | Change card (same card is fine) `!` | R1 | One card; R1 sent back by the app, once | B |
| 13 | Delete T2 while paid, then cancel `!` | 0 | Refused, cancel named; then allowed; "ends" email | W |
| 14 | Refund R441 and R49 in the Paystack dashboard `!` | -R490 | Notices 200; one email each; both bills "Refunded"; plan stays | B |
| 15 | Delete T2 in the app `!` | 0 | Signed out, one email; payments kept with no account | W |

Out R491, back R491. Card fees may not come back. Passes when the notices arrive, not the bank line.
Already passed live: renewal on a saved card (23 Nov), refund email and webhook (11 Nov).

## 3. Sign-up, linking, pages (live, +test)

| # | Do | Expected | Who | Where |
|---|---|---|---|---|
| 16 | Fresh +testN: sign up, Turnstile, confirm link, welcome email; wrong password, reset, change password, second device `!` | Plain errors; other device signed out; emails arrive | W | T |
| 17 | Google sign-in, new and onto an email account; sign-up link with Google (SOLAR-768) `!` | One account each; link claimed | B | T |
| 18 | +test: `solo@mock`, `installer@mock` (pick 1 of 5, switch), `refused@mock` (Reconnect, remove) `!` | Reading in 2 min; history %; places right; one word per state | W | T |
| 19 | Every page at 390 and 1280, light and dark: Live, Solar, Home, Grid, Equipment, settings, Account, Billing, plans, bell | No sideways scroll, NaN, blank card or console error; same figure on every card | W | T |
| 20 | Real SAST midnight 23:55-00:15 | 0.0 kWh, R0, Independence a dash; offline plant a dash | W | T |
| 21 | `quiet@mock`, `down@mock` an hour each; pop-up on the iPhone `!` | One notice, one "back"; bell and email agree; pop-up opens the plant | W, B | T |
| 21b | `away@mock`: logger silent 70 min (minute 15 of an even JHB hour to minute 25 of the next) `!` | "No readings" at 60 min, then one "back"; bell and email agree (SOLAR-772) | W | T |
| 22 | Mail in Gmail and Outlook | Inbox; SPF, DKIM, DMARC pass | W | T |

## 4. Launch day (each on Brynne's say-so; DEPLOY.md "Going live")

| # | Do | Expected | Who |
|---|---|---|---|
| 23 | Sign-in mail stays on Resend (Brynne, 6 Dec; Infobip later, SOLAR-658): a +test reset arrives through Resend | Config reads smtp.resend.com | W |
| 24 | Tester secrets off; clean-up dry run read, then run; redirect list; mail limit stays 30 | Read back each | W |
| 25 | `LET_GO_ON` = 1 after `reports/solar-749-first-run.sql`; privacy lines in the same release | List read first; lines true | W |
| 26 | 24 h after: plant-now, save timeouts, late commits, string check (read only) | Worst under 3.5 s; 0 timeouts | W |

## Not covered

A real dispute or decline on live; a real yearly renewal or 60-day email; a real second owner with a real SunSynk
login; Supabase's in-place restore (SOLAR-751 part 2 is a clone); real load of 500 plants; phone apps.

## Go / no-go

1. Part 1 exits 0 throughout; 0 double charges.
2. Steps 10-12 charge exactly the sum shown; 14 has both notices and one email each.
3. Delete refused while paid, then works; `LET_GO_ON` on with privacy lines true.
4. Sign-up, reset, Google and sign-up links work; sign-in mail arrives through Resend.
5. No open money, privacy or data-loss bug; every launch ticket Done or moved by Brynne.

About 20 worker hours, 1 h of Brynne (step 10-14, 17, 21). A money, privacy or data-loss fail stops the run.
