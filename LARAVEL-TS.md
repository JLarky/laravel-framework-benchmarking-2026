# laravel-ts

> **Not official.** laravel-ts ports Laravel Rust as directly as we can, but it exists mainly for benchmarking. It is not affiliated with, endorsed by, or supported by Laravel or the Laravel Rust authors, and an official port may replace it at any time. The laravel-ts results in this fork are ours, not Laravel's. "Laravel" is a trademark of its owner.

A TypeScript port of the slice of Laravel for Rust (MIT) that the 2026 chirper benchmark exercises. It runs on Node 24, Bun and Deno, and is benchmarked locally against this repo's `laravel-rust/` and `laravel-php/` apps with the upstream k6 workload. The port lives in its own repo, **[JLarky/laravel-ts](https://github.com/JLarky/laravel-ts)**, and is included here as the `laravel-ts/` git submodule, pinned to the exact commit that was benchmarked. AI coding agents (Codex, Claude, Cursor and OpenCode models) wrote the port, its conformance suite and the benchmark harness, cross-reviewing each other's work.

![Benchmark infographic](bench-local/infographic/laravel-ts-bench.png)

These results are preliminary. Each number comes from a single run on one shared 8-core VM behind a local nginx edge, not Laravel Cloud. Bun reached the 2,000 rps ceiling of the upstream ramp, so its real peak is higher. All five apps were CPU-bound on their one vCPU at peak. The full table is in [`bench-local/results/SUMMARY-20261202.md`](bench-local/results/SUMMARY-20261202.md).

## Round 3: porting more of the framework

Does the TS port stay fast as it does more of what Laravel Rust does per request? Round 3 ported Rust's per-request kernel (request span with its full field set, kept even at `LOG_LEVEL=warning`; request line; body wrapper), the global middleware stack as separate layers in Rust's order, and a `matchit`-style radix router. The TS framework went from about 1.8k to 3.7k lines (laravel-ts `2112f73`). Conformance is still 26/26 on all three runtimes.

![Round 3 benchmark](bench-local/infographic/laravel-ts-bench-r3.png)

| Peak rps (ramp) | Before (1.8k lines) | Round 3 (3.7k lines) | Change |
|---|---:|---:|---:|
| Rust (control) | 1421 / 1446 | 1424 | within noise |
| Bun | 1982 / 1978 (test ceiling) | 1809 | -9% |
| Deno | 1809 | 1642 | -9% |
| Node | 1156 / 1125 | 1058 | -7% |

Repeat runs of the same build vary by about ±3%. Summaries: [`SUMMARY-20261202.md`](bench-local/results/SUMMARY-20261202.md), [`SUMMARY-20261203-r3.md`](bench-local/results/SUMMARY-20261203-r3.md).

## Round 4: per-query database work

Round 4 ported what Laravel Rust's database crate does for each statement and each row on the benchmark path (laravel-ts `f3d8e36`, TS framework about 4.9k lines; 5.8k after round 5):
- a disabled-but-created `laravel::db` span
- `QueryInfo` timing and hook dispatch
- writer routing
- a pool lease with connection parking
- compile-then-bind
- an eager-load copy of the author for every chirp but the last

SQL, query counts and JSON are unchanged, and conformance is still 26/26 on all three runtimes.

![Round 4 benchmark](bench-local/infographic/laravel-ts-bench-r4.png)

| Peak rps (ramp) | Before (1.8k lines) | Round 3 (3.7k) | Round 4 (4.9k) | vs Rust now |
|---|---:|---:|---:|---:|
| Rust (control) | 1421 / 1446 | 1424 | 1424 | |
| Bun | 1982 / 1978 (test ceiling) | 1809 | 1392 | -2% |
| Deno | 1809 | 1642 | 1407 | -1% |
| Node | 1156 / 1125 | 1058 | 909 | -36% |

Across rounds 3 and 4, porting more of the framework cost the TS runtimes about 22-30% of peak throughput, and Bun and Deno ended up level with Laravel Rust. Bun's -23% in round 4 may partly come from leasing connections with `Bun.SQL.reserve()` rather than from work Rust does; that hasn't been checked yet. Summary: [`SUMMARY-20261203-r4.md`](bench-local/results/SUMMARY-20261203-r4.md).

![Throughput as the port grew](bench-local/infographic/laravel-ts-trend.png)

Coverage: about 5% of Laravel Rust by size (4.9k TS lines against about 165k), but close to 100% of what the benchmark's two GET routes run per request. Queues, mail, cache, validation, sessions, auth, most relation types and most of the query builder are not ported. They don't run on this workload in Rust either.

## Round 5: request Context, service container, extractors

