// The offline page (SOLAR-592). A file, not inline: the site's CSP allows only 'self' scripts.
// The app saves its last reading's time as it reads (app.jsx loadLive); shown the way the
// cards show it: the time, and the date once it is over a day and a half old.
(() => {
  // no zone, or no lead of the server's clock over the device's, kept: nothing, never the device's (SOLAR-769)
  try {
    const last = JSON.parse(localStorage.getItem('ps.lastReading'));
    if (last && last.t && last.tz && last.lead != null) {
      const d = new Date(last.t), time = (o) => d.toLocaleString('en-GB', { ...o, timeZone: last.tz });
      const hm = time({ hour: '2-digit', minute: '2-digit' });
      document.getElementById('last').textContent = 'Last reading '
        + (Date.now() + last.lead - last.t > 36 * 3600e3 ? time({ day: 'numeric', month: 'short' }) + ', ' + hm : hm);
    }
  } catch (e) {}
  // the address that failed: the app, at the tab it was asked for
  document.getElementById('again').addEventListener('click', () => location.reload());
  // back online: load the app on its own
  addEventListener('online', () => location.reload());
})();
