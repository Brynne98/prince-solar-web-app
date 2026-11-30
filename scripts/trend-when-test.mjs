// What an Overview trend's (?) says it compares with (SOLAR-713): every period, the first day
// of a week, a month end with no matching day, and a leap day. Matches now_trends (0293).
//   node scripts/trend-when-test.mjs        exit 1 on any failure
import { browser, loadApp } from './app-modules.mjs';

browser();
const { trendWhen } = await loadApp();
let bad = 0;
const eq = (name, got, want) => {
  if (JSON.stringify(got) === JSON.stringify(want)) return;
  bad++; console.error('FAIL ' + name + ': got ' + JSON.stringify(got) + ', want ' + JSON.stringify(want));
};
const few = (w) => 'No trend: ' + w + ' has too few readings to compare.';
eq('today', trendWhen('today', '2026-11-30', '21:23'), { at: 'Yesterday up to 21:23', none: few('yesterday') });
eq('week on a Monday', trendWhen('week', '2026-11-30', '21:23'), { at: 'Last week up to Mon 21:23', none: few('last week') });
eq('week mid-week', trendWhen('week', '2026-12-02', '14:00'), { at: 'Last week up to Wed 14:00', none: few('last week') });
eq('month', trendWhen('month', '2026-11-30', '21:23'), { at: 'Last month up to 30 Oct, 21:23', none: few('last month') });
eq('month in January', trendWhen('month', '2027-01-15', '08:05'), { at: 'Last month up to 15 Dec, 08:05', none: few('last month') });
eq('month with no matching day', trendWhen('month', '2026-12-31', '10:00').none, 'No trend: there was no 31 Nov.');
eq('year', trendWhen('year', '2026-11-30', '21:23'), { at: 'Last year up to 30 Nov, 21:23', none: few('last year') });
eq('year on a leap day', trendWhen('year', '2028-02-29', '12:00').none, 'No trend: there was no 29 Feb last year.');
eq('lifetime has none', trendWhen('lifetime', '2026-11-30', '21:23'), null);
if (bad) { console.error(bad + ' trend-when case(s) failed'); process.exit(1); }
console.log('trend-when: 9 cases pass');
process.exit(0);
