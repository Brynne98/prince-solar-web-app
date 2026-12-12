#!/bin/bash
SHA=$1; S=$2
sleep 30
while true; do
  J=$(gh run list -R Brynne98/prince-solar-web-app --commit $SHA --json name,status,conclusion)
  N=$(echo "$J" | python3 -c "import json,sys; r=json.load(sys.stdin); print(len(r), sum(x['status']!='completed' for x in r), sum(x['status']=='completed' and x['conclusion'] not in ('success','skipped') for x in r))")
  set -- $N
  if [ "$1" -gt 0 ] && [ "$2" -eq 0 ]; then
    if [ "$3" -ne 0 ]; then echo "CI FAILED: $J"; exit 1; fi
    break
  fi
  sleep 30
done
echo CI green
rm -rf "${S:?}/rel"; git clone -q git@github.com:Brynne98/prince-solar-web-app.git "$S/rel" && cd "$S/rel" && [ "$(git rev-parse HEAD)" = "$SHA" ] || { echo "clone head mismatch"; exit 1; }
npm ci >/dev/null 2>&1 && npm run release -- --frontend-only 2>&1 | tail -15
echo "release exit ${PIPESTATUS[0]}"