Round 5 ported Laravel Rust's per-request `Context` and service container, and axum's handler extraction and `IntoResponse` pipeline:
- extensions, `WithServices`, and context clones per request
- two `ResponseBoundary` layers
- `once_for` binding lookups
- container lookups for every SQL statement

It also checked whether Bun's round-4 drop came from `Bun.SQL.reserve()`. It didn't: a shared-pool variant and the faithful pinned lease were within noise on the ramp (1309 and 1325 rps), so the pinned lease is kept. The framework is now about 5.8k lines (laravel-ts `4c20677`), and conformance is still 26/26.

| Peak rps (ramp) | Round 4 | Round 5 | vs Rust |
|---|---:|---:|---:|
| Rust (control) | 1424 | 1359 / 1424 (mean 1391) | |
| Bun | 1392 | 1325 | -5% |
| Deno | 1407 | 1290 | -7% |
| Node | 909 | 992 | -29% |

Bun and Deno lost a few more points. Node gained about 9%, probably because round 5 dropped a TS-only `AsyncLocalStorage` store; that hasn't been confirmed. The first Rust run came right after a disk cleanup and image rebuild; the repeat matched the earlier 1424. Summary: [`SUMMARY-20261203-r5.md`](bench-local/results/SUMMARY-20261203-r5.md).

## Multi-core: sharded Bun

The main benchmark gives each app 1 vCPU, like Laravel's Cloud setup, so it measures efficiency per core. Rust's tokio spreads across extra cores on its own, while a JS process uses one. laravel-ts (`fc85918`) adds an opt-in `WEB_CONCURRENCY=N` for Bun: a supervisor runs N processes with `Bun.serve({ reusePort: true })` (Linux only) and splits the 20 DB connections between them. With the default of 1, nothing changes.

![Multi-core](bench-local/infographic/laravel-ts-multicore.png)

| Cores | Bun rps | Bun RSS | Rust rps | Rust RSS |
|---|---:|---:|---:|---:|
| 1 | 1,302 | 98 MiB | 1,280 | 27 MiB |
| 2 | 2,614 | 226 MiB | 2,175 | 29 MiB |
| 4 | 4,373 | 422 MiB | 3,468 | 30 MiB |

The app was pinned to N cores, with MySQL on cores 4-5 and the load generator on 6-7. Each point is 12 seconds at 64 concurrent requests on the feed endpoint, with no errors. These are short runs, not the k6 ramp.

One Bun process is limited by its single JavaScript thread, not by the DB pool. In the profile, `JSON.stringify` takes 24% and timestamp formatting 7%: the work serde and jiff do in Rust. Bun Workers instead of processes gave 4,515 rps at 227 MiB on 4 cores. `MULTICORE=1 bench-local/run.sh <app> <profile>` runs the k6 harness with the app on 4 cores (see `bench-local/README.md`).

## Round 6: validation, cache, events

Round 6 ported three whole subsystems, test-first from Laravel Rust's own tests. The framework is now about 13.2k lines (laravel-ts `578e4df`).

- **Validation** (`@laravel-ts/framework/validation`): every built-in rule, a runtime parser for the `#[validate(...)]` derive grammar, 422 responses, the `Valid<T>` extractor, and POST/PUT/PATCH/DELETE routes. The macro crate's 18 tests pass, along with about 3,400 data-driven fixture rows. `unique`, `exists` and the session- and auth-dependent rules are parsed but not executed. See `VALIDATION_PARITY.md`.
- **Cache** (`/cache`): the repository API; memory, database, failover and custom stores; locks; GCRA rate limiting. Values are byte-compatible with `serde_json`. The crate's tests pass. Redis fails closed.
- **Events** (`/events`): typed dispatch, listeners with injection, background dispatch, fakes, and model lifecycle events with `withoutEvents`. See `EVENTS_PARITY.md`.

None of these run on the benchmark's GET path, and conformance is still 26/26. 144 framework tests pass on Node, Bun and Deno.

## Round 7: Cloudflare Workers

The same chirper app now also runs on Cloudflare Workers (workerd). `app/worker.ts` exports `fetch(request, env, ctx)` over the existing fetch handler.

- Config comes from Worker `env` bindings, and logs go to the console.
- MySQL goes through Hyperdrive with mysql2 (`disableEval`). A connection is opened on a request's first query and closed when the response is ready, and Hyperdrive does the pooling.
- The CLI and the `WEB_CONCURRENCY` supervisor stay out of the Worker bundle.

Result: conformance passes 26/26 under `wrangler dev` (workerd) against local MySQL through Hyperdrive's `localConnectionString`, and it still passes 26/26 on Node, Bun and Deno.

