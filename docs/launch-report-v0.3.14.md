# Launch report — rabbit-rs-laravel v0.3.14 (2026-10-26)

Pre-launch validation of `goopil/rabbit-rs-laravel` 0.3.14 + `goopil/rabbit-rs-native` ext 0.3.14
(Dockerfile pin `^0.3.14`), covering the un-noted 0.3.13 + 0.3.14 pair. Same full battery as the
v0.3.12 campaign, scoped by a source diff of the two dists — no release notes exist for either
release (GitHub releases live only on the native repo, both noteless). Full session notes:
`docs/upstream-rabbit-rs-laravel.md` ("Session 2026-10-26 — v0.3.14").

## Verdict

**GO** — every functional contract re-verified green on the 0.3.14 dist: bulk bounds + partial
success, K8s probes, worker errors, pop(null), cut-recovery with a zero-ERROR window, safety
matrix, sentinel failover, clean drain. Composer audit is **clean (0 advisories, down from 3)**.
Two watch items, neither a launch blocker:

1. **Worker RSS is no longer flat under sustained load** — linear growth then a hard plateau
   (details below). Bounded and modest in absolute terms, but it deviates from the v0.3.12
   behavior and is unexplained by the code delta; worth an upstream follow-up.
2. **Throughput on the shared lab VM is noise-dominated** (±25 % run-to-run, both drain legs moved
   in opposite directions between runs) — no reliable perf signal in either direction.

## What actually changed (delta review)

Laravel package — 6 files in the whole dist diff:

| File | Change |
|---|---|
| `composer.json` | `php: ^8.4` → **`^8.2`** (PHP 8.2/8.3 platform widening); suggest entry → `^0.3.14` |
| `src/RabbitMqServiceProvider.php` | `EXTENSION_CONSTRAINT` `^0.3.12` → `^0.3.14` (lockstep) |
| `src/Support/ExtensionConstraint.php` | docblock only |
| README + 2 docs | PHP 8.2–8.5 requirements; FrankenPHP: from 0.3.14 `pie install` works directly on Linux ZTS; `octane:reload` documented broken with ext-php-rs 0.16 (answers 500, never recycles workers) — use `octane:restart` or the admin worker-restart endpoint |

Native ext — 24 commits (v0.3.12…v0.3.14): the **only runtime code change is
`fix(php-ext): Gate the MSHUTDOWN registry close under !PHP_ZTS`** (inert for NTS workers). The
rest ships Linux ZTS binaries + PHP 8.2/8.3 install-path validation, migration guides
(php-amqplib, laravel-queue-rabbitmq), Octane/FrankenPHP certification tests, and an ext-php-rs
0.15-vs-0.16 throughput/memory A/B bench. **Zero queue-path code on either side** — the full
battery re-run is the right validation; no delta-targeted probes were needed beyond it.

