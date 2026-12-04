// What an Overview trend's (?) says it compares with (SOLAR-713): every period from the server's
// cut (where the matching slice ends), a clock change, nothing to compare, and no such day
// before (a month end, a leap day). Matches plants.now_figures (0300).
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
eq('week on a Monday', trendWhen('week', at('2026-11-23T21:23:06+02:00'), day, SA), 'Last week up to Mon 21:23');
eq('week mid-week', trendWhen('week', at('2026-11-25T14:00:00+02:00'), '2026-12-02', SA), 'Last week up to Wed 14:00');
eq('month', trendWhen('month', at('2026-10-30T21:23:06+02:00'), day, SA), 'Last month up to 30 Oct, 21:23');
eq('year', trendWhen('year', at('2025-11-30T21:23:06+02:00'), day, SA), 'Last year up to 30 Nov 2025, 21:23');
// London, noon on Sun 29 Mar 2026 (clocks went forward at 01:00): the slice is 11 hours long, so
// last Sunday's ends at 11:00, and the (?) says so
eq('week over a clock change', trendWhen('week', at('2026-03-22T11:00:00Z'), '2026-03-29', 'Europe/London'), 'Last week up to Sun 11:00');
eq('nothing to compare', trendWhen('week', { none: true }, day, SA), 'No trend: last week has too few readings to compare.');
eq('yesterday too thin', trendWhen('today', { none: true }, day, SA), 'No trend: yesterday has too few readings to compare.');
eq('no such day a month back', trendWhen('month', { none: true, why: 'no-day' }, '2026-12-31', SA), 'No trend: there was no 31 Nov.');
eq('no such day in February', trendWhen('month', { none: true, why: 'no-day' }, '2027-03-31', SA), 'No trend: there was no 31 Feb.');
eq('leap day', trendWhen('year', { none: true, why: 'no-day' }, '2028-02-29', SA), 'No trend: there was no 29 Feb last year.');
eq('an answer from before 0299', trendWhen('week', { pv: {} }, day, SA), null);
eq('no trends yet', trendWhen('week', null, day, SA), null);
eq('lifetime has none', trendWhen('lifetime', at('2026-11-29T21:23:06+02:00'), day, SA), null);
// SOLAR-792: no rows on the matching day: finished days only, to the day before it (cut = its last second)
const days = (iso) => ({ cut: Date.parse(iso) / 1000, days: true });
eq('year, whole days', trendWhen('year', days('2025-12-04T23:59:59+02:00'), '2026-12-05', SA), 'Last year up to 4 Dec 2025 (whole days)');
eq('month, whole days', trendWhen('month', days('2026-11-04T23:59:59+02:00'), '2026-12-05', SA), 'Last month up to 4 Nov (whole days)');
eq('week, whole days', trendWhen('week', days('2026-11-26T23:59:59+02:00'), '2026-12-03', SA), 'Last week up to Thu (whole days)');
if (bad) { console.error(bad + ' of ' + n + ' trend-when case(s) failed'); process.exit(1); }
console.log('trend-when: ' + n + ' cases pass');
process.exit(0);
