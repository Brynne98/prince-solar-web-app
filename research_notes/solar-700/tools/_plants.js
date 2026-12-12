// local preview only: every Plants login and plant state (SOLAR-954)
(function(){let on=false;try{on=localStorage._plants==='1'}catch(e){} if(!on)return;
const f=window.fetch, now=Math.floor(Date.now()/1000);
const P=(id,name,o={})=>({id,name,...o});
const L=[
 {account_id:'a1',username:'lerato@home.co.za',status:'ok',word:'ok',kind:'login',plants:[
  P(901,'Main house'),P(902,'Granny flat',{st:{status:'delayed',detail:{notReporting:1,total:2},inverters:{a:{state:'not_reporting',readAt:now-360},b:{state:'ok'}}}}),
  P(903,'Workshop',{st:{status:'offline',detail:{lastAt:now-3*3600}}}),P(904,'Garage',{st:{status:'live',reason:'our_side'}}),
  P(905,'New house',{st:{status:'setting_up'}}),P(906,'Office',{st:{status:'no_reading'}}),P(907,'Townhouse',{sync:{fetching:true,percent:42}}),
  P(908,'Stable',{st:{status:'paused'}}),P(909,'Old site',{st:{status:'offline',reason:'plant_gone'}}),
  P(910,'Cottage',{a:{chosen:false}}),P(911,'Shed',{a:{chosen:false,week_used_elsewhere:true}}),
  P(913,'Farm',{a:{delete_at:new Date(Date.now()+19*864e5).toISOString()}}),P(914,'Hut',{a:{purged:true}}),P(915,'Barn 2',{a:{deleting:true}}),
  P(916,'Lodge',{gone:true})]},
 {account_id:'a2',username:'pieter@bay.co.za',status:'needs_reconnect',word:'needs_reconnect',kind:'login',plants:[P(920,'Holiday home',{st:{status:'offline',reason:'login_refused'}})]},
 {account_id:'a3',username:'sam@coast.co.za',status:'ok',word:'reconnected',kind:'login',plants:[P(921,'Beach house',{st:{status:'delayed',reason:'reconnected'}})]},
 {account_id:'a4',username:'nomsa@town.co.za',status:'ok',word:'not_answering',kind:'login',plants:[P(922,'Townhouse 2',{st:{status:'offline',reason:'brand_down'}})]},
 {account_id:'a5',username:'thabo@city.co.za',status:'ok',word:'couldnt_refresh',kind:'login',plants:[P(923,'Flat',{st:{status:'delayed',reason:'our_side'}})]},
 {account_id:'share',username:null,status:'ok',word:'ok',kind:'share',plants:[P(924,'Uncle’s farm',{gone:true}),P(925,'Aunt’s place')]}];
const all=L.flatMap(l=>l.plants.map(p=>({...p,login:l.account_id})));
const edit=(fn,j)=>{
 if(fn==='api_logins')return L.map(l=>({account_id:l.account_id,username:l.username,status:l.status,word:l.word,kind:l.kind,last_ok_at:new Date((now-120)*1000).toISOString(),plants:l.plants.map(p=>({plant_id:p.id,plant_name:p.name,share_gone:!!p.gone}))}));
 if(fn==='api_plant_states')return all.map(p=>({id:p.id,state:{status:'live',tz:'Africa/Johannesburg',brand:'SunSynk',lastTs:now-60,...(p.st||{})},sync:p.sync||null}));
 if(fn==='api_account_state'&&j){j.plants=all.map(p=>({plant:p.id,name:p.name,chosen:true,read_now:true,deleting:false,logins:p.login==='share'?[]:[p.login],claimed:p.login==='share',...(p.a||{}),...(p.a&&p.a.chosen===false?{read_now:false}:{})}));
  j.logins=L.filter(l=>l.kind!=='share').map(l=>({id:l.account_id,username:l.username}));j.chosen=5;j.places=5;j.may_choose=true;j.may_add_login=true;return j;}
 return j;};
window.fetch=async function(u,o){const s=String(u),m=s.match(/\/rpc\/(api_\w+)/);const r=await f(u,o);if(!m||!['api_logins','api_plant_states','api_account_state'].includes(m[1]))return r;
 try{const j=await r.clone().json();return new Response(JSON.stringify(edit(m[1],j)),{status:200,headers:r.headers});}catch(e){return r}};})();