Not done yet: a deploy to real Cloudflare (the Hyperdrive id is a placeholder), and any performance numbers. Workers can't be pinned to the 1-vCPU benchmark setup, so no performance comparison was made.

## Round 8: sessions, queue, HTTP client

Three more Laravel Rust subsystems are ported, each with the matching Rust integration tests ported as TS tests. Together they add about 9.3k lines of framework source.

- **Cookies, sessions, CSRF** (`laravel-rust-http` `cookie/`, `session/`):
  - Laravel's encrypted cookie format.
  - The session store with file, database, cookie and memory drivers.
  - `StartSession`, and CSRF with `XSRF-TOKEN`.
  - They run only on routes in the `Routing.web` group. The API routes and the benchmark don't start a session.
  - The Redis driver is not ported.
- **Queue** (`laravel-rust-queue`):
  - Jobs, using Rust's payload format.
  - The sync and database drivers.
  - The worker: tries, backoff, timeouts, failed jobs.
  - Middleware, chains, batches, debounce, the fake, and the `queue:*` commands.
  - Redis, SQS and Cloud are not ported.
  - A JS timeout cannot cancel the running job the way a Rust abort does.
- **HTTP client** (`laravel-rust-client`):
  - Built on `fetch`, so it works on Node, Bun, Deno and Workers.
  - Retries with backoff, multipart uploads, fakes and assertions.
  - Not ported: the reqwest-specific transport and streaming read timeouts.

Verified:
- Framework tests: 224/224 on Node, Bun and Deno.
- Conformance: 26/26 on Node, Bun, Deno and workerd.
- The Workers bundle builds.

## Round 9: auth, storage, feature flags

- **Auth and authorization** (`laravel-rust-http` `auth/`):
  - Session guard: login, logout and remember-me. The session ID is regenerated on login.
  - `auth` and `guest` middleware, intended redirects.
  - Gate policies: deny by default, 403 response.
  - Signed email-verification URLs and password-reset tokens.
  - bcrypt `$2y$` via pure-JS `bcryptjs`, so it also runs on Workers. It verifies the PHP hashes Rust's tests pin.
- **Storage** (`laravel-rust-http` `storage/`):
  - Disk API and the local driver, with symlink and hardlink confinement.
  - Uploads, serving the public disk (ranges, signed URLs), and the fake.
  - All tests from `storage.rs` and `storage_http.rs`.
  - S3 and Laravel Cloud are not ported.
- **Feature flags** (`laravel-rust-feature`):
  - Scopes and rich values.
  - Memory and database stores.
  - Middleware, the fake, and `feature:purge`.
- **Fixes found while merging:**
  - On Deno, the first request's context leaked into the memoized boot. Boot now starts outside any request context.
  - Error rendering now takes the status only from framework error types. Any other thrown object is a 500, as in Rust.

Verified:
- Framework tests: 340/340 on Node, Bun and Deno.
- Conformance: 26/26 on Node, Bun, Deno and workerd.

## Round 10: mail, SMS, Slack, notifications

- **Mail** (`laravel-rust-notifications` `mail/`):
  - Mailables, messages, addresses (IDN) and recipients.
  - Log, fake, Resend, SES (raw MIME, SigV4 via `crypto.subtle`), failover and custom transports.
  - MIME with inline images and attachments (25 MiB limit), queued and background delivery with retries.
  - Not ported: the `#[derive(Mailable)]` macro, and `Authenticated` or has-many relationships as recipients.
- **Views** (`@laravel-ts/framework/view`): a small Jinja-subset engine with no `eval`, so the shipped `laravel::` mail templates render on Workers. App view files need a filesystem, so they don't render on Workers.
- **SMS** (Telnyx, log, fake) and **Slack** (Block Kit, API and webhooks, signed interactions, OAuth install).
- **Notifications**:
  - Mail, SMS, Slack and custom channels, each notification picking its channels per recipient.
  - Every message is built before anything is sent; one encrypted job per recipient and channel.
  - `Notification.fake()` for tests.
- **Fixes found in review:**
  - MIME now encodes non-ASCII display names, and escapes attachment file names so they can't inject parameters.
  - Fake assertion errors redact Slack tokens and webhook URLs, as Rust does.
  - The queue worker no longer spins on jobs that already finished.

Verified:
- Framework tests: 402/402 on Node, Bun and Deno.
- Conformance: 26/26 on Node, Bun, Deno and workerd.

## Developer loop (DX)

![DX infographic](bench-local/infographic/laravel-ts-dx.png)

