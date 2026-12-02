# Plant state rules (SOLAR-705), signed by Brynne 2026-11-29

Reviewed by Sol and Neon on 29 Nov, and changed after their findings.

The server decides each state once and stores it when the data changes: on a reading, a refill, an alert or midnight. Screens, alerts and emails read that stored answer. Client copies are removed in the same change.

## Grid

**G1. Grid now**
- Only the newest-dated readings across the inverters count. Votes are ranked by each reading's own time, so a 5-minute inverter's old 230 V can't hide a fresh blackout.
- L1 voltage over 100 V is On.
- A dated 0 V or a low voltage (5 to 15 V) is Off.
- An undated 0 V is ignored.
- Evidence older than 10 min is Not known.

**G2. Past minutes and graph bands**
- The same rule per minute.
- Grid frequency of 40 Hz or more is used only for a minute with no stored voltage.
- The graph bands, the outage start and the duration all come from the server's minutes.

**G3. Kinds of grid off**
- Outage: grid seen in the last 24 h, now Off.
- Off-grid: no grid seen for 24 h of real readings, not gaps. It goes back to on-grid the first minute G1 says On.
- Owner's choice: one plant setting, "Uses the grid" (on/off).
  - Asked once in the first steps, already filled in from what we've detected. It can be changed in Plant settings.
  - Off: no grid emails. The plant reads off-grid at once, with no 24 h wait.
  - If they switch the grid on anyway, the screens show "Grid on" live (G1). When it goes again, the plant is back to off-grid at once, not after 24 h. No emails either way.
  - If the grid is on for 7 days straight while the setting is off, the owner is asked once whether to turn it back on.
  - Not answered: the 24 h rule decides.
- The owner's own setting always wins over the 24 h guess.

**G4. Grid down / back emails**
- Down after 3 straight minutes Off. Back after 5 straight minutes On, as today's code does.
- Not-known minutes neither count nor break the run.
- Never sent for an off-grid plant, or one with "Uses the grid" off.
- A "back" email is always sent when a "down" email went out, even after 24 h.

**G5. Phase loss**
- Kept as decided: a dropped L1 reads as a full outage, and the fix is not built.
- The unused `phaseDown` is removed.

## Reading

**R1. Inverter reporting**
- Judged by the inverter's own upload time.
- Each inverter's expected rhythm is learned: about 1 min for a master, 5 min for a slave.
- Late: past twice its rhythm.
- Not reporting: no upload for 15 min. The screens show it at 15 min; the "readings stopped" email stays at 30 min.

**R2. Plant status**
- Live: every inverter on time.
- Delayed (was Stale): some inverter late or not reporting.
- Offline: no inverter reporting.
- Before the first reading: Setting up, or No reading yet.
- A paused (unpaid) plant: Paused.

**R3. Reason shown with Delayed / Offline**

The first true one, in this order:
1. Login refused, and only once every login that can read the plant is refused.
2. Plant no longer in SunSynk, or share removed.
3. SunSynk not answering: calls failing for 10 min.
4. Our side failing.
5. Inverters not uploading: calls fine, readings old.

The plant and the login show the same reason.

**R4. Login status**
- The states: OK, Needs reconnecting, Not answering (10 min, the same as the SunSynk-down alert), Reconnected (until the first good reading) and Couldn't refresh.
- Shown in Settings. The plant gets it through R3.

## Battery

**B1. Battery charging / discharging**
- Charging or discharging follows the sign of the battery watts SunSynk reports, with no threshold (your 7 Nov rule). Over 7 days, 1 to 4 W was 0.2% and 0.5% of minutes.
- No reading means Not known, never Idle.
- One sign convention, set on the server. The client never flips it.

**B2. Time to empty or full**
- Only when the battery moves 200 W or more, the reading is fresh, and capacity and reserve are set.

## Day and figures

**D1. Plant day**
- Uses the plant's own time zone. The server sends today's date and the next midnight.
- No screen uses the viewer's clock. The `localDateStr` uses are removed.

**D2. Midnight**
- At the plant's midnight today's figures show 0.0 kWh and R0 at once (independence a dash), then real values from the first reading (Brynne, SOLAR-753; a dash before). A plant not sending, or a page that can't reach the server, shows a dash. Week to Lifetime and the 30 days keep last night's figures until the new day's answer.
- The today graph shows an empty 00:00 to 24:00 day at once: no skeleton, no "Collecting".

**D3. Today's figures**
- Solar, home, imported, saved and independence come from one server answer, built from the minute data from minute 1, with no early switch to the inverter counters. That stops the early-day Saved and Independence being wrong on 538820.
- Saved has one formula in the app and in emails. There's no export income, because South Africa has no feed-in for us.
- Independence = 1 − imported ÷ home, kept between 0 and 100%, and shown only once home is above 0.
- The grid scaling for one-CT parallel plants stays, for SunSynk history only.

**D4. Trends**
- Today so far against yesterday up to the same plant minute, as now. Week and month use the same rule, in the app and in emails.
- Shown only when yesterday has at least 90% of the minutes up to now, from every inverter. Otherwise the badge reads "No data for yesterday" in grey.
- Shown as % for kWh figures and for Independence (never "pts"). kWh instead of % when the change is 200% or more.
- Sent with the figures, so it comes in one update.

**D5. Missing readings**
- A gap shows as a gap.
- While a refill is queued or running: "Fetching missing readings" with the spinner in the header status, where every plant status shows. The gap on the graph is shaded.
- If SunSynk no longer has the readings, the gap is marked as lost for good.

## Equipment (moved to the server as they are, no rule change now)

**E1.** Strings resting, low or dead; inverter and battery heat; battery bank drift; sensor faults.
- Today's rules and wait times are copied onto the server unchanged and written down here.
- Changing any of them is a separate decision.

## Decided by Brynne, 29 Nov

- Fetching shows in the header.
- One "Uses the grid" setting, set by the 24 h rule until the owner changes it.
- Battery follows SunSynk's sign.
- Trends stay as they are, with "No data for yesterday" when there is too little.
- Stale becomes Delayed.
