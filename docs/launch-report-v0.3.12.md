# Launch report — rabbit-rs-laravel v0.3.12 (2026-10-25)

Pre-launch validation campaign in this playground: full suite + native-surface pins, phase-1
contract probes, phase-2 stability (cut-recovery, safety, sentinel failover, 45-min soak),
phase-3 throughput A/B. Package `goopil/rabbit-rs-laravel` 0.3.12 + `goopil/rabbit-rs-native`
ext 0.3.12 (Dockerfile pin `^0.3.12`), doctor lockstep green. Full session notes:
`docs/upstream-rabbit-rs-laravel.md` ("Session 2026-10-25 — v0.3.12").

## Verdict

**GO for launch** — zero regressions found on any 0.3.7-era contract; every probe re-verified
green on the 0.3.12 dist. Remaining items are documented behaviors (not launch blockers) plus
two advisory families in transitive dependencies.

## Validation summary

| Area | Result |
|---|---|
| Suite baseline (healthy VM) | **93 tests, 88 pass, 0 fail, 5 skip** (241 s) |
| New native-surface pins | **7/7 green** (`tests/Feature/RabbitRsNativeSurfaceTest.php`) |
| bulk() chunking | 256-msg / 1 MiB bounds enforced; split OK; **partial success preserved** (fat chunk fails, earlier chunks land); fat-only → nothing lands |
| K8s probes | alive/ready/startup → 0; staleness detected under SIGSTOP, recovers; prestop drains, no restart-budget fight; accounting 10/10 |
| Worker errors | unknown `--queue` typed error; `pop(unknown)` actionable message; `--min-workers=0` floor; fleet stop with SIGSTOPped child **15 s < 20 s** |
| pop(null) | multi-subscription: **no throw, silently resolves to the connection default queue** (pinned); single-subscription no-throw confirmed |
| Cut-recovery (#248/#303/#308/#309) | 215 jobs, cut 12 s mid-drain: 215 → 0 after heal, **zero terminal leak**, supervisor exit 0, **0 production.ERROR in the run window** |
| Safety modes | unroutable publish **surfaces in safe mode on the next op** (`QueueException … AMQP 312`), silent in unsafe/blind; deferred teardown → bucket in all modes; clear-race reads LOST in all modes (known 10.3 family) |
| Sentinel failover under load | master killed t+12, restarted t+40: **1450 ops, 0 exceptions**, re-discovery transparent |
| Soak 45 min | ~54k jobs, 1 fixed worker: **RSS flat** (child 88.1 → 88.6 MB, +0.6%; supervisor constant 86.0 MB; 90 samples), queue drained at end |

## Performance vs baselines (3000-job A/B)

| Leg | 0.3.6 | 0.3.7 | **0.3.12** |
|---|---|---|---|
| fixed-16 | 12.9 jobs/s | 78.9 jobs/s | **70.6 jobs/s** (42.5 s) |
| adaptive 16→2000 | 105 jobs/s | 71.2 jobs/s | **78.1 jobs/s** (38.4 s) |
| empty-drain cost (#319) | 19.6 s | 4.28 s | **4.0 s** |

All three in the 0.3.7 band. Caveat: the 0.3.6 numbers were taken on a different (partly
starved) VM/session mix; treat them as historical context, not same-hardware comparisons.

## Composer audit (locked) — 3 advisories, all transitive

| Package (installed) | Severity | Advisory | Title |
|---|---|---|---|
| league/commonmark 2.10.1 | **high** | PKSA-m4t9-vsgq-8khn / GHSA-3q6v-r5mr-hxv8 | Quadratic-time DoS in the GFM Table extension block-start scan (fixed > 2.10.1) |
| league/commonmark 2.10.1 | medium | PKSA-m2dq-1fhr-29b1 | DisallowedRawHtml bypassed when a disallowed tag name ends with a specific character |
| symfony/http-foundation v8.1.6 | (n/a) | PKSA-xmwy-rmx5-m7h4 / CVE-2026-108082 | ReDoS in `HeaderUtils::split()` via the Cache-Control request header (fixed in 8.1.7) |

`composer update league/commonmark symfony/http-foundation` clears all three once upstream
releases are available; neither touches the queue path (commonmark renders markdown,
http-foundation handles HTTP headers) — severity for a queue-worker deployment is low, for
web-facing deployments medium.

## Known limitations / notes

- **`pop(null)` on a multi-subscription connection resolves silently to the default queue** —
  no actionable error on the ambiguous case. Documented contract as pinned this session.
- **Clear-race (bug 10.3 family)**: a `clear()` racing a publish can read LOST in all safety
  modes; known and unchanged since the remediation wave.
- **clover-integration.xml is committed in the 0.3.11/0.3.12 tags** (CI coverage artifact,
  report-only per campaign scope).
- **Probe statefile litter**: dead workers leave `storage/framework/rabbit-rs/probes/{pid}.json`
  files behind; their pids are kill-traps for scripts that glob the directory (the K8s probes
  themselves only read fresh files, by design).
- **Environment**: the colima VM must run ≥4 CPU / ≥12 GiB (`~/.zprofile` `docker-start`
  alias) — the earlier 2 CPU / 2 GiB default caused MySQL OOM-kills (exit 137) and
  load-flaky tests. Shared with the monorepo lab: expect container interference.
- **Sentinel lab side-effect**: after a failover test, the old master rejoins as a replica and
  cache writes against the `valkey-master` hostname fail with READONLY until the stack is
  restarted (restart of all valkey+sentinel containers restores the original topology).
- Parked from a previous session: prefetch-null log mystery (unreproduced; watch it).

## Reproduce

```bash
# suite + pins
vendor/bin/sail artisan test --compact
# phase 1 (in container; Horizon stopped at supervisor level first)
vendor/bin/sail exec laravel.test sh node/rr312-bulk-chunking.sh
vendor/bin/sail exec laravel.test sh node/rr312-probes.sh
vendor/bin/sail exec laravel.test sh node/rr312-worker-errors.sh
# phase 2
sh node/rr312-cut-recovery.sh                                   # host (toxiproxy + docker)
vendor/bin/sail exec laravel.test sh node/safety-matrix.sh
vendor/bin/sail exec laravel.test sh node/safety-unroutable.sh
sh node/sentinel-roast-failover.sh                              # host (docker kills)
vendor/bin/sail exec laravel.test sh -c 'SOAK_MINUTES=45 sh node/rr312-soak.sh'
# phase 3
vendor/bin/sail exec laravel.test sh node/rr312-throughput.sh
```
