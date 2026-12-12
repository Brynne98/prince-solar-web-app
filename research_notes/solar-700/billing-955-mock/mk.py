import sys, pathlib
S = pathlib.Path(sys.argv[0]).parent
font = (S / 'font.css').read_text().replace('font-family:Space', "font-family:'Space Grotesk'")
theme = sys.argv[1] if len(sys.argv) > 1 else 'dark'

DARK = """--bg:#0a0d12;--panel:#11161d;--panel-2:#141a22;--panel-head:#171d26;--line:rgba(255,255,255,.07);--line-2:rgba(255,255,255,.12);
--text:#e7ecf2;--muted:#9aa5b3;--warn-rgb:245,158,11;--bad-rgb:239,68,68;--warn:#f59e0b;--bad:#ef4444;--accent:#3ddc84;--on-accent:#07130c;--edge:var(--line);--shadow:none;--scrim:rgba(4,6,9,.6)"""
LIGHT = """--bg:#eaedf2;--panel:#fff;--panel-2:#f1f4f8;--panel-head:#f4f6f9;--line:rgba(15,23,42,.09);--line-2:rgba(15,23,42,.16);
--text:#111827;--muted:#4b5563;--warn-rgb:180,71,14;--bad-rgb:185,28,28;--warn:#b4470e;--bad:#b91c1c;--accent:#137a3a;--on-accent:#fff;--edge:transparent;--shadow:0 1px 2px rgba(15,23,42,.05),0 3px 10px rgba(15,23,42,.05);--scrim:rgba(15,23,42,.35)"""

css = font + """
*{box-sizing:border-box}
.app{""" + (DARK if theme == 'dark' else LIGHT) + """;background:var(--bg);color:var(--text);font:14px/1.45 'Space Grotesk',system-ui,sans-serif;border-radius:12px;padding:16px}
.st{margin:0 0 28px}
.cap{font:600 11px/1.4 system-ui;letter-spacing:.06em;text-transform:uppercase;color:var(--muted);margin:0 0 4px}
.why{font-size:12.5px;color:var(--muted);margin:0 0 10px}
.app h1{font-size:22px;letter-spacing:-.01em;margin:0 0 14px}
.card{background:var(--panel);border:1px solid var(--edge);box-shadow:var(--shadow);border-radius:16px;margin:0 0 8px;overflow:hidden}
.hd{display:flex;align-items:center;justify-content:space-between;gap:12px;background:var(--panel-head);padding:12px 16px}
.hd h2{margin:0;font-size:16px;font-weight:600}.hd small{display:block;color:var(--muted);font-size:13px;margin-top:2px;font-weight:400}
.bd{padding:16px}
.row{display:flex;justify-content:space-between;gap:16px;align-items:baseline}.row+.row{margin-top:10px}
.row>span:first-child{color:var(--muted)}.row>span:last-child{text-align:right;font-weight:500}
.row small,.bill small{display:block;color:var(--muted);font-size:13px;font-weight:400}
.btn{font:inherit;font-size:13px;padding:8px 16px;border-radius:8px;border:1px solid var(--line-2);background:none;color:var(--text);white-space:nowrap;flex:none}
.btn.go{background:var(--accent);color:var(--on-accent);border:none;font-weight:600}
.btn.bad{color:var(--bad);border-color:rgba(var(--bad-rgb),.45)}
.note{border-radius:12px;padding:12px 14px;display:flex;flex-wrap:wrap;gap:10px 16px;align-items:center;justify-content:space-between}
.note p{margin:0;flex:1 1 240px}.note .btn{margin-left:auto}
.note.warn{background:rgba(var(--warn-rgb),.08)}.note.bad{background:rgba(var(--bad-rgb),.08)}
.note b{display:block}
.bd>.note+.row,.bd>.row+.note{margin-top:14px}
.cardrow{display:flex;gap:12px;align-items:center}
.visa{font:italic 900 12.5px Arial;background:#fff;color:#1a1f71;border-radius:5px;padding:7px 8px;border:1px solid #cdd2df}
.bill{display:flex;justify-content:space-between;gap:16px;padding:12px 16px;font-variant-numeric:tabular-nums}
.bill+.bill{border-top:1px solid var(--line)}.bill>span:last-child{text-align:right;font-weight:500}
.muted{color:var(--muted)}
.scrim{background:var(--scrim);border-radius:16px;padding:24px 12px}
.dlg{max-width:440px;margin:0 auto;background:var(--panel);border-radius:16px;padding:20px;border:1px solid var(--line)}
.dlg h2{margin:0 0 14px;font-size:18px}.dlg p{margin:0 0 12px}
.box{background:var(--panel-2);border-radius:12px;padding:12px 14px}.box div+div{margin-top:10px}.box b{display:block}
.due{display:flex;justify-content:space-between;align-items:baseline;margin:0 0 12px}.due b{font-size:22px}
.acts{display:flex;justify-content:flex-end;gap:8px;margin-top:18px}
.new{display:inline-block;font:600 10px system-ui;color:var(--warn);border:1px solid currentColor;border-radius:4px;padding:0 4px;margin-left:6px;vertical-align:middle}
@media(max-width:420px){.hd,.bd{padding:12px}.bill{padding:12px}.row{font-size:13.5px}}
"""