`bench-local/dx/measure.sh` times the loops a developer or agent repeats while iterating. Each value is the median of 5 runs, using each stack's normal watcher and dev tooling:
- edit to updated response
- typecheck after an edit
- fresh checkout to serving

Typecheck uses TypeScript 7 (native `tsc`, 0.69s for the framework and app) against `cargo check` (0.54s for the app crate). It is the same checker for Node, Bun and Deno, so it's one bar. The first DX run used JS `tsc` 5.9 (about 3.5s) and `deno check`; [`20261203T081500Z.json`](bench-local/dx/results/20261203T081500Z.json) records both. `bench-local/dx/README.md` covers what each metric runs and what still differs between stacks. Render the image with `node bench-local/infographic/render-dx.mjs bench-local/dx/results/<timestamp>.json`.

## What it cost

Everything above was produced by agents across four subscriptions: the port, the conformance suite, the harness, four rounds of benchmarks and the DX measurements. T3 Code's usage estimate prices it at about $130 at API rates, including about $23 for GLM-5.3, which T3 leaves unpriced. Prompt caching saved an estimated $630. As a share of the monthly plans (Cursor $30, Claude $20, Codex $20, OpenCode Go $10), it used about $17.

## Layout

| Path | What |
|---|---|
| `laravel-ts/` (submodule) | The port, [JLarky/laravel-ts](https://github.com/JLarky/laravel-ts). |
| `laravel-ts/app/` | The chirper app in TypeScript. It mirrors `laravel-rust/src` and defines the API contract. |
| `laravel-ts/packages/framework/` | `@laravel-ts/framework`: router, middleware, error pages, Node/Bun/Deno adapters, MySQL query builder, models and paginator. See `HTTP_PARITY.md` and `DB_PARITY.md`. |
| `laravel-ts/conformance/` | 26 golden fixtures captured from the real Rust app, and a byte-level diff runner. |
| `bench-local/` | The Docker + k6 harness: one pinned vCPU per app, MySQL 8.4 per app, the upstream `k6/benchmark.js`. |
| `bench-local/infographic/` | Renders the summary into the PNG above. |
| `laravel-ts/PLAN.md` | The original plan and worker contract. |

## Reproduce

Requirements: Linux with 8 logical CPUs, Docker with Compose v2, Node 24 (Bun and Deno are optional, for running tests on all three runtimes), Bash and flock.

```sh
# 0. Clone with the laravel-ts submodule
git clone --recursive https://github.com/JLarky/laravel-framework-benchmarking-2026.git
cd laravel-framework-benchmarking-2026   # (or, in an existing clone: git submodule update --init)

# 1. Install the workspace
cd laravel-ts && npm ci && npm run typecheck && npm test && cd ..

# 2. Conformance: check the port against Rust's golden fixtures
docker compose -p ltsint -f laravel-ts/conformance/docker-compose.int.yml up -d --wait
#    then serve the app on each runtime and run the diff, as in laravel-ts/conformance/README.md:
#    node laravel-ts/conformance/run.ts http://127.0.0.1:<port>

# 3. Benchmark: steady (5 min at 50 rps) then ramp (20 min, 1 to 2,000 rps) for all five apps, one at a time.
#    This takes about 2.5 hours. Keep the host otherwise idle.
(cd bench-local/infographic && npm ci)
bench-local/run-all.sh
#    or a single app:   bench-local/run.sh lts-bun ramp
#    or a quick smoke:  SMOKE_DURATION=30s bench-local/run.sh lts-bun steady

# 4. Report
node bench-local/summarize.ts > bench-local/results/SUMMARY.md
node bench-local/infographic/render.mjs bench-local/results/SUMMARY.md
```

`bench-local/README.md` covers CPU placement, pinned versions and how the 10-second windows are picked.

## Fairness notes

- Every app gets 1 vCPU and 4 GiB, pinned to core 0. Its MySQL gets cores 1–4, nginx core 5, and k6 cores 6–7. The open-file limit is 65536 everywhere.
- The same nginx edge sits in front of every app. It does gzip and keeps upstream connections alive.
- `DB_MAX_CONNECTIONS=20` for Rust and the TS port. PHP runs 4 Octane workers with one connection each, matching upstream.
- The TS port uses binary-protocol prepared statements (mysql2 `execute()`, Bun.SQL tagged queries), as Rust's sqlx does.
- Each feed page runs exactly 3 queries (count, page, one batched author lookup), and each detail page 2, the same as Rust.
- PHP's `memory_limit` is raised to 3G so its ceiling is the 4 GiB container, like the other apps.
- Known gaps are listed in `HTTP_PARITY.md` and `DB_PARITY.md`: for example, forwarded headers behind a trusted proxy, and modes the benchmark doesn't use.
