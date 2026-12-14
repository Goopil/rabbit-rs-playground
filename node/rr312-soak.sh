#!/bin/sh
# rr312 soak — 30 min under continuous load, RSS of every worker sampled.
# Checks the runtime-registry LRU eviction (0.3.11 native) and general memory
# discipline: RSS must stay flat over the run (allow first-episode growth).
# Run INSIDE the container: sail exec laravel.test sh node/rr312-soak.sh
#   SOAK_MINUTES=60 to extend.
set -e
MINUTES=${SOAK_MINUTES:-30}
SAMPLES_LOG=/tmp/rr312-soak-rss.log
END=$(( $(date +%s) + MINUTES * 60 ))

cleanup() { kill "$SUP" "$DSP" 2>/dev/null; true; }
trap cleanup EXIT

echo "=== soak: $MINUTES min, 200 jobs/10s on work, 1 fixed worker ==="
php artisan tinker --execute 'Queue::connection("rabbit-rs-work")->clear("work");' >/dev/null 2>&1

php artisan rabbit-rs:work --connection=rabbit-rs-work --workers=1 >/tmp/rr312-soak-sup.log 2>&1 &
SUP=$!
sleep 8

: >"$SAMPLES_LOG"
DSP_BG=1
(
  while [ "$(date +%s)" -lt "$END" ]; do
    php artisan tinker --execute '
$q = Queue::connection("rabbit-rs-work"); $q->size("work");
$jobs = []; foreach (range(1, 200) as $i) { $jobs[] = new Modules\QueueLab\Jobs\StressJob($i, 5); }
$q->bulk($jobs, "", "work");
' >/dev/null 2>&1
    sleep 10
  done
) &
DSP=$!

while [ "$(date +%s)" -lt "$END" ]; do
  {
    date '+=== %H:%M:%S'
    ps -o rss=,pid=,cmd= | grep -E 'rabbit-rs:work|queue:work rabbit-rs-work' | grep -v grep | awk '{printf "  pid=%s rss=%dKB %s %s\n", $2, $1, $3, $4}'
  } >>"$SAMPLES_LOG"
  sleep 30
done

wait "$DSP" 2>/dev/null || true # dispatcher exit code propagates through wait; set -e must not eat the summary
sleep 20

echo '=== drain check + RSS summary ==='
php artisan tinker --execute '
$q = Queue::connection("rabbit-rs-work");
$empty = false;
for ($i = 0; $i < 60; $i++) { if ($q->size("work") === 0) { $empty = true; break; } usleep(1000000); }
// no exit(0): tinker --execute re-exits 1 even on exit(0), set -e would eat the summary
echo $empty ? "queue drained\n" : "STILL PENDING: size=".$q->size("work")."\n";
'
kill "$SUP" 2>/dev/null
php -r '
$l = file("/tmp/rr312-soak-rss.log");
$vals = [];
foreach ($l as $line) { if (preg_match("/rss=(\d+)KB/", $line, $m)) { $vals[] = (int) $m[1]; } }
if (!$vals) { echo "no samples\n"; exit(0); }
sort($vals);
printf("samples=%d min=%dKB p50=%dKB max=%dKB\n", count($vals), $vals[0], $vals[intdiv(count($vals), 2)], end($vals));
'
echo '=== supervisor log tail ==='
tail -3 /tmp/rr312-soak-sup.log
