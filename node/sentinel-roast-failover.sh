#!/bin/sh
# Sentinel roast A: failover UNDER LOAD — run on the HOST (docker is needed
# for the kill/restart; the writer rides sail exec into the container).
# Writer loop (10 writes/s + 10 reads/s through the sentinel driver) for 90s;
# the master is shut down at t+12 and the container restarted at t+40.
# Output: container /tmp/sentinel-roast.jsonl (one line per op) + events on
# stdout + a verdict block (op counts, error window).
cd "$(dirname "$0")/.." || exit 1

vendor/bin/sail exec laravel.test php artisan tinker --execute '
$fh = fopen("/tmp/sentinel-roast.jsonl", "w");
$t0 = microtime(true);
while (microtime(true) - $t0 < 90) {
    $t = microtime(true) - $t0;
    $s = microtime(true);
    try {
        Cache::store("redis")->increment("roast-a");
        $ms = (microtime(true) - $s) * 1000;
        fwrite($fh, json_encode(["t" => round($t, 2), "op" => "w", "ms" => round($ms, 1)]) . "\n");
    } catch (Throwable $e) {
        $ms = (microtime(true) - $s) * 1000;
        fwrite($fh, json_encode(["t" => round($t, 2), "op" => "e", "ms" => round($ms, 1), "err" => substr($e->getMessage(), 0, 90)]) . "\n");
    }
    $s = microtime(true);
    try {
        Cache::store("redis")->get("roast-a");
        $ms = (microtime(true) - $s) * 1000;
        fwrite($fh, json_encode(["t" => round(microtime(true) - $t0, 2), "op" => "r", "ms" => round($ms, 1)]) . "\n");
    } catch (Throwable $e) {
        $ms = (microtime(true) - $s) * 1000;
        fwrite($fh, json_encode(["t" => round(microtime(true) - $t0, 2), "op" => "e", "ms" => round($ms, 1), "err" => substr($e->getMessage(), 0, 90)]) . "\n");
    }
    usleep(100000);
}
fclose($fh);
echo "writer done\n";
' &
WRITER=$!

sleep 12
echo "t+12: shutting down valkey-master"
docker exec rabbit-rs-playground-valkey-master-1 valkey-cli shutdown nosave 2>&1 | head -2
echo "t+12: master down (sentinel must promote a replica)"
sleep 28
echo "t+40: restarting old master container"
docker start rabbit-rs-playground-valkey-master-1
wait $WRITER

echo '=== verdict ==='
vendor/bin/sail exec laravel.test sh -c '
echo "total ops: $(wc -l < /tmp/sentinel-roast.jsonl)"
echo "errors: $(grep -c "\"op\":\"e\"" /tmp/sentinel-roast.jsonl || true)"
echo "--- first 3 errors (error window = failover downtime) ---"
grep "\"op\":\"e\"" /tmp/sentinel-roast.jsonl | head -3
echo "--- last 3 ops (must be error-free writes/reads after the restart) ---"
tail -3 /tmp/sentinel-roast.jsonl
'