Composer lock (fresh-adopter lock, refreshed from the 0.3.7-era committed lock): 43 updates + 1 new
polyfill — laravel/framework 13.31→13.38, brick/math 0.18→1.0 (major), nette/schema 1.3→1.4,
laravel/serializable-closure 2.0.16→2.1.0, guzzle 8.2→8.3.1, symfony/* →8.1.9, +symfony/polyfill-time.

## Validation summary

| Area | Result |
|---|---|
| Phase 0 | first build failed transiently in pie (GitHub API), retry green; doctor **0 failures** (lockstep, DLQ canary, cut.dead wiring); suite **93 tests, 89 pass, 0 fail, 4 skip** (233 s); 7 native-surface pins green |
| bulk() | 256-msg / 1 MiB bounds enforced with chunking; **partial success preserved** (fat-only lands 0) |
| K8s probes | alive/ready/startup → 0; staleness detected under SIGSTOP and recovered; prestop drains; accounting green |
| Worker errors | typed errors on unknown `--queue`/`pop(unknown)`; `--min-workers=0` floor; fleet stop with SIGSTOPped child **15 s < 20 s** |
| pop(null) | contract unchanged: multi-subscription silently resolves to the connection default queue |
| Cut-recovery (#248/#303/#308/#309) | 215 jobs, cut 12 s mid-drain: **215 → 0, cut-dead 0, supervisor exit 0, 0 ERROR in the run window** (the script's cumulative log grep printed 225068 — full-history grep over a binary-detected log; window-scoped count is 0) |
| Safety modes | unroutable surfaces in safe mode on the next op; deferred teardown → bucket in all modes; clear-race reads LOST (known 10.3 family) |
| Sentinel failover | **0 errors** across the failover window; error-free ops after restart; valkey stack restarted, cache write ok |
| Soak 45 min | queue drained; supervisor flat 86.0 MB; **child RSS 88.6 → 123.4 MB linear (~16 KB/s × ~37 min) then plateau (8 min)** — slope reproduces at 90 s scale (+2.1 MB in a 1-min probe) |

## Performance vs baselines (3000-job A/B)

| Leg | 0.3.7 | 0.3.12 | 0.3.14 run 1 | 0.3.14 run 2 |
|---|---|---|---|---|
| fixed-16 | 78.9 jobs/s | 70.6 | 66.2 | 48.5 |
| adaptive 16→2000 | 71.2 jobs/s | 78.1 | 58.3 | 72.5 |
| empty-drain cost (#319) | 4.28 s | 4.0 s | 4.5 s | 4.2 s |

Caveat, stronger than last session: the two 0.3.14 runs moved in **opposite directions on both
drain legs** — shared-VM run-to-run variance (±25 %) dominates any real effect. Only the
empty-drain is stable (4.0–4.5 s, #319 holds). Do not quote any drain number as a regression or an
improvement; single-run comparisons at this precision are noise. (Run 1 also chained seconds after
the soak teardown; the cold re-run moved the numbers the other way.)

## Composer audit (locked) — clean

`composer audit --locked`: **no advisories found**. The transitive refresh cleared all three from
the v0.3.12 report: league/commonmark 2.10.4 (PKSA-m4t9-vsgq-8khn high, PKSA-m2dq-1fhr-29b1
medium) and symfony/http-foundation 8.1.9 (CVE-2026-108082).

## Known limitations / notes

- **RSS shape change (watch item #1)**: at 200 jobs/10 s sustained, the worker child's RSS grew
  linearly (~+16 KB/s) for ~37 min then plateaued at 123.4 MB for the rest of the hour; supervisor
  flat at 86.0 MB; drain clean at the end. Neither repo's delta explains it (package: no queue-path
  change; ext: one ZTS shutdown gate). Bounded — but the v0.3.12 "RSS flat" contract is deviated.
  Suggested upstream follow-up: rerun their own ext-php-rs 0.15/0.16 memory A/B harness on the
  0.3.12 vs 0.3.14 binaries and across the framework 13.38 refresh.
- **Skip-count noise, not a regression**: 4 skips vs 5 on 0.3.12; the bug-10.1 `size()` guard alone
  flips skip/pass/skip across three filtered re-runs (quorum stats lag ~1–2 s, a documented gotcha
  the guard tolerates by design).
- `composer archive goopil/rabbit-rs-laravel v0.3.12` does not resolve on packagist (v0.3.14 does);
  the dist diff used GitHub tags.
- pop(null) on a multi-subscription connection still resolves silently to the default queue —
  unchanged, still undocumented upstream.
- clover-integration.xml remains committed in the tags (report-only per campaign scope).
- Probe statefile litter (`storage/framework/rabbit-rs/probes/{pid}.json`) and the sentinel
  READONLY side-effect (restart the valkey+sentinel stack after a failover test) still apply.
- Container clock is UTC vs host CET — mixed host/container logs differ by exactly 1 h.
- Environment: colima VM ≥4 CPU / ≥12 GiB, shared with the monorepo lab — this session the
  interference showed up as throughput variance.
- Parked from a previous session: prefetch-null log mystery (unreproduced; watch it).

## Reproduce

```bash
# suite + pins
vendor/bin/sail artisan test --compact
# phase 1 (Horizon stopped at supervisor level first)
vendor/bin/sail exec laravel.test sh node/rr312-bulk-chunking.sh
vendor/bin/sail exec laravel.test sh node/rr312-probes.sh
vendor/bin/sail exec laravel.test sh node/rr312-worker-errors.sh
# phase 2
sh node/rr312-cut-recovery.sh                                   # host (toxiproxy + docker)
vendor/bin/sail exec laravel.test sh node/safety-matrix.sh
vendor/bin/sail exec laravel.test sh node/safety-unroutable.sh
sh node/sentinel-roast-failover.sh                              # host (docker kills)
docker restart $(docker ps --format '{{.Names}}' | grep -iE 'valkey|sentinel')  # restore topology
vendor/bin/sail exec laravel.test sh -c 'SOAK_MINUTES=45 sh node/rr312-soak.sh'
# phase 3 (run COLD, not right after the soak — see variance caveat)
vendor/bin/sail exec laravel.test sh node/rr312-throughput.sh
```
