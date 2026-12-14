(() => { const m = [["Tshigabe Family 2","My home"],["Cornelia Prins","My home"],["Prince Home","My home"],["Brynne Prince","Alex Smith"]]; let n = 0;
  const w = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
  while (w.nextNode()) { const t = w.currentNode; let v = t.nodeValue;
    for (const [a,b] of m) v = v.split(a).join(b); if (v.trim() === "BP") v = v.replace("BP","AS"); if (v !== t.nodeValue) { t.nodeValue = v; n++; } }
  return n + " replaced; left: " + /Tshigabe|Brynne|Prins/.test(document.body.innerText); })()
