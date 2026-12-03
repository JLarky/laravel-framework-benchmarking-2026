# Local Chirper benchmark

Run from the repository root on an eight-logical-CPU Linux Docker host with Compose v2, Bash and flock.

```sh
SMOKE_DURATION=30s bench-local/run.sh laravel-rust steady
SMOKE_DURATION=30s bench-local/run.sh laravel-php steady
node bench-local/summarize.ts
```

Omit SMOKE_DURATION for the upstream 5-minute steady hold at 50 RPS or the 20-minute ramp from 1 to 2,000 RPS. The wrapper imports the upstream operations, setup, arrival rates, VU limits and stages. A smoke override changes only the stage duration. The optional Compose profile `ts` contains lts-node, lts-bun and lts-deno and their databases. The wrapper activates it when selecting services. These builds expect the integrated laravel-ts npm workspace and lockfile.

The script serializes runs, builds the selected app, runs its seed-bearing migrations, waits for HTTP readiness and verifies both table counts before starting k6. It stops the selected stack on exit. Each MySQL service retains its own data between runs. No host ports are required. Results include the k6 text summary and compressed newline-delimited JSON samples under `results/<app>/<UTC timestamp>/`. A completion marker excludes interrupted runs from reports.

Use Node 24, Bun or `deno run --allow-read bench-local/summarize.ts` for the report. RPS and interpolated latencies use the earliest best full 10-second window by successful request count. Ramp windows must have zero HTTP errors. The 10-second windows are anchored at the earliest k6 sample timestamp (millisecond precision). The `start` file is the wrapper's launch time and is only a fallback when a run has no sample timestamps, so older results still load. HTTP error percentage, drops and failed response checks cover the whole run, with drops and checks also shown for the selected window. HTTP and check metrics use phase=load. Smoke results validate the harness and should be reported separately from full runs.

## Placement and versions

The ltsbench project places each app on CPU 0 with a 1 CPU quota and a 4 GiB memory limit. Its dedicated MySQL 8.4 container uses CPUs 1–4 and up to 4 GiB. Nginx uses CPU 5 and k6 uses CPUs 6–7 with a 2 CPU quota and 8 GiB of memory. Run one workload at a time. CPU affinity does not reserve cores against host processes or other containers. Shared caches, storage and memory bandwidth can all produce noisy-neighbour effects on this VM.

`MULTICORE=1` merges `compose.multicore.yaml` and leaves that 1-vCPU placement untouched when the variable is unset. On the same eight CPUs the app (any runtime) gets a quota of 4 pinned to CPUs 0–3, MySQL moves to CPUs 4–5, nginx to CPU 6, and k6 to CPU 7 with a 1 CPU quota so the quota fits the set. `lts-bun` also sets `WEB_CONCURRENCY=4`, so Bun spawns four `reusePort` processes that share the 20-connection pool (5 each). The other runtimes stay one process; Rust's tokio uses the four cores on its own. k6 has only one core in this layout, which is enough for the 50 RPS steady smoke and is not the multi-core app measurement itself.

```sh
MULTICORE=1 SMOKE_DURATION=30s bench-local/run.sh laravel-rust steady
MULTICORE=1 SMOKE_DURATION=30s bench-local/run.sh lts-bun steady
```

Cloud uses separate app, generator and managed database resources, plus an HTTPS edge. Locally, k6 uses bridge-network HTTP through Nginx 1.28.0, which gzips JSON responses and preserves the Host header for pagination. The local path has different network latency, TLS cost and database/storage behavior. Compare workloads on the same placement and host conditions.

The manifests pin k6 2.3.0, MySQL 8.4, Nginx, Rust 1.99.1 and the PHP 8.5 FrankenPHP and Composer images by digest. Cargo and Composer use upstream lockfiles. Rust uses a release build and a 20-connection pool. PHP uses Laravel 13 and Octane with four workers and cached routes/configuration. TS runtime tags are Node 24.23.0, Bun 1.4.5 and Deno 2.9.8, with DB_MAX_CONNECTIONS=20.
