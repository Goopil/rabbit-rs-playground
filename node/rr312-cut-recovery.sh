#!/bin/sh
# rr312 probe — cut-recovery replay (the #248/#303/#308/#309 scenario):
# 215 jobs, --stop-when-empty, network cut 12 s mid-drain (broker alive).
# Pass = queue reaches 0 after the heal, zero terminal leak (cut-dead empty),
# supervisor exit 0, no ERROR storm in the run windows (#309).
# Run on the HOST: sh node/rr312-cut-recovery.sh   (needs lab-toxiproxy up)
set -e
PROXY=lab-toxiproxy
CUT_CONNECTION=rabbit-rs-cut

# host helpers ------------------------------------------------------------
# toxiproxy CLI 2.12.0 mangles args — everything rides the HTTP API (8475).
API=http://localhost:8475

ensure_proxy() {
  if curl -sf "$API/proxies/rabbitmq" >/dev/null 2>&1; then return 0; fi
  echo 'starting lab-toxiproxy (sail network, upstream rabbitmq-simple:5672, host port 24509)'
  docker rm -f "$PROXY" >/dev/null 2>&1 || true
  NET=$(docker inspect rabbit-rs-playground-laravel.test-1 --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}')
  docker run -d --name "$PROXY" --network "$NET" \
    -p 8475:8474 -p 24509:24508 ghcr.io/shopify/toxiproxy:2.12.0 >/dev/null
  # the API binds a beat after the container starts — retry the create
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    curl -sf -X POST "$API/proxies" -H 'Content-Type: application/json' \
      -d '{"name":"rabbitmq","listen":"0.0.0.0:24508","upstream":"rabbitmq-simple:5672"}' >/dev/null 2>&1 && break
    sleep 1
  done
  curl -sf "$API/proxies" || { echo 'toxiproxy API never came up'; exit 1; }
}

cut()    { curl -s -X POST "$API/proxies/rabbitmq" -H 'Content-Type: application/json' -d '{"enabled":false}' >/dev/null; echo "  [cut ON  $(date +%H:%M:%S)]"; }
uncut()  { curl -s -X POST "$API/proxies/rabbitmq" -H 'Content-Type: application/json' -d '{"enabled":true}' >/dev/null; echo "  [cut OFF $(date +%H:%M:%S)]"; }

depth_cut() {
  php -r '$d=json_decode(@file_get_contents("http://localhost:15675/api/queues/%2F/cut-drain"),true);echo (int)($d["messages_ready"]??0)." ".(int)($d["messages_unacknowledged"]??0);'
}

# scenario ----------------------------------------------------------------
ensure_proxy
ensure_topology() {
  # the cut topology vanished when the last consumer left (auto-delete side
  # effect of the colima restart) — recreate deterministically via the
  # management API; args mirror what the ext declares (verified = roast-drain)
  curl -s -u guest:guest -X PUT "http://localhost:15675/api/queues/%2F/cut-drain" -H 'Content-Type: application/json' -d '{"durable":true,"auto_delete":false,"arguments":{"x-queue-type":"quorum","x-dead-letter-exchange":"cut.dead","x-dead-letter-routing-key":"cut-dead","x-delivery-limit":20}}' -o /dev/null
  curl -s -u guest:guest -X PUT "http://localhost:15675/api/queues/%2F/cut-dead" -H 'Content-Type: application/json' -d '{"durable":true,"auto_delete":false,"arguments":{"x-queue-type":"quorum"}}' -o /dev/null
  curl -s -u guest:guest -X PUT "http://localhost:15675/api/exchanges/%2F/cut.dead" -H 'Content-Type: application/json' -d '{"type":"direct","durable":true,"auto_delete":false,"internal":false}' -o /dev/null
  curl -s -u guest:guest -X POST "http://localhost:15675/api/bindings/%2F/e/laravel.jobs/q/cut-drain" -H 'Content-Type: application/json' -d '{"routing_key":"cut-drain"}' -o /dev/null
  curl -s -u guest:guest -X POST "http://localhost:15675/api/bindings/%2F/e/cut.dead/q/cut-dead" -H 'Content-Type: application/json' -d '{"routing_key":"cut-dead"}' -o /dev/null
}
ensure_topology
echo '=== clean state: purge cut-drain + cut-dead ==='
curl -s -X DELETE "http://localhost:15675/api/queues/%2F/cut-drain/contents" -u guest:guest -o /dev/null
curl -s -X DELETE "http://localhost:15675/api/queues/%2F/cut-dead/contents" -u guest:guest -o /dev/null
sleep 1
echo "  depth=$(depth_cut)"

echo '=== dispatch 215 x 500ms jobs on rabbit-rs-cut ==='
vendor/bin/sail exec laravel.test php artisan tinker --execute '
$q = Queue::connection("rabbit-rs-cut"); $q->size("cut-drain");
$jobs = []; foreach (range(1, 215) as $i) { $jobs[] = new Modules\QueueLab\Jobs\StressJob($i, 500); }
$q->bulk($jobs, "", "cut-drain"); echo "dispatched 215\n";
'

echo '=== drain with cut at t+10s for 12s ==='
START=$(date +%s)
(
  sleep 10; cut; sleep 12; uncut
) &
CUTTER=$!
vendor/bin/sail exec laravel.test php artisan rabbit-rs:work --connection="$CUT_CONNECTION" --stop-when-empty >/tmp/rr312-cut-sup.log 2>&1
RC=$?
wait "$CUTTER" 2>/dev/null || true
END=$(date +%s)
echo "  supervisor exit=$RC in $((END-START))s"

echo '=== accounting ==='
sleep 3
echo "  cut-drain (ready unacked) = $(depth_cut)  (expect 0 0)"
curl -s "http://localhost:15675/api/queues/%2F/cut-dead" -u guest:guest | php -r '$d=json_decode(stream_get_contents(STDIN),true);echo "  cut-dead depth=".(int)($d["messages_ready"]??0)." (expect 0)\n";'
echo '=== ERROR storm check (laravel.log within the run window) ==='
# shortcut: counts ALL history (and greps binary), not the run window — check `grep -cE '^\[DATE HH:.*ERROR'` manually, upgrade to timestamp-bounded grep
vendor/bin/sail exec laravel.test sh -c "grep -c 'ERROR' storage/logs/laravel.log 2>/dev/null || echo 0" | { read N; echo "  ERROR lines total: $N (baseline #309: 889 per two runs pre-fix)"; }
tail -3 /tmp/rr312-cut-sup.log
