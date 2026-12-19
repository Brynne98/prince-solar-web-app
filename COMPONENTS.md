# Components

What the app already has. Before you build a piece of UI or write a helper, look here.
If something here is close, use it or give it a prop; don't make a second one.

`node scripts/reuse-check.mjs` (part of `npm test`) catches the common repeats: native
`<select>`, date inputs and checkboxes, `title=` tooltips, raw `.skel`, `confirm()` and
`alert()`, hand-drawn copies of icons, hand-made tooltip rows, meters, sign-in cards,
timeouts and saved-tab reads, an inverter vendor called outside its adapter (`_shared/brands/<brand>/`), a reader of the 5-minute blocks that still reads the old history tables, CSS classes nothing uses, a hidden or recoloured focus ring, an icon off the icon line or sizes, a transition or animation not timed with `--dur-*` and `--ease-*`, and a "Click here" email link. A line can opt out with a `reuse-check: allow` comment; give the reason
next to it.

How it is wired: every `public/*.jsx` is an ES module; a file imports what it uses from the
file that exports it (SOLAR-679 F15). `npm run build` (Vite) bundles them from `app.jsx`. `auth`,
`link`, `data`, `components` and `app` load first; `tabs` (with `flow` and `chart`) is a chunk of
its own that `app.jsx` imports once someone is signed in. So an early file never imports a late
one. Only `config.js` and `theme.js` (plain scripts, also on the static pages) share through
`window`: settings, `window.track`, `window.CURRENT_PLANT`, `window.setTheme`. The plant on
screen is `plantNow` (data.jsx). `npm test` type-checks the files (`jsconfig.json`).

Look and feel (sizes, colours, radii) is in `DESIGN.md`. This file is about code.

## Building blocks (`components.jsx`)

| Name | Use it for |
|---|---|
| `Card` | Any panel. Passes `className`, `style` and the rest through. |
| `StatTile` | A big number with label, unit, sub-line, optional `bar` and `loading`, `locked`, `info` (a (?) on the label). |
| `Segmented` | A row of 2 to 5 options, one selected. `block` fills the row. |
| `Switch` | An on/off control in a row. `busy`, `loading` (shows a skeleton). |
| `Toggle` | A labelled checkbox-style choice with a `hint`. `loading`. |
| `BusyButton` | A button whose text swaps while it works: `busy`, `busyText`. |
| `LegendChip` | A chart series chip that turns a series on and off. |
| `SectionTitle` | A heading with something on the `right`. |
| `Tip` | Hover or tap help on any element. Use instead of `title=`. |
| `SharePie` | A hollow pie of a day's parts with their sum in the middle and each part's kWh beside it. `splitRows` gives the parts: the card's usual rows always, 0.0 when the day has none (SOLAR-844). `empty`: a note for a day with nothing to share, in the bare ring's middle; the rows stay at 0.0, so the card keeps its height across midnight (SOLAR-345, SOLAR-844). `slots` (`splitSlots`): the most rows the card can list; `pieRows` centres the rows in that room, so a day without Not measured keeps the card's height (SOLAR-928). The only ring of parts. |
| `InfoDot` | The small (i) with a `Tip`. |
| `TipRow` | One line in a chart tooltip: `color`, `label`, value as children; `sq` for a square key. |
| `Meter` | A thin progress bar: `pct`, `color`. |
| `Skeleton` | A loading shape: `w`, `h`, `r`, `as`. |
| `SkelLine` | A one-line text skeleton: `w`, `h`, `max`. |
| `LockIcon` | The lock beside a locked plant's name. |

Formatting and dates (also `components.jsx`). The plant's today is `plantToday()` (data.jsx), never the viewer's clock:

