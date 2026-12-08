#!/bin/sh
# SOLAR-790 load test (item 1): the 500-plant fleet on the local solar-790 stack, with open apps,
# a 60-day import, a day-turn burst and an alert burst, and the database capped like production's
# box. LOCAL only: every URL is 127.0.0.1 or a container on the stack's own network.
#   load-test/v3/run-790.sh <scratch dir> <label> [minutes] [db memory] [pool] [fleet shape, fleet.mjs]
#   e.g. load-test/v3/run-790.sh /tmp/lt before-items-2-5 20 600m 6
# What it does, and undoes at the end (also on a failure):
#   1. PostgREST with production's pool (db_pool <pool>, lifetime 600 s, idle 30 s) and its admin
#      port, in place of the stack's own (stopped, started again after), so the functions and the
#      apps share one pool as live
#   2. the fake SunSynk (sunsynk.mjs <shape>) and the edge runtime with every function (edge-main.ts)
#   3. the fleet (load.ts <shape>), the database container capped at <db memory> (+1 GB swap)
#   4. drive.ts with scenario-790.json; the result goes to <scratch>/<label>.json
#   5. the fleet cleared (lt3.clear), the cap lifted, the containers and the mock stopped
set -eu
S=$1; LABEL=$2; MIN=${3:-20}; MEM=${4:-600m}; POOL=${5:-6}; SHAPE=${6:-500}
REPO=$(cd "$(dirname "$0")/../.." && pwd)
DB=postgresql://postgres:postgres@127.0.0.1:57322/postgres
NET=supabase_network_solar-790; DBC=supabase_db_solar-790; REST=supabase_rest_solar-790
DENO="npx -y deno@2.5.6"
mkdir -p "$S"; umask 077

teardown() {
  set +e
  [ -f "$S/mock.pid" ] && kill "$(cat "$S/mock.pid")" 2>/dev/null && rm -f "$S/mock.pid"
  docker logs lt-edge > "$S/edge.log" 2>&1; docker inspect -f 'edge exit {{.State.ExitCode}} oom {{.State.OOMKilled}}' lt-edge >> "$S/edge.log" 2>&1
  docker logs lt-rest > "$S/rest.log" 2>&1
  docker rm -f lt-edge lt-rest >/dev/null 2>&1
  docker start "$REST" >/dev/null 2>&1
  # the cap off: docker can't set 0 back, so the whole VM; swap first above it, then unlimited (runc refuses one step)
  VM=$(docker info --format '{{.MemTotal}}')
  docker update --memory "$VM" --memory-swap "$((VM * 2))" "$DBC" >/dev/null 2>&1 && docker update --memory-swap -1 "$DBC" >/dev/null 2>&1
  $DENO eval --node-modules-dir=none "import postgres from 'npm:postgres@3.4.5'; const s = postgres('$DB', {max: 1, onnotice: () => {}}); await s\`select lt3.clear()\`; await s.end();" >/dev/null 2>&1
  rm -f "$S/rest.env" "$S/edge.env" "$S/oct.key"
}
trap teardown EXIT INT TERM

# the stack's signing key (its oct JWK): tokens for the apps and the functions' service key
docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$REST" | grep '^PGRST_' > "$S/rest.env"
grep '^PGRST_JWT_SECRET=' "$S/rest.env" | cut -d= -f2- | python3 -c "import sys,json; print([k['k'] for k in json.loads(sys.stdin.read())['keys'] if k['kty']=='oct'][0])" > "$S/oct.key"
SERVICE=$(node -e "
const {createHmac}=require('node:crypto'); const k=Buffer.from(require('fs').readFileSync('$S/oct.key','utf8').trim(),'base64url');
const b=(o)=>Buffer.from(JSON.stringify(o)).toString('base64url'); const h=b({alg:'HS256',typ:'JWT'})+'.'+b({role:'service_role',iss:'supabase-demo',exp:4102444800});
console.log(h+'.'+createHmac('sha256',k).update(h).digest('base64url'))")

# 1. PostgREST with production's pool
IMG=$(docker inspect -f '{{.Config.Image}}' "$REST")
docker stop "$REST" >/dev/null
{ grep -v -E '^PGRST_(DB_POOL|ADMIN_SERVER_PORT)' "$S/rest.env"; echo "PGRST_DB_POOL=$POOL"; echo PGRST_DB_POOL_MAX_LIFETIME=600;
  echo PGRST_DB_POOL_MAX_IDLETIME=30; echo PGRST_DB_POOL_ACQUISITION_TIMEOUT=10; echo PGRST_ADMIN_SERVER_PORT=3001; } > "$S/rest.env.run"
mv "$S/rest.env.run" "$S/rest.env"
docker run -d --name lt-rest --network "$NET" --network-alias "$REST" --network-alias rest \
  -p 127.0.0.1:57401:3000 -p 127.0.0.1:57402:3001 --env-file "$S/rest.env" "$IMG" >/dev/null

# 2. fake SunSynk and the functions
node "$REPO/load-test/v3/sunsynk.mjs" "$SHAPE" 4500 > "$S/mock.log" 2>&1 & echo $! > "$S/mock.pid"
{ echo "SUPABASE_URL=http://supabase_kong_solar-790:8000"; echo "SUPABASE_SERVICE_ROLE_KEY=$SERVICE";
  echo "SUNSYNK_API_BASE=http://host.docker.internal:4500"; echo SUNSYNK_APP_KEY=lt; echo SUNSYNK_APP_SECRET=lt;
  echo CPU_LIMIT_MS=2000; echo WORKER_REUSE=1; } > "$S/edge.env"
docker run -d --name lt-edge --network "$NET" --add-host host.docker.internal:host-gateway \
  --add-host api.sunsynk.net:127.0.0.1 --add-host us.i.posthog.com:127.0.0.1 --add-host api.resend.com:127.0.0.1 \
  --add-host pmakzojwhouamawgszrc.supabase.co:127.0.0.1 \
  -p 127.0.0.1:57403:9000 --env-file "$S/edge.env" \
  -v "$REPO/supabase/functions:/home/deno/functions:ro" -v "$REPO/load-test/edge-main.ts:/home/deno/main/index.ts:ro" \
  "$(docker images --format '{{.Repository}}:{{.Tag}}' | grep edge-runtime | sort -V | tail -1)" \
  start --main-service /home/deno/main -p 9000 --policy per_worker >/dev/null
until curl -s -m 2 -o /dev/null http://127.0.0.1:57402/ready && curl -s -m 2 -o /dev/null http://127.0.0.1:4500/__stats; do sleep 1; done

# 3. the fleet, then the cap
$DENO run -A --node-modules-dir=none "$REPO/load-test/v3/load.ts" "$SHAPE" "$DB"
docker update --memory "$MEM" --memory-swap "$(( $(echo "$MEM" | tr -d m) + 1024 ))m" "$DBC" >/dev/null

# 4. the run
OPTS=$(sed -e "s#@MIN@#$MIN#g" -e "s#@LABEL@#$LABEL#g" -e "s#@KEY@#$SERVICE#g" -e "s#@KEYFILE@#$S/oct.key#g" "$REPO/load-test/v3/scenario-790.json")
$DENO run -A --node-modules-dir=none "$REPO/load-test/v3/drive.ts" "$OPTS" | tee "$S/$LABEL.json"
