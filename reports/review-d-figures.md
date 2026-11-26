# Review D: Every figure adds up

Date: 2026-11-25. App v0.63.6, migrations to 0270. Read-only: no code, live data, setting or deploy was changed.

How: production rows for plants 538820 (Prince Home, grid on, 2 inverters) and 495944 (Tshigabe, grid off, 3 inverters) copied read-only into a separate local stack (ports 583xx), as of 25 Nov 22:11. Brynne's account and billing rows copied with card and login secrets blanked. App served from a copy of `public/` on :3093. Every page read at 1440 px light and 390 px dark: Live (Today, Week, Month, Year, Lifetime), Solar, Home, Grid, Equipment (Simple, Detailed), Billing, Plans. Shown figures checked against `agg_minute`, `readings` and `plant_energy` with SQL.

Known decisions not raised: grid counter is one inverter, battery sign flips between tables, est. saved keeps meter basis, power flow imbalance, no deadband.

## Summary

1. Overall 7.4 out of 10. The stored data is right and every total on one card adds up. The faults are the same figure told two ways on two pages.
2. Worst: the week and month arrows. The same 174.3 kWh week reads ▼ 4% on Live and ▲ 20% on Solar.
3. "Solar to home" differs between Solar and Home (33.9 vs 32.0 kWh). SOLAR-332 fixed this once; the later scaling to each page's own total brought it back.
4. 9 findings: 1 high, 4 medium, 4 low.

## Ratings

| Area | Score | Why | With high and mediums fixed |
|------|-------|-----|-----------------------------|
| Stored vs shown | 9.5 | Day totals within 1 to 2% of the minute sums, 30 days, both plants. Week, month, year, lifetime = stored days and months + today, exactly. | 9.5 |
| Parts add to the total, one card | 9 | Every Where it went, Sent out, Saved, Independence and Equipment sum checks out. | 9.5 |
| Same figure, two pages | 5.5 | Trend arrows (1), solar to home (2), battery (3), to the house (4). | 9 |
| Peaks and "now" figures | 6.5 | Peak is a 5-minute average (5). Chart chips lag the power flow (6). | 8.5 |
| Billing | 9.5 | 2 of 7 = 2 plan + 5 comped. R49 ×2, one refunded. End date = period end. Prices = price table. | 9.5 |
| **Overall** | **7.4** | | **9.0** |

## Ranked findings

### High

**1. Week and month arrows differ between Live and the Solar, Home and Grid pages.** Same total, different arrow, sometimes the other way.

![1](review-d-figures/01-week-trend.png)

| Plant | Figure | Live | Its own page |
|-------|--------|------|--------------|
| Tshigabe | Made this week 174.3 kWh | ▼ 4% | ▲ 20% (Solar) |
| Tshigabe | Home this week 154.2 kWh | ▼ 9% | ▼ 12% (Home) |
| Tshigabe | Made this month 1.62 MWh | ▼ 3% | ▼ 6% |
| Prince Home | Made this week 101.8 kWh | ▲ 10% | ▲ 31% |
| Prince Home | Imported this week 0.0 kWh | ▼ 100% | 0% (Grid) |
| Prince Home | Home this month 515.3 kWh | ▲ 37% | ▲ 34% |

- Cause: Live adds today and last week's same day up to now (`tabs.jsx:366-372`, the `now` pair). `periodTrend` (`tabs.jsx:1105`) compares finished days only, but the figure beside it includes today. Prince Home: 70.6 vs 53.7 kWh (Mon, Tue) gives 31%; with today, 101.8 vs 92.3 gives 10%.
- Fix: one function for both, with the today pair. Small, one file.

### Medium

**2. Solar to home is two figures.** Tshigabe today: Solar page says 33.9 kWh went to the home; Home page says 32.0 kWh came from solar. Prince Home: 11.7 vs 11.8.

![2](review-d-figures/02-solar-to-home.png)

- Cause: `dayFlows` (`tabs.jsx:604`) works the flow out once (SOLAR-332). `toDayTotal` (`tabs.jsx:1046`, SOLAR-387) then scales the parts to each page's own counter: Solar to the solar counter, Home to the home counter. The two counters differ from the 5-minute sums by different amounts.
- Fix: scale the shared flow once and give that one number to both pages; let the other parts take the rest. Small.

