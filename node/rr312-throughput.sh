#!/bin/sh
# rr312 harness — throughput A/B + empty-drain cost (#282/#319 baselines).
#   leg F: 3000 instant jobs, fixed prefetch 16      (baselines: 12.9 (0.3.6), 78.9 (0.3.7))
#   leg A: 3000 instant jobs, adaptive 16->2000, 1s buffer (baselines: 105 (0.3.6), 71.2 (0.3.7))
#   leg E: --stop-when-empty on an empty queue       (baseline: 19.6s -> 4.28s after #319)
# Run INSIDE the container: sail exec laravel.test sh node/rr312-throughput.sh
set -e

drain() { # drain <prefetch-env-json> <label>
  START=$(date +%s.%N)
  RABBIT_RS_PREFETCH="$1" php artisan rabbit-rs:work --connection=rabbit-rs-work --stop-when-empty >/tmp/rr312-drain-last.log 2>&1
  RC=$?
  END=$(date +%s.%N)
  WALL=$(php -r "printf('%.1f', $END-$START);")
  php -r '$l = $argv[1]; $w = (float) $argv[2]; printf("  %s: wall %.1fs, %.1f jobs/s, exit %d\n", $l, $w, 3000 / $w, (int) $argv[3]);' "$2" "$WALL" "$RC"
}

dispatch() {
  php artisan tinker --execute '
$q = Queue::connection("rabbit-rs-work"); $q->size("work"); // prime pool
$jobs = []; foreach (range(1, 3000) as $i) { $jobs[] = new Modules\QueueLab\Jobs\StressJob($i); }
$q->bulk($jobs, "", "work"); echo "dispatched 3000\n";
'
  # broker-side confirmation of depth (bug 10 stale size())
  for i in $(seq 1 60); do
    D=$(php -r '$d=json_decode(@file_get_contents("http://guest:guest@rabbitmq-simple:15672/api/queues/%2F/work"),true);echo (int)($d["messages_ready"]??0);')
    [ "$D" -ge 3000 ] && { echo "  broker depth=$D"; return 0; }
    sleep 0.5
  done
  echo "  WARN broker depth=$D < 3000 after 30s"
}

echo '=== leg F: fixed 16 ==='
php artisan tinker --execute 'Queue::connection("rabbit-rs-work")->clear("work");' >/dev/null 2>&1
dispatch
drain '{"mode":"fixed","value":16}' "fixed-16  "

echo '=== leg A: adaptive 16->2000 ==='
php artisan tinker --execute 'Queue::connection("rabbit-rs-work")->clear("work");' >/dev/null 2>&1
dispatch
drain '{"mode":"adaptive","initial":16,"min":16,"max":2000,"target_buffer_seconds":1}' "adaptive  "

echo '=== leg E: empty-drain cost (#319) ==='
php artisan tinker --execute 'Queue::connection("rabbit-rs-work")->clear("work");' >/dev/null 2>&1
START=$(date +%s.%N)
php artisan rabbit-rs:work --connection=rabbit-rs-work --stop-when-empty >/dev/null 2>&1
RC=$?
END=$(date +%s.%N)
php -r "printf('  empty drain: %.1fs, exit %d (baseline 19.6s pre-#319, 4.28s fixed)\n', $END-$START, $RC);"