| Name | Gives |
|---|---|
| `fmtPower`, `fmtPowerParts` | W/kW text, or `[number, unit]`. |
| `fmtGridPower`, `fmtGridPowerParts`, `gridWord` | Grid watts with no sign (SOLAR-791): `Importing`/`Exporting` by the sign, none at zero; `fmtGridPower` puts the word first (tooltips). |
| `battWord` | The battery's state in words, from the server's direction: Charging, Powering the house, Resting, Not known. The power flow and Equipment (SOLAR-803). |
| `solarWord`, `homeWord` | The power flow's line under Solar and Home's watts, from the server's shares now (plants.flow_shares): Solar (Mostly) powering the house / charging the battery / sending to the grid, Making power with no shares, under 5 W Sun is down at night else Not making power; Home All from / Mostly from / From x and y, under 5 W Not using power (SOLAR-904). |
| `fmtKwh`, `fmtEnergySmart`, `fmtEnergyParts` | kWh text, or `[number, unit]`: "123.4 kWh", from 1,000 "9,950 kWh", from 10,000 "12.3 MWh"; one function with the emails: `energyParts` in `supabase/functions/_shared/figures.ts`. The server rounds the same way (`plants.shown_kwh`) before it works out saved, independence and trends. |
| `fmtMoneySmart`, `moneySymbol` | Money in the plant's currency: "R123.40", from 1,000 "R9,950", from 10,000 "R12.3k"; one function with the emails: `moneyText` in `figures.ts`; the server rounds the same way (`plants.shown_money`). A trend's words (`TrendBadge`, the emails' trend line): `changeWords` there (SOLAR-794). |
| `pctParts` (`figures.ts`) | Independence as shown, one decimal, `["70.4", "%"]`; the app and the emails (SOLAR-794). |
| `fmtTime`, `fmtPlantTime`, `plantHour` | Times, in the plant's time zone where it matters. |
| `fmtDuration(mins)` | "2h 5m", "12 min". |
| `plantDateStr(tz, d)` (`plant-day.mjs`) | `d` as `YYYY-MM-DD` at the plant (`tz`, e.g. `plantNow.tz`); local time when `tz` is unknown. Today is `plantToday()`, not this. |
| `shiftDate(s, days)` | A `YYYY-MM-DD` moved by whole days. |
| `dayText(s, opts)` | A `YYYY-MM-DD` as "Mon 3 Nov", or with your own `Intl` options. |
| `plantLabel(p)` | A plant's name, or "Plant 123". |
| (none) | Battery temperatures come cleaned, with their hot/cold word, from the server (`plants.batt_temp`, `battTempWord`; SOLAR-794). Battery power is shown as the brand sends it, no threshold (SOLAR-705 B1). |
| `COLORS` | The series colours as `var(--…)`, so charts follow the theme: solar, home, grid, battery, charge. |
| `COLORS_TEXT` | The same colours for small text (a darker shade in light, SOLAR-427). |

## Account text and state (`supabase/functions/_shared/text.ts`, `link.jsx`)

Every line about accounts, logins, chosen plants, plans, prices, billing, the free week and
history kept or deleted, on a screen or in an email, comes from the text catalog, filled only
from the account's state. No count, price, plan name or date is worked out in JSX or email
code (SOLAR-641; `npm test` refuses the old billing reads, `PLAN_NAME` and hand-made prices).

| Name | Use it for |
|---|---|
| `AccountText` (`AT`) | The catalog: `_shared/text.ts`, typed, with zero/one/many forms. The screens import it as a module; so does notify. `money`, `day`, `forms`, `names` are its only formatters. A new line goes here. |
| `useAccount()`, `reloadAccount()` | The signed-in account's state (`api_account_state`, 0247), read once and shared; `reloadAccount` reads it again and tells every screen. |
| `ChooseDialog` | The one plant pick (link.jsx): `mode` `choose` (Plants, after a link, after a payment), `checkout` (the final choice before paying), `keep` (a smaller plan's plants). The count "1 of 2" over "plants chosen" at the title's right (`AT.pickCount`, SOLAR-959). `onBack`: a step inside the plans pop-up instead of its own pop-up. Which changes are confirmed in `SwitchConfirm`: `pickNext`. |
| `acctLogins(acct, keep)` | The account's plants under their logins, in `KeepPicker`'s shape. |
| `pickLogins(acct, mode)`, `pickNext(mode, going, coming)`, `pickWaiting(acct)` | What a pick lists (every plant, deleted ones too; `keep`: the chosen), when its button confirms first, and whether the pick after a payment opens (link.jsx). Tested in `scripts/billing-screen-test.mjs`. |
| `placesFree(acct)`, `mayPick(acct)`, `linkPick(acct, fresh)` | Places not yet taken (free week or plan); whether Choose plants has anything to do; after a link, the new plants turned on at once when they all fit, else the pick (`from="link"`: no confirm, plants already on can't be unticked) (link.jsx, SOLAR-781). Tested in `scripts/billing-screen-test.mjs`. |
| `PlansDialog({ acct, onClose })` | The plans pop-up: Monthly/Yearly switch, both plans as rows in one box (circle, places, fit, price), one sentence of what both include, one button, small print under it (SOLAR-953). Opens by itself once after the free week (app.jsx `Setup`) and from Billing (tabs.jsx). |
| `planRows(acct, view)`, `planStep(acct, row)` | The plans pop-up's rows: every plan at the monthly/yearly switch; a move takes that interval (SOLAR-675) and what a plan's button does first (`interval`, `keep`, `checkout`; `pick: false` goes on with no plants) (tabs.jsx). |
| `startPlan`, `bookChange`, `settlePayment`, `changeCard` | Pay for a plan or an upgrade (quote, review, card page), book or undo a change for the billing date, pay a failed renewal, change the card. |
| `outboxMail(m, unsub)` | An outbox email (`AccountText.mail`) laid out in `_shared/email.ts`'s look. |
| `alertLine(row)`, `alertPush(kind, line, plant, plants)`, `alertMail(event, plant, on)` | Every alert's words (SOLAR-645): the bell list's title, body and time from an `api_alerts` item's facts (`data`, `created`, `tz`), the pop-up's title and body, and the alert and login emails' parts. The database sends facts only (0264). `alertEmail(m, plantId)` in `_shared/email.ts` lays an email out; `popup(r)` in `notify/index.ts` builds a pop-up. Tested in `_shared/alerts_test.ts`. |

## Reading inverters (`supabase/functions/_shared/poller.ts`, `_shared/db.ts`)

The per-minute reading of a login, for any host that runs the poller (SOLAR-656).

| Name | Use it for |
|---|---|
| `SUNSYNK_CODES`, `sunsynkCode(code, group?)` (`_shared/brands/sunsynk/codes.ts`) | Every SunSynk fault and warning code (F01-F87, W01-W32), with the meaning per model group (hv, lv3, max, lp) where a manual says something else: SunSynk's name, plain words, a safe owner check, and the manual pages it came from (SOLAR-863). The one list for the app, fault emails and help pages. |
| `pollAccount(acc, jobs, ts)` | Read every inverter of a login's plants for one minute and save it (`poll_commit_v2`). `fetchInverter`, `readingRow`, `carryAllowed`, `canCarry`, `uploadNotDue`, `wantEndpoints`, `fetchInto`, `bankTodayTemps` are its steps. |
| `readAccount(acc, jobs, ts, opts)` | The read half of `pollAccount`: the row to save (`CommitRow`, `poll_commit_v2`'s arguments) and `finish(committed)` for what follows the save. `opts.cached` takes inverters read for many logins at once; `opts.lead: false` leaves the list refresh and plant sync to another read of the login. |
| `accountFailed(acc, jobs, e)`, `emailOutcome(result)` | A login whose read or save threw (marked, noted), and how a login's minute counts for `email_poll_step`. |
| `rpc(fn, args)`, `dbHandle()`, `useDb(handle)` | The database the SunSynk and reading code use: PostgREST (`postgrest`) unless a host gives its own `Db` once at start. `db` (supabase-js) stays for the callers outside the reading path. |
| `directDb(url)` (`_shared/pgdb.ts`) | A `Db` over one direct Postgres connection, answering as PostgREST does. For the always-on poller (stage 2); nothing uses it yet. |
| `setFleetCap(n)`, `watchCalls(f)` (`_shared/sunsynk.ts`) | A cap on SunSynk calls in flight across logins, and a listener on every call's time and result. |
| `private.device_ts(text)` | An inverter's upload time (`readings.device_time`) as a timestamp, or null when missing or impossible ('2026-02-30 ...'). Every reader of `device_time` goes through it; never cast it yourself (SOLAR-785). |
| `private.outage_start(plant, seen, after)` | One outage's start: `since`, the first Off minute after the last On, and `from`, that last On when over 3 min before. The Live tile (`now_build`) and the alert and email (`email_plant_apply`, which saves it on the notice the bell shows) read it; never work out an outage start yourself (SOLAR-816). |
| `private.upload_hold(plant, to, source)` | How long a row of each inverter holds when rows become time: 95th percentile of its gaps over 24 h x 1.25, 120-900 s, 360 s until 50 gaps are seen; `'live'` (uploads) or `'history'` (brand samples). Worked out hourly into `plants.inverter_holds` by `private.holds_refresh`; readers never call it (SOLAR-790). `usualHold` in `invhistory.ts` is the same rule for the history import (SOLAR-785). |
| `private.hold_s(plant, to, source)` | Each inverter's hold as of `to`: as stored for now (360 s until stored), worked out by `upload_hold` for a past window. What every reader that turns rows into time uses; never call `upload_hold` yourself (SOLAR-790). |

## Fake SunSynk (`supabase/functions/_shared/mock-fetch.mts`)

| Name | Use it for |
|---|---|
| `mockFetch(base, idOffset, url, init)` | Answers a fake (`@mock`) SunSynk call inside the function, with no network call. `_shared/sunsynk.ts` uses it for every fake call in production (SOLAR-637). |
| `watchMock(fn)` | Tests only: hears every fake call (path, login) and may answer one instead (a 502). The SunSynk call budget per inverter (`_shared/call_budget_test.ts`, SOLAR-794) counts with it. |

## Forms and sign-in (`auth.jsx`)

| Name | Use it for |
|---|---|
| `AuthCard` | A signed-out card: `title`, `sub`, `onSubmit`, `busy`. |
| `FieldLabel` | A field's label with its error or hint on the same row. |
| `useFieldErrors()` | `{ bad, setBad, flag, edited }`: which fields are wrong, cleared on edit. |
| `invalidProps` | `aria-invalid` and `aria-describedby` for a field. |
| `PasswordInput`, `PasswordField` | A password box with the eye, bare or with label. |
| `BotCheck` | Cloudflare's bot check box: `hold` (a ref; `await hold.current?.()` gives the `captchaToken` for a Supabase sign-in, sign-up, reset or resend), Unseen and out of the layout; opens in place only when Cloudflare needs a tap (SOLAR-974). Any new call to those needs one. No token (script blocked, no tap in 10 s): gives `undefined`, the call goes and Supabase decides. |
| `SignOutButton`, `signOutHere` | Sign out, as a button or a call. |
| `checkSession` | Moves a tab to sign-in when its session ended elsewhere or its account is gone. Runs when a tab is back on screen and when `must()` fails. |
| `explainAuthError` | A Supabase auth error as a sentence for people. |
| `restoreDeepLink` | An email's `?tab`, `?section`, `?plant`, `?pay`, `?add`, kept a day at load and put back in the address once signed in. A new deep-link key goes in `DEEP_KEYS`, not a keeper of its own. |

## A sign-up link (`plan-link.jsx`)

| Name | Use it for |
|---|---|
| `planToken`, `dropPlanToken` | The link's token in this page and its address, and putting it aside (SOLAR-768). |
| `PlanLinkGate` | Signed in, before the app: uses a new sign-up's link, asks anyone else, says why not. |
| `PlanLinkCard`, `DeadPlanLink`, `PlanGift`, `usePlanLink` | Its one-button card, the signed-out card of a dead link, what it gives over the sign-up form, and the read. Words: `AccountText.planLink`. |

## Dialogs and SunSynk (`link.jsx`)

| Name | Use it for |
|---|---|
| `Dialog` | Any modal. `label`, `onClose`, `keep` (no outside-click close), `busy` (dims, blocks closing), `size`. With `onClose` it draws its own X (`.pop-x`) top right (SOLAR-516); never add a second close button. No `onClose` (the working spinner): no X. A plain centred box on every screen, no bottom sheet and no touch handling of its own (SOLAR-882); the page behind an open pop-up does not scroll (CSS only, SOLAR-521). |
| `LinkForm` | The SunSynk sign-in form, inline (`compact`) or as a card. |
| `LinkDialog` | `LinkForm` in a `Dialog` with a `title` and `note`: add a plant, re-link, change login. |
| `PayReview` | The review before a saved card is charged: `r` is `AccountText.quoteReview`'s title, due and lines, `card` the saved card. Its `.pay-review-box` is also Billing's darker box. |
| `withTimeout(call, ms)` | A Supabase call that must give up: after `ms` it resolves as `{ data: null, error: { message: 'timed out' } }`. |
| `edgePost(path, body, signal)` | A POST to one of our edge functions as the signed-in user; returns `[response, json]`. |
| `mountNode(node)` | Render something into its own root outside the app (dialogs opened from plain code). |
| `payFailed(e, fallback)` | The toast for a payment or a booked change that failed, in `AccountText.refused`'s words. |

## Data (`data.jsx`)

Every Supabase read and write goes through a `fetch*` or `save*` here; don't call
`sb` (sb.js, the one client) from a screen. New ones use `must(call, fallback, failed)`, which throws on
an error and returns `fallback` when there is no row. `fetchFlags` and `saveFlag` cover
a row of on/off settings (email and push preferences); `saveFlag` sends its own event. `emptyText` is the message for a plant with no data yet.
`fetchDay(date, rev, rk)` is the one loader for a day's graph (SOLAR-717): today afresh, a past day once per plant until `rev` (the answer's `dayRev`) or a Refresh; pages take a picked day through `usePickedDay` (chart.jsx), never their own fetch.
`dayFor(day, date)` is a `fetchDay` series only when it is that day's (just past midnight today's can
still be yesterday's, SOLAR-648); `realPoints(day)` counts its buckets with a reading (a line needs two).
`dayPeak(day, 'pv' | 'load' | 'grid')` is the day's top minute and its time (SOLAR-676); never scan the 5-minute points for a peak.
`periodFigs(snap)` is every period's figures, the server's one set (plants.now_figures, SOLAR-795): `today` to `lifetime`, each with its kWh, flows, saved, independence and `trend`; lifetime's `counted` names the totals from the inverters' own counters; `since`, `days`. Today is 0 while a sending plant waits for its first reading (`waiting`, SOLAR-753) and never below 0. Every screen reads period figures here only (`reuse-check.mjs`).
The plant on screen's readings, today's series, periods, alerts and plant states come from one
store with one clock (`plant-store.mjs`, SOLAR-707): `store.request(reason)` (app.jsx) for every
ask, `store.need(period)` for a period's rows, `useUpdates(fn)` for a page with answers of its own
that should ask again after each update, `requestStates()` for the plant states, `pageClock.on(fn)`
for anything outside the store that follows the minute and coming back (the logins' re-read).
Asks within 300 ms are one update, committed at once. The plant's day is one rule (`plant-day.mjs`, SOLAR-769): `plantDay(answer, time)`, at the server's time
(`serverClock`, set from each answer's stamp; the store's `now`), in the plant's zone. The store turns
the page at the plant's midnight and tells `plantNow.day`; read the day with `plantToday()` and the
time, where a day or a reading's age is decided, from `serverClock.now()`. The phone apps use this file.
Tested in `scripts/midnight-test.mjs`.
No screen adds its own interval or
`visibilitychange` listener for readings (`npm test` refuses one). Tested in `scripts/plant-store-test.mjs`.
`watchRelease(clock, io)` reloads a page left open across a release (SOLAR-709), signed in or not: on coming back
and each 5th minute of `pageClock` it reads the live `config.js` version; `newer(live, mine)` past this page's reloads it once nothing is open.
Errors go to PostHog through `config.js`: `window.reportClientError(err, props)` for a
crash, `window.reportServerError(name, error, status)` for a failed Supabase call (`must()`
and the sign-in screens already call it; it drops refusals and offline).

## The shell (`app.jsx`)

| Name | Use it for |
|---|---|
| `Icon` | Any icon in `NAV_ICONS`: `<Icon id="next" />`. Add new icons to `NAV_ICONS`, not inline. A drawn icon elsewhere is `<svg className="ico">` (`ico-sm` for 14 px) with no width, height or strokeWidth of its own. |
| `useEscape(on, fn)` | Close something on Escape. |
| `usePopover()` | A menu or popover's open state, outside-click and Escape. Stays open while it leaves. |
| `useExit(on)` | `[shown, leaving]`: keeps a closing pop-up on screen for `--dur-fast` so its CSS can play it out. |
| `useSlow(waiting, ms)`, `lastPlantName()` | True once `waiting` has held 10 s; the plant last on screen here, by name, else the app's (header while the server can't be reached, SOLAR-874). |
| `motionMs(name)` | A `--dur-*` step in ms; 0 under reduced motion. |
| `MenuList`, `PickMenu` | A dropdown menu; `PickMenu` is the replacement for `<select>` (`disabled`: greyed, won't open). |
| `Sheet` | A phone bottom sheet. |
| `StatusBits` | The word of a status pill; no dot (SOLAR-556). |
| `fmtAgo`, `readAgo`, `useNow` | "5 min ago", "Read 2 h ago", a ticking clock. |
| `plantStatus` | A plant's status word, tone and reason, worded from the server's answer (`snap.state`, plants.now, SOLAR-705). Never work a state out in the browser: read the answer. |
| `StatusPill` | A plant's status in a word by its `id`: the plant menu's rows and Settings > Plants. The plant on screen reads its snapshot, the others the store's plant states (SOLAR-697). `quiet` (Plants): Live says nothing, the detail goes under the word; `skip`: a reason the login's line already says (SOLAR-954). |
| `usesGrid(cfg)`, `YES_NO` | "Uses the grid" as the owner set it, else the server's off-grid or not; the Yes/No options (First steps and Settings). |
| `StepField` | A number box with a unit, as in First steps. Battery and panel size are one total box (`STEP_SUMS`, `sumPatch`), no counts (SOLAR-1057). |
| `PlantSections` | Plant settings (SOLAR-1057): Grid, Export, Battery, Solar panels as Settings cards (`SettingRow` `.sset-row`, name and hint left, control right), a Yes/No first, one save bar. Low battery warning is set here, not in Notifications. |
| `FirstSteps`, `firstSteps(me, plantId)`, `setupLine(me, p)` | The Finish setup card per plant (SOLAR-1057): one row, a ring with "2/5", "Next:" and the next question; a tap opens `SetupDialog` there; it goes once every step is answered. Steps: grid, rate (not off-grid), size and reserve (with a battery), panels (SOLAR-963). `setupLine`: the plant menu's "Setup 1 of 5" under a plant's name. |
| `SetupDialog`, `StepForm`, `housePicture(id, v, shown)` | The setup pop-up (SOLAR-963): welcome, one question at a time over the line house (`house.js`, drawing `houseDrawing.ts`, shared with the phone app, which copies it), after the last question the next plant, or it closes; no end screen. Its height follows each question. Opens by itself once per own plant on its first reading (`prefs.firstSteps[id].asked`), and from the card. `StepForm`: one question's boxes, Skip / Next; Back is the arrow and plant name, the ring and "2 of 7" on the right. Grid and battery are Yes / No, saved on the tap. Each answer moves on at once and saves behind. |
| `stepNum`, `wholeNum`, `cfgFields`, `sumPatch` | Reading, checking and saving system config (size, panels, reserve, rate). |
| `savedTab`, `writeTab`, `TAB_KEY` | The last tab and plant, kept across visits. `writeTab` adds a history entry for a new page; pass `replace` for a change the app made itself. |
| `usePageHistory(tab, plant, onBack)`, `usePageTitle(tab)` | The address follows the page and Back/Forward show the entry's page; the browser tab reads "Solar · Prince Solar Hub" (SOLAR-515). |
| `toast(text)` | A short message in the bottom-right corner (bottom middle on phones). Use instead of `alert()`. The first sentence shows bold; any sentences after it go on the line below (SOLAR-638). `{ error: true }` for a failure (red), `{ info: true }` for a note that is neither (no tick). One sent just before sign-out shows on the sign-in screen. A red one sends `error_toast_shown` (SOLAR-588). Goes after 5 s; one with a link stays until closed (×, Esc). A click on any toast closes it. |
| `PageBoundary` | Wraps each page in `Frame`: a crash shows a card with Reload, not a blank screen, and goes to PostHog. |
| `openFeedback(report)` | The feedback box; `report` = { text, id } makes it "Report a problem" with the error attached. |
| `NotifRows` | The bell's alerts under day headings (Today, Yesterday, Mon 30 Nov), one row per event (SOLAR-727): the part's icon in a round tile with a tick (came back, ended) or cross (stopped, started) badge; the plant on a small line above the title with 2+ plants (not SunSynk or sign-in alerts), time right; the title, then the line. Unread rows shaded, title bold. Rows open nothing. The bell's head has the unread count and an Unread switch. Billing notices (`NoticeRows`) lead the Today group as cards with a button (SOLAR-353). The full Notifications page went in SOLAR-598. |
| `acctNotices`, `BillCards` | The account's notices (`AccountText.notices`: failed payment, plants to choose, the free week, a cancel's last days) with their actions; the cards at the top of Live, a red one on every page (SOLAR-878), and the bell's Today (SOLAR-641). A phone shows one card at a time, strip and billing together, the most urgent (SOLAR-878). On a phone each card shows `short` and `bodyShort` (SOLAR-384). |
| `NoticeCard` | Every notice to act on, one look (SOLAR-878): full width of the page column, tone bad/warn/info, round tinted icon, title + muted line, `acts` buttons (last one solid neutral, never green), optional ×, no line = slim one-line note. A narrow card puts the buttons under the words, 44 px tall. Wrap in `.notice-cards`. Used by `BillCards` and `HeadStrip`. |
| `HeadStrip` | A `NoticeCard` at the top of the page column, every page (grid questions on data pages only), one at a time: sign-in stopped (Reconnect), plant removed (Open Plants), the grid questions (off a day: Power cut / I switched it off, SOLAR-796; on 7 days with Uses the grid off: Keep off / Turn on, G3), the grid off (outage, slim) (SOLAR-872, SOLAR-878). |

## Charts (`chart.jsx`)

| Name | Use it for |
|---|---|
| `useChartSize` | A chart's width that follows its box. `fill`: its height too, never under the breakpoint's (the 30 days filling a card stretched to its row, SOLAR-928). |
| `useGlide` / `ticksIn` | Numbers (a scale's ends, today's bar) that glide to a new reading's over `--dur-slow`; a new key (day, plant, first data) or reduce-motion takes them at once. `ticksIn` keeps the ticks inside the gliding ends (SOLAR-960). |
| `useDayPicker`, `DateBar` | The day arrows and calendar above a day chart. |
| `CalendarPop`, `CalIcon` | The calendar. Use instead of a date input. |
| `dayFace(s)` | "Today", "Yesterday" or the date. |
| `seriesPath`, `seriesArea` | An SVG line or filled area from a series. |
| `ChartShell` | A day chart's frame: date bar, legend, plot area; the chart brings `plot` (null while there is nothing to draw), `chips` and its hover cards (SOLAR-707). |
| `rangeKwh`, `RangeTip` | A dragged range's kWh, [into, out of], and its card with the times and the shared duration words (SOLAR-801). |
| `Legend` | A chart's legend from `chips` ({ key, color, label, value, active, onClick }); `hold` keeps its height while the series load. |
| `liveOffFrom`, `lastSlot`, `gridOffMinutes` | A day's grid-off minutes from the server's minutes (api_grid_today; its offRuns are the band, SOLAR-818), grown to now from the server's outage start while the grid is off (SOLAR-421, SOLAR-705 G2). |

## Tabs and Settings (`tabs.jsx`)

| Name | Use it for |
|---|---|
| `MiniStat` | A small stat with trend, info and `loading`. |
| `DaysPanel` | The per-day bars with retry and the free-week lock. |
| `LoadFailed` | "Couldn’t load. Try again" for a part of a page whose answer failed (DaysPanel, Equipment). |
| `TabSkeleton` | A whole tab while it loads. |
| `ConfirmCard` | Any "are you sure". Inline or `modal`; `danger`, `busy`. Use instead of `confirm()`. |
| `KeepPicker` | A pick of plants, a card per login as on Plants (`.pl-card`, `acctLogins`): circles for exactly 1, else tick boxes; at `room` the other boxes can't be ticked; `min={0}` lets the last tick go (link.jsx). Inside `ChooseDialog`. `tag(p)`: a word on a plant's row (`Plan needed`, SOLAR-775). `lock(p)`: that row can't be ticked; with a tag the word stands in place of the box (`Deleting history`, SOLAR-659). |
| `PlanNote` | A tinted note in Billing's Plan card with its buttons right and an optional bold first line (failed payment, plants to choose, a booked change and its undo) (SOLAR-512, SOLAR-955). The Plan card itself is a `SettingsSection`: plan name and price in its shaded head. |
| `SettingsSection` | A Settings card with title, note and an `action`, all in its shaded head row, its rows under it (SOLAR-956). `head`: the section is the whole page, its title the page's. `bare`: its own cards under the title (Plants' login cards). |
| `SettingRow` | One row in a Settings card: `label`, `note`, `action`, `lead`. |
| `AppearanceSection` | Account's Theme switch: Device, Light, Dark. Calls `window.setTheme` from `theme.js` (SOLAR-318). |
| `PlantLine` | A plant's name with an "off" marker, in Settings lists. |
| `DayField` | A date box that opens `CalendarPop`. |
| `EqTable` | A table with a column per inverter: row label, then one cell each (`v`, `sub`, `cls`). Equipment's cards (SOLAR-392). |
| `EqSpark` | A small day chart in a tile: `vals` as `[minute, value]`, `lo`/`hi`, a `stroke` (with `fill` for an area) or `heat` for the temperature shading, `outages` shaded red (SOLAR-397). |
| `EqMore` | Rows folded under "More detail" (a native `details`); rows with no value are left out. |
| `invName(inv)`, `invRole(model)` | An inverter's name: the server's `name` (`private.inv_list`, the one rule alerts use too: the owner's alias, else "Inverter 1/2" in list order, main first by role; SOLAR-937, SOLAR-938), else the serial; its parallel role (M1, S2) as Main, Second. Equipment's cards and its day charts (SOLAR-936). |
| `scaleParts`, `totalTile`, `changePct`, `PERIODS` | Shared maths and pieces behind the Solar, Home and Grid tabs. |

## Edge function sending (`supabase/functions/_shared`)

| Name | Use it for |
|---|---|
| `Pacer`, `retryAfterMs`, `readRate` (`pace.ts`) | The one Resend pace in a run: `slot(deadline)` before each call, `learn(readRate(headers))` after every reply (calls left in the window go at once, none left waits for the reset; SOLAR-679 F14), `hold(retryAfter)` on a 429. notify's `paced()` does all three; notify-email's two lanes share one (SOLAR-645, SOLAR-682). |
| `mail_block`, `private.mail_blocked` (0281) | Addresses that bounced for good, complained or are on Resend's block list (`resend-webhook`, SOLAR-679 F13). `msg.email_guard` drops mail to them as "address blocked" (billing's too, since SOLAR-682). A new sender checks `private.mail_blocked(address)` too. |
| `sendEmail`, `EMAIL_URL`, `EMAIL_READY` (`outbox.ts`) | The one email sender (SOLAR-682): every email goes through it. The service behind it is `_shared/resend.ts`; a second service is a second file of that shape. |
| `sendOutboxOne` (`outbox.ts`) | One email call under its rows' own key (`msgKey` gives `ms-<id>` for `msg.outbox` emails); a 409 for a key already sent counts as sent. |
| `billing.given_plan`, `scripts/given-plan.mjs` | A free plan for one account (SOLAR-767): gives, extends and ends it, logged as `given_plan_*`. The only writer of `billing.grants`; the script finds the account by email and only reads unless `--write`. |
| `billing.book_plan`, `booked_sub`, `free_until`, `first_charge_unpaid` | A plan picked on a free plan with an end (SOLAR-767): `start_checkout` books it, as a plan row that starts that day and is charged then like a renewal. `free_until`: that end. `first_charge_unpaid`: such a plan whose first charge was refused; `billing.cancel` ends it at once (0340), never while a try is open (`try_open`). |
| `billing.outbox_put` | Billing says "send this" (SOLAR-682): an `email_queue` event, sent by the one queue. `billing.mail_check` holds or drops it at send, `billing.mail_facts` gives what it says. A new billing email kind is a row in `billing.outbox_kinds` and `msg.kinds`. |
| `errorMail` (`email.ts`), `error_notes_add`, `error_mail_take` | Error emails to admin@ by the 28 Nov rules (SOLAR-682 E1-E6): errors.ts counts every note, `error_mail_take` says which email is due, `error-alert` sends it. A failing job check goes the same way, once per failure (`private.checks_due`, SOLAR-758). A new outside-service error kind follows `private.error_outside`'s names. |

## CSS

Website pages outside the app (Terms, Privacy, PAIA, the help and feature pages of SOLAR-216 and SOLAR-490)
share `public/legal.css`. A new help or feature page copies one of them: header, lede, one
screenshot from `public/img/`, FAQ as `<details>` with matching ld+json, the `cta` section,
footer, and `welcome-track.js` with its own `data-screen`. Add it to `sitemap.xml` and `help.html`.

The floating surfaces (menus, the notifications panel, calendar, popovers, the save bar,
toasts, chart tooltips, info bubbles) share one rule and the `--pop-shadow`,
`--dlg-shadow` and `--tip-bg` variables; a new floating thing joins that rule. Spinners
use `@keyframes spin`. A white or black tint is `rgba(var(--ink-rgb), a)` or
`rgba(var(--shade-rgb), a)`, never a raw rgba, so it works in light and dark (SOLAR-318). Don't add a class that nothing uses: the check fails on it.