**3. Battery today does not line up with where the energy went.** Tshigabe, no grid at all: Live says 24.9 kWh discharged, Home says 18.8 kWh came from the battery. 6.1 kWh (25%) is not shown anywhere. Charged 17.6 vs 16.8 from solar. Prince Home: charged 20.6 kWh, 19.2 from solar, nothing imported.

![3](review-d-figures/03-battery-today.png)

- Cause: Live shows the inverter's battery counters; Where it went uses 5-minute power readings scaled to the solar or home total. The gap is mostly inverter losses (three inverters idle all night). The info text says "a little under Today"; 25% is not a little.
- Fix, choice for Brynne: A, say the losses as a figure ("6.1 kWh lost in the inverters"); B, scale the battery part to the battery counter; C, leave it and change the info text. Small each.

**4. "To the house" on Equipment is not the home's use.** Prince Home: Equipment says 619 W to the house; Live and Home say 479 W.

![4](review-d-figures/04-to-the-house.png)

- Cause: Equipment adds the inverters' output (`output_w`, `tabs.jsx:1794`), not their home load (`load_w`). On a grid-off plant they match (Tshigabe 427 W both); with the grid on they don't (340 + 279 vs 234 + 245).
- Fix: use load, or call it "inverter output". Small. Same label in the Detailed table.

**5. "Peak" is the highest 5-minute average, not the peak.** Tshigabe today: "Peak 9.37 kW at 08:50". The minute readings peaked at 11.58 kW at 14:02. Prince Home: 8.43 kW at 10:30 shown, 9.41 kW at 10:50 read. Home peak matched (9.00 vs 9.05 kW) because that load was steady.

![5](review-d-figures/05-peak.png)

- Cause: the peak is taken from the day series, which is 5-minute points.
- Fix: read the day's maximum from `agg_minute` in `api_history`. Small, one migration.

### Low

**6. Two "now" figures on Live.** The chart's chips show the last 5-minute point; the power flow shows the last minute. Prince Home: battery 594 W vs 605 W, home 479 W vs 498 W, on one screen.

![6](review-d-figures/06-now-twice.png)

Fix: on today, chips show the power-flow values until the pointer moves. Small.

**7. Two decimal marks on one row.** Money uses the en-ZA comma, energy uses a point: "4.76 MWh" next to "R12,6k"; "R1 738" next to "1.62 MWh". `components.jsx:108`, `:129`.

![7](review-d-figures/07-money-comma.png)

Fix: format money with a decimal point too. Small.

**8. Two lifetimes for one plant.** Tshigabe: Solar says 23.14 MWh since Jun 2025; Equipment's inverters say 27.27 MWh since installed. Both right: SunSynk history starts Jun 2025, the inverters are older. Labels already differ.

![8](review-d-figures/08-lifetime.png)

Fix: none needed; optional "history starts Jun 2025" in the Lifetime info.

**9. Plans pop-up on Yearly shows Family by the month.** Home shows R490 a year, Family R99 a month beside it. On purpose (a move keeps the interval, `tabs.jsx:2469`) and labelled "a month", but the Yearly switch reads as broken.

![9](review-d-figures/09-plans-yearly.png)

Fix: one line under Family, such as "Billed monthly, like your plan now". Small.

## Checks that passed

| Check | Result |
|-------|--------|
| Stored day totals vs minute sums, 30 days | Within 1 to 2%, both plants (one part-day, 25 Oct, at 6%) |
| Week, month, year, lifetime totals | = stored days/months + today, both plants, every page |
| Where it went / came from / Sent out | Parts = total on every card |
| Saved | = (home − imported) × R3.40, every period |
| Independence | = (home − imported) / home, every period |
| Equipment per inverter | Solar 14.7 + 16.5 = 31.2; 16.1 + 14.5 + 20.1 = 50.7; home use matches |
| Battery stored | SOC × size: 84% × 25.6 = 21.5 kWh; 83% × 115 = 95.5 kWh |
| 30-day best / most labels | Match the stored day |
| Today vs yesterday arrows | Match yesterday up to now |
| Billing | 2 of 7 plants; payments and refund; end date; launch and list prices |
| Phone width, dark | Same figures; nothing cut off |

## Not checked

- Past days in the date picker (same code path as today, so findings 2 and 3 apply).
- Plant 495944's Feb 2026 month (371 kWh against ~1,500 in other months). The daily rows start in April, so the cause can't be read here.
