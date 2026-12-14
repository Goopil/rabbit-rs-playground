#!/bin/sh
# rr312 probe — bulk() chunking contract (0.3.11): native publishBatch bounds
# are 256 messages and 1 MiB cumulative payload per native call; bulk() splits
# past either bound; a single message >1 MiB cannot be split and fails that
# chunk with the native per-message error; partial success keeps earlier chunks.
# Run INSIDE the container: sail exec laravel.test sh node/rr312-bulk-chunking.sh
# Horizon must be terminated first (it eats the bulk queue).
set -e

API=http://guest:guest@rabbitmq-simple:15672
APIU=http://rabbitmq-simple:15672 # cred-less: creds in the URL make the API answer 405 to DELETE (GET is fine)
Q=bulk

depth() {
  php -r '$d=json_decode(@file_get_contents("'"$API"'/api/queues/%2F/'"$Q"'"),true);echo (int)($d["messages_ready"]??-1);'
}

poll() { # poll <target> <label> — broker depth is authoritative (bug 10 stale size())
  for i in $(seq 1 40); do
    D=$(depth); [ "$D" -ge "$1" ] && { echo "  $2: depth=$D after ${i}x0.5s"; return 0; }
    sleep 0.5
  done
  echo "  FAIL $2: depth=$(depth), wanted >= $1"; return 1
}

purge() {
  # DELETE /contents is the management API's purge endpoint (POST /purge
  # returns 405). Must hit the cred-less URL with -u (see APIU) and retry
  # until the stats show 0 — quorum stats lag the delete by a few seconds.
  # raw -i dump on first attempt: the 405s seen in-script never reproduced
  # manually — this settles what the server actually answers.
  CODE=$(curl -s -u guest:guest -X DELETE "$APIU/api/queues/%2F/$Q/contents" -o /dev/null -w '%{http_code}')
  [ "$CODE" = 204 ] || echo "  purge raw: $(curl -s -i -u guest:guest -X DELETE "$APIU/api/queues/%2F/$Q/contents" | head -8 | tr '\n' '|')"
  for i in $(seq 1 30); do
    [ "$(depth)" -le 0 ] && break
    CODE=$(curl -s -u guest:guest -X DELETE "$APIU/api/queues/%2F/$Q/contents" -o /dev/null -w '%{http_code}')
    sleep 0.5
  done
  echo "  purged (HTTP $CODE via $APIU) -> depth=$(depth)"
}

echo '=== A. 300 tiny jobs (256-message bound: 2 native calls) ==='
purge
php artisan tinker --execute '
$q = Queue::connection("rabbit-rs"); $q->size("bulk");
$jobs = [];
foreach (range(1, 300) as $i) { $jobs[] = new Modules\QueueLab\Jobs\StressJob($i); }
try { $r = $q->bulk($jobs, "", "bulk"); echo "bulk(300) ok, returned ".(is_countable($r)?count($r):"n/a")."\n"; }
catch (\Throwable $e) { echo "bulk(300) THREW: ".get_class($e).": ".$e->getMessage()."\n"; }
'
poll 300 "A.1 300 tiny land"
purge

echo '=== B. 100 x 12KB jobs (1MiB cumulative bound, <256 msgs: chunked) ==='
php artisan tinker --execute '
$q = Queue::connection("rabbit-rs"); $q->size("bulk");
$jobs = [];
foreach (range(1, 100) as $i) { $jobs[] = new Modules\QueueLab\Jobs\PayloadJob($i, str_repeat("x", 12 * 1024)); }
try { $q->bulk($jobs, "", "bulk"); echo "bulk(100x12KB) ok\n"; }
catch (\Throwable $e) { echo "bulk(100x12KB) THREW: ".get_class($e).": ".$e->getMessage()."\n"; }
'
poll 100 "B.1 100x12KB land"
purge

echo '=== C. tiny + fat(1.2MiB) (fat chunk fails, tiny chunk stays: partial success) ==='
php artisan tinker --execute '
$q = Queue::connection("rabbit-rs"); $q->size("bulk");
$jobs = [ new Modules\QueueLab\Jobs\StressJob(1), new Modules\QueueLab\Jobs\PayloadJob(2, str_repeat("f", 1200 * 1024)) ];
try { $q->bulk($jobs, "", "bulk"); echo "bulk(tiny+fat) ok (unexpected)\n"; }
catch (\Throwable $e) { echo "bulk(tiny+fat) THREW: ".get_class($e).": ".$e->getMessage()."\n"; }
'
sleep 2
# poll: quorum stats take 1-2s+ to show a fresh publish — a single read right
# after the throw cannot distinguish "atomic, nothing sent" from "too early"
C=0
for i in $(seq 1 20); do
  D=$(depth); [ "$D" -ge 1 ] && { C=$D; break; }
  sleep 0.5
done
echo "  C.1 depth after partial failure = $C (poll 10s; 1 = partial success, 0 = atomic: whole bulk aborted)"
purge

echo '=== D. single fat(1.2MiB) alone (whole bulk fails, nothing lands) ==='
php artisan tinker --execute '
$q = Queue::connection("rabbit-rs"); $q->size("bulk");
try { $q->bulk([new Modules\QueueLab\Jobs\PayloadJob(9, str_repeat("f", 1200 * 1024))], "", "bulk"); echo "bulk(fat) ok (unexpected)\n"; }
catch (\Throwable $e) { echo "bulk(fat) THREW: ".get_class($e).": ".substr($e->getMessage(),0,200)."\n"; }
'
sleep 2
echo "  D.1 depth after fat-only failure = $(depth) (expect 0)"
purge
echo '=== done ==='
