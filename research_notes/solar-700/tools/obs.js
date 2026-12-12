(()=>{if(window._obs)return 'already';window._log=[];const t=()=>new Date().toISOString().slice(11,19);
const root=document.querySelector('main')||document.body;
const txt=n=>(n.nodeType===3?n.textContent:(n.innerText||n.textContent||'')).trim().slice(0,80);
const path=n=>{let e=n.nodeType===3?n.parentElement:n,p=[];for(let i=0;e&&i<3;i++,e=e.parentElement)p.push((e.className&&typeof e.className==='string'?e.className.split(' ')[0]:e.tagName));return p.join('<')};
window._obs=new MutationObserver(ms=>{for(const m of ms){if(m.type==='characterData'){if(m.oldValue!==m.target.textContent)window._log.push([t(),'txt',path(m.target),(m.oldValue||'').slice(0,60),m.target.textContent.slice(0,60)])}else{for(const n of m.addedNodes){const s=txt(n);if(s)window._log.push([t(),'add',path(n),s])}for(const n of m.removedNodes){const s=txt(n);if(s)window._log.push([t(),'del',path(m.target),s])}}}if(window._log.length>4000)window._log.splice(0,1000)});
window._obs.observe(document.body,{subtree:true,childList:true,characterData:true,characterDataOldValue:true});
window._snap=()=>document.body.innerText;window._s0=[t(),document.body.innerText];return 'on '+location.search})()
;window._visits=window._visits||[];
window._go=n=>{const b=[...document.querySelectorAll('nav button,nav a,[role=tab],button,a')].find(e=>e.textContent.trim()===n);if(b){b.click();return n}return 'none '+n};
window._cyc=(pages,ms,untilIso)=>{let i=0;const step=()=>{const n=pages[i%pages.length];window._go(n);setTimeout(()=>{window._visits.push([new Date().toISOString().slice(11,19),n,location.search,document.body.innerText.slice(0,3000)]);if(window._visits.length>200)window._visits.shift()},ms-2000);i++;if(new Date().toISOString()<untilIso)window._ct=setTimeout(step,ms)};step();return 'cycling'};
