#!/bin/sh
# rr312 probe — rabbit-rs:probe contract (0.3.11): K8s probes over worker
# statefiles at storage/framework/rabbit-rs/probes/{pid}.json.
#   alive: >=1 fresh statefile (mtime < max-age), no broker check
#   ready: every fresh statefile connected=true
#   startup: every fresh statefile state=running
#   prestop: signals fresh workers, waits for state in {draining,stopped}, exit 0 always
# Run INSIDE the container: sail exec laravel.test sh node/rr312-probes.sh
set -e
PROBES=storage/framework/rabbit-rs/probes
LOG=/tmp/rr312-probe-supervisor.log

cleanup() { kill "$SUP" 2>/dev/null; wait "$SUP" 2>/dev/null; true; }
trap cleanup EXIT

echo '=== 0. clean state: no supervisor running, probes dir listed ==='
ls -la "$PROBES" 2>/dev/null || echo "  (probes dir does not exist yet)"

echo '=== 1. start supervisor (rabbit-rs-work, 1 child) ==='
php artisan rabbit-rs:work --connection=rabbit-rs-work --workers=1 >"$LOG" 2>&1 &
SUP=$!
for i in $(seq 1 30); do
  [ -n "$(ls "$PROBES"/*.json 2>/dev/null)" ] && break
  sleep 1
done
sleep 4  # let it take a loop turn
echo '  statefiles:'
ls -la "$PROBES"/*.json
echo '  shape:'
cat "$PROBES"/*.json
echo

echo '=== 2. alive/ready/startup exit codes (all expect 0) ==='
php artisan rabbit-rs:probe alive --max-age=10;      echo "  alive -> $?"
php artisan rabbit-rs:probe ready --max-age=10;      echo "  ready -> $?"
# a child can be mid-restart (restart budget) — wait for every worker to be
# running before the startup check, else set -e kills the script on a booting
# statefile
for i in $(seq 1 20); do
  php artisan rabbit-rs:probe startup --max-age=10 >/dev/null 2>&1 && break
  sleep 0.5
done
php artisan rabbit-rs:probe startup --max-age=10;    echo "  startup -> $?"

echo '=== 3. staleness: SIGSTOP the child (loop frozen) -> alive fails at max-age=2 ==='
# probes dir accumulates statefiles from DEAD workers (Horizon, old runs) —
# the alphabetically-first file's pid is often long gone: pick a LIVE worker
CHILD=$(ps -o pid=,cmd= | grep 'queue:work rabbit-rs-work' | grep -v grep | awk '{print $1}' | head -1)
[ -n "$CHILD" ] || { echo '  FAIL: no live worker process found'; exit 1; }
echo "  child pid = $CHILD"
kill -STOP "$CHILD"
sleep 4
php artisan rabbit-rs:probe alive --max-age=2 && echo "  alive -> 0 (UNEXPECTED)" || echo "  alive -> 1 (fresh window missed, as expected)"
kill -CONT "$CHILD"
sleep 4
php artisan rabbit-rs:probe alive --max-age=10 && echo "  alive recovers -> 0" || echo "  alive -> nonzero (UNEXPECTED)"

echo '=== 4. prestop drain under load: 10 x 500ms jobs, prestop waits for draining ==='
php artisan tinker --execute '
$q = Queue::connection("rabbit-rs-work"); $q->size("work"); // prime pool
$jobs = []; foreach (range(1, 10) as $i) { $jobs[] = new Modules\QueueLab\Jobs\StressJob($i, 500); }
$q->bulk($jobs, "", "work"); echo "published 10x500ms\n";
'
sleep 1
php artisan rabbit-rs:probe prestop --timeout=30; echo "  prestop -> $? (expect 0)"
echo '  statefile right after prestop:'
cat "$PROBES"/*.json
echo
sleep 6
echo '  children alive after prestop (drain must not be fought by the restart budget):'
ps -o pid,stat,cmd | grep -E 'queue:work rabbit-rs-work' | grep -v grep || echo '  (no child running — drained and not respawned)'

echo '=== 5. broker accounting: all 10 jobs acked? ==='
php artisan tinker --execute '
$q = Queue::connection("rabbit-rs-work");
$empty = false;
for ($i = 0; $i < 30; $i++) { if ($q->size("work") === 0) { $empty = true; break; } usleep(500000); }
// no exit(0) here: tinker --execute re-exits 1 even on exit(0), set -e would eat the verdict
echo $empty ? "queue empty\n" : "STILL PENDING: size=".$q->size("work")."\n";
'
echo '=== supervisor log tail ==='
tail -5 "$LOG"
