(function(){const f=window.fetch;let M=null;try{M=localStorage.getItem('_fakemode')}catch(e){}
const now=Math.floor(Date.now()/1000);
function edit(fn,j){if(!M||!j)return j;
 if(fn==='api_account_state'&&M==='ended'){Object.assign(j,{state:'ended',plan_name:null,had_plan:false,grant_ended:false});try{if(localStorage._offer)j.prices=j.prices.map(p=>({...p,list_minor:Math.round(p.amount_minor*1.5/100)*100}))}catch(e){}return j;}
 const st=fn==='api_overview'?(j.state||(j.plant&&j.plant.state)):null;
 const quietAll=M==='offline', one=M==='one';
 if(st){ if(M==='delayed'){st.status='delayed';st.detail=Object.assign({},st.detail,{lastAt:now-720});}
  if(M==='offline'){st.status='offline';st.detail=Object.assign({},st.detail,{lastAt:now-7200});}
  if(M==='cut'){st.reason='login_refused';}
  if(M==='waiting'){st.reason='reconnected';}
  const ks=Object.keys(st.inverters||{});ks.forEach((k,i)=>{if(quietAll||(one&&i===ks.length-1))st.inverters[k]=Object.assign({},st.inverters[k],{state:'not_reporting',readAt:now-(quietAll?7200:1500)});if(M==='waiting')st.inverters[k]=Object.assign({},st.inverters[k],{state:'waiting'});});}
 if(fn==='api_equipment'&&j.inverters){j.inverters.forEach((s,i)=>{if(quietAll||(one&&i===j.inverters.length-1))s.state='not_reporting';if(M==='waiting')s.state='waiting';});}
 return j;}
window._fk=[];window.fetch=async function(u,o){const s=String(u);const m=s.match(/\/rpc\/(api_\w+)/);let H=[];try{H=(localStorage.getItem('_hold')||'').split(',')}catch(e){}if(m&&H.includes(m[1]))return new Promise(()=>{});const r=await f(u,o);if(!m||!M)return r;try{const j=await r.clone().json();window._fk.push(m[1]+':'+Object.keys(j||{}).slice(0,12).join('|'));return new Response(JSON.stringify(edit(m[1],j)),{status:r.status,headers:r.headers});}catch(e){return r}};})();
;(() => { let m; try { m = localStorage._push; } catch (e) {} if (!m) return;
  if (m === 'none' || m === 'ios') { delete window.PushManager; }
  if (m === 'ios') Object.defineProperty(Navigator.prototype, 'maxTouchPoints', { get: () => 5 });
  if (m === 'off' || m === 'on') Object.defineProperty(Notification, 'permission', { get: () => m === 'on' ? 'granted' : 'default' });
  if (m === 'blocked') Object.defineProperty(Notification, 'permission', { get: () => 'denied' });
  if (m === 'on') navigator.serviceWorker.getRegistration = async () => ({ pushManager: { getSubscription: async () => ({}) } });
})();
;(() => { const f = window.fetch; window._midLog = [];
  window.fetch = async function (u, o) { const s = String(u); const m = s.match(/\/rpc\/(api_overview|api_grid_today)/); const r = await f(u, o);
    let on = false; try { on = localStorage._mid === '1'; } catch (e) {}
    if (m) window._midLog.push(new Date().toISOString().slice(11, 19) + ' ' + m[1] + (on ? ' mid' : ''));
    if (!m || !on) return r;
    try { const j = await r.clone().json(); const st = j && (j.state || (j.plant && j.plant.state));
      if (m[1] === 'api_grid_today') { j.buckets = []; j.offRuns = []; }
      if (st && st.figures && st.figures.today) { const t = st.figures.today; t.waiting = true;
        if (t.trend && !t.trend.none) for (const k in t.trend) if (t.trend[k] && typeof t.trend[k] === 'object') t.trend[k] = { as: 'pct', pct: 0, delta: 0, prev: 0 }; }
      return new Response(JSON.stringify(j), { status: r.status, headers: r.headers }); } catch (e) { return r; } };
})();
// Billing states (SOLAR-955): localStorage._bill = active|plus|trial|cancel|down|pastdue|checking|ended|allowance|nocard|must|owed
;(() => { const f = window.fetch; let B = null; try { B = localStorage._bill; } catch (e) {} if (!B) return;
  const Z = 'ZAR', D = (d) => `2027-${d}T08:00:00Z`, card = { last4: '4081', exp_month: 12, exp_year: 2030, card_type: 'visa' };
  const bill = (d, extra) => ({ id: 'b' + d, kind: 'renewal', plan: 'home', plan_name: 'Home', interval: 'month', amount_minor: 4900, currency: Z, paid_at: d, period_start: null, period_end: null, refunded_minor: 0, ...extra });
  const bills = [bill('2026-12-05T08:00:00Z'), bill('2026-11-05T08:00:00Z'), bill('2026-10-05T08:00:00Z')];
  const base = { state: 'active', plan: 'home', plan_name: 'Home', interval: 'month', amount_minor: 4900, currency: Z, places: 2, chosen: 2, must_choose: false,
    trial_ends_at: null, period_end: D('01-05'), cancel_at: null, next_charge_at: D('01-05'), plan_ends_at: null, access_ended_at: null, card, card_expires_first: false,
    next_plan: null, next_plan_name: null, next_interval: null, next_amount_minor: null, owed_minor: 0, had_plan: true, last_plan_name: 'Home',
    free_until: null, free_after: null, given_places: 0, plan_places: 2, booked: null, plan_link: null, grant_ended: false, retention_days: 30,
    if_cancelled_delete_at: D('02-04'), history_kept_until: null, past_due_reason: null, next_try_on: null, retry_window_ends_at: null, due_bill: null,
    refused_card: null, may_cancel_unpaid: false, unpaid_plan: null, bills };
  const due = { id: 'd1', kind: 'renewal', plan: 'home', plan_name: 'Home', interval: 'month', amount_minor: 4900, currency: Z };
  const ended = { state: 'ended', plan: null, plan_name: null, amount_minor: null, interval: null, next_charge_at: null, access_ended_at: D('01-05'), history_kept_until: D('02-04') };
  const S = {
    active: {}, nocard: { card: null },
    plus: { interval: 'year', amount_minor: 49000, next_charge_at: '2027-12-05T08:00:00Z', places: 7, chosen: 3, given_places: 5 },
    trial: { state: 'trialing', plan: null, plan_name: null, amount_minor: null, trial_ends_at: D('01-05'), places: 5, chosen: 2, card: null, had_plan: false, bills: [] },
    cancel: { cancel_at: D('01-05') },
    down: { plan: 'family', plan_name: 'Family', amount_minor: 9900, places: 5, chosen: 3, next_plan: 'home', next_plan_name: 'Home', next_amount_minor: 4900, drop: true },
    pastdue: { state: 'past_due', past_due_reason: 'retrying', next_try_on: '2027-01-08', plan_ends_at: D('01-19'), due_bill: due },
    checking: { state: 'past_due', past_due_reason: 'checking', plan_ends_at: D('01-19'), due_bill: due },
    ended, allowance: { plan: null, plan_name: null, amount_minor: null, interval: null, next_charge_at: null, free_until: D('03-12'), places: 5, chosen: 2, card: null, had_plan: false, bills: [] },
    must: { must_choose: true, chosen: 3 },
    owed: { ...ended, owed_minor: 4900, due_bill: { ...due, id: 'o1', kind: 'owed', taken_at: D('01-06') },
      bills: [bill(D('01-06'), { id: 'o1', kind: 'owed', taken_at: D('01-06') }), bill(D('01-05'), { refunded_minor: 4900 }), ...bills] },
  }[B];
  window.fetch = async function (u, o) { const r = await f(u, o); if (!S || !/\/rpc\/api_account_state/.test(String(u))) return r;
    try { const j = await r.clone().json(); const { drop, ...s } = S; const out = { ...j, ...base, ...s };
      if (drop) out.plants = [...(j.plants || []).map(p => ({ ...p, drop_at_period_end: false })), { plant: 999, name: 'Cottage', chosen: true, drop_at_period_end: true, kept_elsewhere: false, logins: [], gone_logins: [] }];
      return new Response(JSON.stringify(out), { status: r.status, headers: r.headers }); } catch (e) { return r; } };
})();
// More plants (SOLAR-959): localStorage._more = N adds N unchosen plants on the first login, so the
// checkout and Choose plants picks have more plants than places. Names from the list below.
;(() => { const f = window.fetch; let N = 0; try { N = +localStorage._more || 0; } catch (e) {} if (!N) return;
  const names = ['Cottage', 'Workshop', 'Farm', 'Beach house', 'Office'];
  window.fetch = async function (u, o) { const r = await f(u, o); if (!/\/rpc\/api_account_state/.test(String(u))) return r;
    try { const j = await r.clone().json(); const p0 = (j.plants || [])[0]; if (!p0) return r;
      j.plants = [...j.plants, ...names.slice(0, N).map((name, i) => ({ ...p0, plant: 990 + i, name, plant_name: name, chosen: false, may_start: true, deleting: false, week_used_elsewhere: false }))];
      return new Response(JSON.stringify(j), { status: r.status, headers: r.headers }); } catch (e) { return r; } };
})();
// Spike (SOLAR-960): localStorage._spike = '1' turns today's last solar and home reading to 3x on
// every other api_day answer, so a Refresh moves the graphs' scales up and back down.
;(() => { const f = window.fetch; let on = false; try { on = localStorage._spike === '1'; } catch (e) {} if (!on) return;
  let n = 0;
  window.fetch = async function (u, o) {
    const r = await f(u, o);
    if (!/\/rpc\/api_day\b/.test(String(u))) return r;
    try { const j = await r.clone().json(); if (n++ % 2 === 1 && j && j.pv) {
      for (const k of ['pv', 'load']) { const a = j[k] || []; for (let i = a.length - 1; i >= 0; i--) if (a[i] != null) { a[i] = a[i] * 3 + 3000; break; } }
      return new Response(JSON.stringify(j), { status: r.status, headers: r.headers }); } } catch (e) {}
    return r;
  };
})();
// Setup steps (SOLAR-962): localStorage._steps = 'rate,grid,size,reserve,panels' (any of them) shows
// those steps as not done on every plant, and clears the card's hidden/done marks. Don't press Save.
;(() => { const f = window.fetch; let L = ''; try { L = localStorage._steps || ''; } catch (e) {} if (!L) return;
  const miss = L.split(',');
  let keep = []; try { keep = (localStorage._stepsKeep || '').split(',').map(Number); } catch (e) {}   // plant ids left as saved
  let other = 0; try { other = +localStorage._otherRate || 0; } catch (e) {}   // this rate on every plant but the one on screen (rate reuse)
  window.fetch = async function (u, o) {
    const r = await f(u, o);
    if (!/\/rpc\/api_me\b/.test(String(u))) return r;
    try { const j = await r.clone().json();
      if (j && j.prefs) delete j.prefs.firstSteps;
      (j.plants || []).forEach(p => { if (keep.includes(p.id)) return; const c = p.config = p.config || {};
        if (other && p.id !== +new URL(location.href).searchParams.get('plant')) { c.tariff_import = other; return; }
        if (miss.includes('rate')) c.tariff_import = 0;
        if (miss.includes('grid')) c.features_source = 'auto';
        if (miss.includes('size')) { c.battery_kwh = null; c.battery_groups = null; }
        if (miss.includes('reserve')) { c.battery_reserve_confirmed = false; c.battery_reserve_pct = 20; }
        if (miss.includes('panels')) { c.system_kwp = null; c.panel_groups = null; } });
      return new Response(JSON.stringify(j), { status: r.status, headers: r.headers }); } catch (e) {}
    return r;
  };
})();

// Welcome tour (SOLAR-963): localStorage._tour = '1' makes every plant linked after TOUR_FROM and clears the
// account's tour mark, so the tour opens by itself on Live.
;(() => { const f = window.fetch; let T = ''; try { T = localStorage._tour || ''; } catch (e) {} if (!T) return;
  window.fetch = async function (u, o) {
    const r = await f(u, o);
    if (!/\/rpc\/api_me\b/.test(String(u))) return r;
    try { const j = await r.clone().json();
      if (j && j.prefs) delete j.prefs.tour;
      (j.plants || []).forEach(p => { p.linkedAt = new Date(Date.now() + 864e5).toISOString(); });   // after TOUR_FROM, whatever the clock
      return new Response(JSON.stringify(j), { status: r.status, headers: r.headers }); } catch (e) {}
    return r;
  };
})();
