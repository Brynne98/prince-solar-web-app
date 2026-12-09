// Which day it is at the plant (SOLAR-769): one rule for every screen, and for the phone apps. The
// server's time and the plant's time zone decide it, never the device's clock or zone.
// Plain JS with the device's clock passed in, so scripts/midnight-test.mjs runs it in node.

// The server's time, from each answer's own stamp. sent and got: the device's clock around the ask,
// so the stamp was made between them and the server's lead is in [stamp - got, stamp - sent]. The
// first answer takes the low end (a slow answer must not turn the day early); each later one only
// moves the lead as far as its own bounds need, so a slow answer never worsens a good one, and a
// device clock put right or wrong is followed. No answer yet: the device's time.
export function createServerClock(device) {
  let lead = null;
  return {
    now: () => device() + (lead || 0),
    known: () => lead != null,
    heard(stamp, sent, got) {
      if (!Number.isFinite(stamp)) return;
      const lo = stamp - got, hi = stamp - sent;
      lead = lead == null ? lo : Math.min(Math.max(lead, lo), hi);
    },
  };
}
export const serverClock = createServerClock(() => Date.now());

// YYYY-MM-DD at the plant; UTC's when its zone isn't known, never the device's (the screens show no
// date then: dayKnown, data.jsx).
export function plantDateStr(tz, d = new Date()) {
  // from the parts, not en-CA's string: some browsers' en-CA gives 12/07/2026, not 2026-12-07 (SOLAR-874)
  const f = (timeZone) => {
    const p = Object.fromEntries(new Intl.DateTimeFormat('en-CA', { timeZone, year: 'numeric', month: '2-digit', day: '2-digit' }).formatToParts(d).map(x => [x.type, x.value]));
    return p.year + '-' + p.month + '-' + p.day;
  };
  try { return f(tz || 'UTC'); } catch (e) { return f('UTC'); }
}
// The plant's day at server time `at` (epoch ms), from the server's answer { day, nextMidnight, tz }:
// its day until its midnight, then the plant's own date, however long the device slept. null: no answer.
export function plantDay(st, at) {
  if (!st?.day) return null;
  if (!st.nextMidnight || at < st.nextMidnight * 1000) return st.day;
  return plantDateStr(st.tz || 'UTC', new Date(st.tz ? at : Date.parse(st.day + 'T00:00:00Z') + 86400000));
}
// A time or date as it reads at the plant, for every reading on screen (opts and locale as
// toLocaleString's). No zone: a dash, never the device's.
export function plantTime(d, tz, opts, locale = 'en-GB') {
  try { return tz ? new Intl.DateTimeFormat(locale, { ...opts, timeZone: tz }).format(d) : '—'; } catch (e) { return '—'; }
}
