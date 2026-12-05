// What an Overview trend's (?) says it compares with (SOLAR-713): every period from the server's
// cut (where the matching side ends; week, month, year whole days, SOLAR-793), a clock change,
// nothing to compare, a period's first day, and no such day before (a month end, a leap day).
// Matches plants.now_figures.
//   node scripts/trend-when-test.mjs        exit 1 on any failure
import { browser, loadApp } from './app-modules.mjs';

browser();
const { trendWhen } = await loadApp();
let bad = 0, n = 0;
const eq = (name, got, want) => {
  n++;
  if (got === want) return;
  bad++; console.error('FAIL ' + name + ': got ' + JSON.stringify(got) + ', want ' + JSON.stringify(want));
};
const at = (iso) => ({ cut: Date.parse(iso) / 1000 });
const SA = 'Africa/Johannesburg', day = '2026-11-30';
eq('today', trendWhen('today', at('2026-11-29T21:23:06+02:00'), day, SA), 'Yesterday up to 21:23');
eq('week, whole days to Sun', trendWhen('week', at('2026-11-22T23:59:59+02:00'), '2026-11-30', SA), 'Last week up to Sun');
eq('week mid-week', trendWhen('week', at('2026-11-24T23:59:59+02:00'), '2026-12-02', SA), 'Last week up to Tue');
eq('month', trendWhen('month', at('2026-10-29T23:59:59+02:00'), day, SA), 'Last month up to 29 Oct');
eq('year', trendWhen('year', at('2025-11-29T23:59:59+02:00'), day, SA), 'Last year up to 29 Nov 2025');
// London, noon on Sun 29 Mar 2026 (clocks went forward at 01:00): today's slice is 11 hours long,
// so yesterday's ends at 11:00, and the (?) says so
eq('today over a clock change', trendWhen('today', at('2026-03-28T11:00:00Z'), '2026-03-29', 'Europe/London'), 'Yesterday up to 11:00');
eq('nothing to compare', trendWhen('week', { none: true }, day, SA), 'No trend: last week has too few readings to compare.');
eq('yesterday too thin', trendWhen('today', { none: true }, day, SA), 'No trend: yesterday has too few readings to compare.');
eq('no such day a month back', trendWhen('month', { none: true, why: 'no-day' }, '2026-12-31', SA), 'No trend: there was no 31 Nov.');
eq('no such day in February', trendWhen('month', { none: true, why: 'no-day' }, '2027-03-31', SA), 'No trend: there was no 31 Feb.');
eq('leap day', trendWhen('year', { none: true, why: 'no-day' }, '2028-02-29', SA), 'No trend: there was no 29 Feb last year.');
eq('an answer from before 0299', trendWhen('week', { pv: {} }, day, SA), null);
eq('no trends yet', trendWhen('week', null, day, SA), null);
eq('lifetime has none', trendWhen('lifetime', at('2026-11-29T21:23:06+02:00'), day, SA), null);
// SOLAR-793: week, month, year are whole days to the day before the matching day; on Sat 5 Dec
eq('year on 5 Dec', trendWhen('year', at('2025-12-04T23:59:59+02:00'), '2026-12-05', SA), 'Last year up to 4 Dec 2025');
eq('month on 5 Dec', trendWhen('month', at('2026-11-04T23:59:59+02:00'), '2026-12-05', SA), 'Last month up to 4 Nov');
eq('week on Fri 4 Dec', trendWhen('week', at('2026-11-26T23:59:59+02:00'), '2026-12-04', SA), 'Last week up to Thu');
// a period's first day: no whole day yet (Monday, the 1st, 1 Jan)
eq('first day of the week', trendWhen('week', { none: true, why: 'first-day' }, '2026-11-30', SA), 'No whole day this week yet. Trend shows from tomorrow.');
eq('first day of the month', trendWhen('month', { none: true, why: 'first-day' }, '2026-12-01', SA), 'No whole day this month yet. Trend shows from tomorrow.');
eq('first day of the year', trendWhen('year', { none: true, why: 'first-day' }, '2027-01-01', SA), 'No whole day this year yet. Trend shows from tomorrow.');
if (bad) { console.error(bad + ' of ' + n + ' trend-when case(s) failed'); process.exit(1); }
console.log('trend-when: ' + n + ' cases pass');
process.exit(0);
