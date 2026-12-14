#!/bin/sh
# rr312 probe — worker validation errors (0.3.11): --queue resolved by
# definition (unknown name -> typed error listing defined queues), pop(null)
# actionable error, --min-workers floor guard, fleet stop not blocked by an
# unresponsive child.
# Run INSIDE the container: sail exec laravel.test sh node/rr312-worker-errors.sh
set -e
LOG=/tmp/rr312-sup-stop.log

echo '=== 1. rabbit-rs:work --queue=unknown-queue (expect typed error, nonzero exit) ==='
php artisan rabbit-rs:work --connection=rabbit-rs-work --queue=unknown-queue 2>&1 | head -4 || echo "  (exit $? — nonzero as expected)"

echo '=== 2. pop(unknown queue) (expect actionable error naming the resolution path) ==='
php artisan tinker --execute '
try { Queue::connection("rabbit-rs-work")->pop("nope-not-defined"); echo "no throw (UNEXPECTED)\n"; }
catch (\Throwable $e) { echo get_class($e).": ".substr($e->getMessage(),0,300)."\n"; }
'

echo '=== 3. pop(null) on a MULTI-subscription connection (default, high-priority, bulk) ==='
php artisan tinker --execute '
$q = Queue::connection("rabbit-rs");
$q->push(new Modules\QueueLab\Jobs\StressJob(1, 0), [], "default");
$q->push(new Modules\QueueLab\Jobs\StressJob(2, 0), [], "high-priority");
try { $r = $q->pop(null); echo $r === null ? "no throw, resolved NULL\n" : "no throw, resolved job from queue: ".$r->getQueue()."\n"; }
catch (\Throwable $e) { echo get_class($e).": ".substr($e->getMessage(),0,300)."\n"; }
'
echo '  (single-subscription connection: pop(null) resolves to the default queue — no throw is the contract)'
php artisan tinker --execute '
echo "resolved: ".(Queue::connection("rabbit-rs-work")->pop(null) === null ? "null (empty queue)" : "a job")."\n";
'

echo '=== 4. --min-workers=0 floor guard ==='
php artisan rabbit-rs:work --connection=rabbit-rs-work --min-workers=0 --max-workers=2 2>&1 | head -4 || echo "  (exit $? — nonzero if rejected)"

echo '=== 5. fleet stop with an unresponsive child (must NOT block) ==='
php artisan rabbit-rs:work --connection=rabbit-rs-work --workers=2 >"$LOG" 2>&1 &
SUP=$!
sleep 8
CHILDREN=$(ps -o pid=,cmd= | grep 'queue:work rabbit-rs-work' | grep -v grep | awk '{print $1}' | head -1)
echo "  freezing child $CHILDREN (SIGSTOP)"
kill -STOP "$CHILDREN"
START=$(date +%s)
kill -TERM "$SUP" 2>/dev/null || true
wait "$SUP" 2>/dev/null || true # supervisor exits 143 (SIGTERM) — set -e must not eat the verdict
END=$(date +%s)
kill -CONT "$CHILDREN" 2>/dev/null || true
pkill -f 'queue:work rabbit-rs-work' 2>/dev/null || true
echo "  supervisor stopped in $((END-START))s (expect < 20s, not hung)"
tail -3 "$LOG"
