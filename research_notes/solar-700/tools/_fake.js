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