visa = '<div class="cardrow"><span class="visa">VISA</span><span>Visa •••• 4081<small class="muted" style="display:block;font-size:13px">Expires 12/30</small></span></div>'
def card(btn=True, body=None):
    b = '<button class="btn">Change card</button>' if btn is True else (btn or '')
    return f'<div class="card"><div class="hd"><h2>Card</h2>{b}</div><div class="bd">{body or visa}</div></div>'
def bills(plan='Home', amt='R49', extra=''):
    rows = extra + ''.join(f'<div class="bill"><span>{d}<small>{plan}, monthly</small></span><span>{amt}</span></div>' for d in ['5 Dec 2026', '5 Nov 2026', '5 Oct 2026'])
    return f'<div class="card"><div class="hd"><h2>Payment history</h2></div>{rows}</div>'
def rest(*names):
    return '<p class="muted" style="font-size:12.5px;margin:6px 0 0">Under it: ' + ', '.join(names) + ' (as in 1).</p>' if names else '<p class="muted" style="font-size:12.5px;margin:6px 0 0">Nothing under it.</p>'
cancel = '<div class="card"><div class="hd"><h2>Cancellation</h2><button class="btn bad">Cancel plan</button></div></div>'
def plan(name, price, btn, body):
    sub = f'<small>{price}</small>' if price else ''
    return f'<div class="card"><div class="hd"><h2>{name}{sub}</h2>{btn}</div><div class="bd">{body}</div></div>'
def row(k, v, sub=None):
    s = f'<small>{sub}</small>' if sub else ''
    return f'<div class="row"><span>{k}</span><span>{v}{s}</span></div>'
change = '<button class="btn">Change plan</button>'
see = '<button class="btn go">See plans</button>'

