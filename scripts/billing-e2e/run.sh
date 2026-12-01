#!/bin/zsh
# Billing e2e + stress, one command (README.md). Usage: run.sh <test-key file> [real|mock|stress|all|stop]
set -u
ROOT=${0:A:h:h:h}; E=$ROOT/scripts/billing-e2e; KEYS=${1:?test key file}; WHAT=${2:-all}
TMP=${E2E_TMP:-$ROOT/.e2e-tmp}; mkdir -p $TMP
if [[ $WHAT == stop ]]; then for p in $TMP/*.pid(N); do kill $(cat $p) 2>/dev/null; rm -f $p; done; exit 0; fi
grep -q '^PAYSTACK_SECRET_KEY=sk_test_' $KEYS || { echo "need a TEST key in $KEYS"; exit 2; }
up() { curl -s -o /dev/null -m 2 $1 }
cd $ROOT
supabase status >/dev/null 2>&1 || supabase start -x studio,realtime,storage-api,imgproxy,logflare,vector,supavisor,postgres-meta,edge-runtime || exit 2
SRK=$(supabase status -o env | sed -n 's/^SERVICE_ROLE_KEY="\(.*\)"/\1/p'); API=$(supabase status -o env | sed -n 's/^API_URL="\(.*\)"/\1/p')
if ! up http://127.0.0.1:4610; then
  node -e '
const http=require("http"),fs=require("fs");let n=0;http.createServer((q,s)=>{let b="";q.on("data",c=>b+=c);q.on("end",()=>{let j;try{j=JSON.parse(b)}catch{j={}};const l=(q.url.endsWith("/batch")?j:[j]).filter(m=>m&&m.to);const ids=l.map(m=>{const id="cap_"+Date.now()+"_"+(++n);fs.appendFileSync(process.argv[1],JSON.stringify({id,to:m.to,subject:m.subject,text:m.text})+"\n");return{id}});s.writeHead(200,{"content-type":"application/json"});s.end(JSON.stringify(q.url.endsWith("/batch")?{data:ids}:ids[0]))})}).listen(4610,"0.0.0.0")' $TMP/mail.jsonl &
  echo $! > $TMP/mail.pid
fi
{ grep '^PAYSTACK_SECRET_KEY=' $KEYS; echo NOTIFY_LIVE=1; echo RESEND_API_KEY=local-capture; echo RESEND_URL=http://host.docker.internal:4610/emails; echo LINK_ALLOWED_ORIGINS=http://localhost:3013; } > $TMP/fn.env; chmod 600 $TMP/fn.env
if [[ ! -f $TMP/fn.pid ]]; then supabase functions serve --env-file $TMP/fn.env --no-verify-jwt > $TMP/fn.log 2>&1 & echo $! > $TMP/fn.pid; sleep 8; fi
up http://127.0.0.1:4700/stats || { node $E/load-paystack.mjs --port 4700 > $TMP/mock.log 2>&1 & echo $! > $TMP/mock.pid; sleep 1; }
printf 'PAYSTACK_SECRET_KEY=sk_test_local_mock_not_a_real_key\nPAYSTACK_URL=http://127.0.0.1:4700\nSUPABASE_URL=%s\nSUPABASE_SERVICE_ROLE_KEY=%s\nLINK_ALLOWED_ORIGINS=http://localhost:3013\n' $API $SRK > $TMP/mock.env
if ! up http://127.0.0.1:8710; then (cd supabase/functions && DENO_SERVE_ADDRESS=tcp:127.0.0.1:8710 npx -y deno@2.5.6 run -A --node-modules-dir=none --env-file=$TMP/mock.env billing/index.ts > $TMP/mockfn.log 2>&1 & echo $! > $TMP/mockfn.pid); sleep 20; fi
rc=0
MOCKENV=(E2E_FN=http://127.0.0.1:8710 E2E_PAYSTACK=http://127.0.0.1:4700 E2E_KEY_FILE=$TMP/mock.env E2E_MAIL=$TMP/mail.jsonl)
[[ $WHAT == (mock|all) ]] && { env $MOCKENV node $E/functional-mock.mjs || rc=1 }
[[ $WHAT == (real|all) ]] && { E2E_KEY_FILE=$KEYS E2E_PAGES=$TMP/pages.jsonl node $E/functional-real.mjs || rc=1 }
RESTART="kill -9 \$(lsof -tiTCP:8710 -sTCP:LISTEN) 2>/dev/null; cd $ROOT/supabase/functions && (DENO_SERVE_ADDRESS=tcp:127.0.0.1:8710 npx -y deno@2.5.6 run -A --node-modules-dir=none --env-file=$TMP/mock.env billing/index.ts > $TMP/mockfn.log 2>&1 &); until curl -s -o /dev/null -m 1 http://127.0.0.1:8710; do sleep 1; done"
[[ $WHAT == (stress|all) ]] && { env $MOCKENV E2E_FN_RESTART="$RESTART" node $E/stress.mjs all --n ${E2E_LEVELS:-500,5000} || rc=1 }
exit $rc
