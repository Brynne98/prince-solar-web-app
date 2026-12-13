import sys, os, re
d = sys.argv[1]
M = [("color-scheme:dark;supported-color-schemes:dark","color-scheme:light dark"),('content="dark"','content="light dark"'),
 ("#0a0d12","#eaedf2"),("#11161d","#ffffff"),("#141a22","#f4f6f9"),("rgba(255,255,255,.07)","rgba(15,23,42,.09)"),
 ("#e7ecf2","#111827"),("#c3ccd6","#374151"),("#9aa5b3","#4b5563"),("#7f8da0","#6b7280"),("#4a5666","#9ca3af"),("#1f3a2b","#dcfce7"),
 ("#3a4654","#cbd2db"),("rgba(255,255,255,.08)","rgba(15,23,42,.09)"),("#3ddc84","#137a3a"),("#f87171","#b94a3c"),("#facc15","#9a6404"),("#22d3ee","#0e7490"),("#a78bfa","#7c3aed"),("#84cc16","#477310"),("#f59e0b","#b4470e"),("#ef4444","#b91c1c")]
for n in sys.argv[2:]:
  s = open(os.path.join(d, n + ".html")).read()
  for a, b in M: s = s.replace(a, b)
  # button text on the darker green: white
  s = re.sub(r'(background:#137a3a"><a [^>]*?color:)#eaedf2', r'\1#ffffff', s)
  open(os.path.join(d, "L-" + n + ".html"), "w").write(s)
print("ok")