states = [
 ('Active, monthly', 'Pick 1 and 3. One card per part, button top right. Card shown once, in Card.',
  plan('Home', 'R49 a month', change, row('Plants', '2 of 2 plants chosen') + row('Next payment', 'R49 on 5 Jan 2027')) + card() + bills() + cancel),
 ('Plan plus free places', 'Free places on top of a plan, said under the count (as today).',
  plan('Home', 'R490 a year', change, row('Plants', '3 of 7 plants chosen', '2 with Home + 5 free from Prince Solar') + row('Next payment', 'R490 on 5 Dec 2027')) + rest('Card', 'Payment history', 'Cancellation')),
 ('Free week', 'No card yet, nothing paid: Plan card only.',
  plan('Free week', 'Free until Tuesday 5 Jan', see, row('Plants', '2 of 5 plants chosen')) + rest()),
 ('Cancel booked', 'Pick 2 and 4. One dated notice with Keep Home. No Cancellation card.',
  plan('Home', 'R49 a month', '', row('Plants', '2 of 2 plants chosen') + row('Next payment', 'No payment scheduled<span class="new">2</span>') +
       '<div class="note warn" style="margin-top:14px"><p>Home ends on 5 Jan 2027. Readings stop then; history is kept 30 days.</p><button class="btn">Keep Home</button></div>') + rest('Card', 'Payment history')),
 ('Smaller plan booked', 'Pick 7. Names the plants that stop. Next payment is the smaller plan.',
  plan('Family', 'R99 a month', change, row('Plants', '3 of 5 plants chosen') + row('Next payment', 'R49 on 5 Jan 2027') +
       '<div class="note warn" style="margin-top:14px"><p>Moves to Home on 5 Jan 2027. Cottage stops and its history is deleted then.</p><button class="btn">Keep Family</button></div>') + rest('Card', 'Payment history', 'Cancellation')),
 ('Payment failed', 'Pick 6. First thing on the page, one button. Plan facts under it.',
  plan('Home', 'R49 a month', '', '<div class="note bad"><p><b>Payment failed</b>Your R49 payment didn\'t go through. We\'ll try your card again on 8 Jan 2027. Pay by 19 Jan 2027 to keep your readings.</p><button class="btn go">Pay with another card</button></div>' + row('Plants', '2 of 2 plants chosen')) + rest('Card (no Change card)', 'Payment history')),
 ('Checking a payment', 'The bank is still answering: no button.',
  plan('Home', 'R49 a month', '', '<div class="note warn"><p>We\'re still checking your R49 payment. You don\'t need to do anything.</p></div>' + row('Plants', '2 of 2 plants chosen')) + rest('Card (no Change card)', 'Payment history')),
 ('Plan ended', 'See plans in the head. History date from the server.',
  plan('No plan', 'Home ended on 5 Jan 2027', see, '<p style="margin:0">Readings have stopped. History is kept until 4 Feb 2027.</p>') + rest('Card (no Change card)', 'Payment history')),
 ('Free plant allowance', 'Pick 2. Nothing due, so "No payment scheduled".',
  plan('Free plant allowance', 'Free until 12 Mar 2027', '<button class="btn">See plans</button>', row('Plants', '2 of 5 plants chosen') + row('Next payment', 'No payment scheduled')) + rest()),
 ('No card saved', 'A card switched off after a decline: Add card.',
  plan('Home', 'R49 a month', change, row('Plants', '2 of 2 plants chosen') + row('Next payment', 'R49 on 5 Jan 2027')) + card('<button class="btn">Add card</button>', '<span class="muted">No card saved.</span>') + rest('Payment history', 'Cancellation')),
 ('Plants to choose', 'A plan shrank: nothing is read until the owner picks.',
  plan('Home', 'R49 a month', change, '<div class="note warn"><p>Home reads 2 plants. Nothing is read until you choose.</p><button class="btn go">Choose plants</button></div>' + row('Next payment', 'R49 on 5 Jan 2027')) + rest('Card', 'Payment history', 'Cancellation')),
 ('Money taken back', 'A lost dispute, no plan running. Refund shown under its amount (pick 3).',
  plan('No plan', 'Home ended on 5 Jan 2027', '', '<div class="note bad"><p><b>Payment due</b>Your bank took back R49 you paid us in a dispute. Pay it to start a plan again.</p><button class="btn go">Pay</button></div><p style="margin:14px 0 0">Readings have stopped. History is kept until 4 Feb 2027.</p>') +
  bills(extra='<div class="bill"><span>6 Jan 2027<small>Money taken back, 6 Jan 2027</small></span><span>R49</span></div><div class="bill"><span>5 Jan 2027<small>Home, monthly</small></span><span>R49<small>Refunded</small></span></div>')),
]
dialogs = [
 ('Cancel pop-up', 'Pick 5. What stays and what stops, by date.',
  '<h2>Cancel Home?</h2><div class="box"><div><b>Until 5 Jan 2027</b>Nothing changes. Nothing more is charged.</div><div><b>On 5 Jan 2027</b>Readings stop. History is kept until 4 Feb 2027, then deleted.</div></div><div class="acts"><button class="btn">Keep Home</button><button class="btn bad">Cancel plan</button></div>'),
 ('Change card step', 'Pick 8. Before Paystack opens. R1 is our checked minimum (live: 100 cents, refunded).',
  '<h2>Change card</h2><p>Paystack will charge R1 to check your card. We\'ll refund it once your card is saved.</p><div class="acts"><button class="btn">Cancel</button><button class="btn go">Continue</button></div>'),
 ('Pay, saved card', 'As today.',
  '<h2>Start Home</h2><div class="due"><span>Due today</span><b>R49</b></div><div class="box"><div>Then R49 a month from 5 Feb 2027.</div><div style="display:flex;justify-content:space-between"><span>Card</span><b style="display:inline">Visa •••• 4081</b></div></div><div class="acts"><button class="btn">Cancel</button><button class="btn go">Pay</button></div>'),
 ('Pay, new card', 'Pick 9. Same review, then Paystack opens for the card.',
  '<h2>Start Home</h2><div class="due"><span>Due today</span><b>R49</b></div><div class="box"><div>Then R49 a month from 5 Feb 2027.</div><div style="display:flex;justify-content:space-between"><span>Card</span><b style="display:inline">On the next page</b></div></div><div class="acts"><button class="btn">Cancel</button><button class="btn go">Pay</button></div>'),
]
out = ['<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><style>', css, '</style></head><body><div class="app">']
n = 0
for t, w, h in states:
    n += 1
    out.append(f'<div class="st"><div class="cap">{n}. {t}</div><div class="why">{w}</div><h1>Billing</h1>{h}</div>')
for t, w, h in dialogs:
    n += 1
    out.append(f'<div class="st"><div class="cap">{n}. {t}</div><div class="why">{w}</div><div class="scrim"><div class="dlg">{h}</div></div></div>')
out.append('</div></body></html>')
(S / f'mock-{theme}.html').write_text(''.join(out))
