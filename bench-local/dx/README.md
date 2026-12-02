# Developer-experience measurements

This harness measures the feedback loops a developer or coding agent experiences while changing the chirps index handler. It uses every host core available to the native toolchain; unlike the throughput benchmark, it does not pin CPUs. Rust inner-loop builds are debug builds, never release builds.

## Run

From the repository root:

```sh
bench-local/dx/measure.sh
RUNS=5 TARGETS="laravel-rust lts-bun" bench-local/dx/measure.sh
```

`RUNS` defaults to 5. `TARGETS` defaults to all five targets: `laravel-rust`, `laravel-php`, `lts-node`, `lts-bun`, and `lts-deno`.

The script prints a Markdown table of medians and writes raw samples plus medians to `bench-local/dx/results/<UTC timestamp>.json`. Results are ignored by Git.

The run owns one MySQL 8.4 container on host port 33081 and gives every target a separate database. Native dev servers use ports 18061–18065. The script runs each target's migrations once before measuring it. On exit—including an error or interrupt—it restores all three handler files, stops servers and MySQL, and removes temporary copies and caches. If `laravel-rust/target` or `laravel-ts/node_modules` existed before the run, that pre-existing developer cache is retained.

Docker is always invoked as `sudo -n docker`.

## Metrics

Every reported value is the median of `RUNS` samples.

### `edit_to_response_ms`

The timer starts immediately after an atomic write adds `x-dx: <nonce>` to the chirps index response. The harness polls `/api/v1/chirps` every 20 ms until that exact nonce appears, with a 600-second timeout. It restores the source and waits for the old nonce to disappear before the next sample.

| Target | Dev loop |
|---|---|
| `laravel-rust` | `cargo watch -x run` when `cargo-watch` is installed. Otherwise a file watcher runs `cargo build --locked`, stops the old binary, and starts the new debug binary. The validation host used the fallback because `cargo-watch` was not installed. The timed interval includes the rebuild and restart. |
| `laravel-php` | `php artisan octane:frankenphp`, followed after each edit by `php artisan octane:reload`. Octane advertises `--watch`, but this app/image has no Node or Chokidar dependency, so its watcher cannot run. The explicit reload is inside the timed interval. |
| `lts-node` | `node --watch app/main.ts serve` |
| `lts-bun` | `bun --hot app/main.ts serve` |
| `lts-deno` | `deno run --watch -A app/main.ts serve` |

### `typecheck_ms`

The edited file remains in place for one untimed warm-up and all timed samples.

| Target | Command |
|---|---|
| `laravel-rust` | `cargo check --locked` |
| `laravel-php` | `php -l app/Http/Controllers/ChirpController.php` |
| `lts-node` | `npx tsc --noEmit -p laravel-ts` |
| `lts-bun` | `bun x tsc --noEmit -p laravel-ts` |
| `lts-deno` | `cd laravel-ts && deno check app/main.ts` |

PHPStan is not configured in `laravel-php`, so the JSON records `phpstan_ms: null` with a note. Bun has no native type checker; its result is TypeScript invoked through `bun x`.

Deno must run with `laravel-ts` as its working directory so Deno 2 recognizes the package.json workspace dependency. This checks the same `laravel-ts/app/main.ts` entry point named by the benchmark command.

### `fresh_setup_ms`

Each sample starts after extracting a clean app copy and creating empty cache directories. It ends when `/up` responds successfully:

| Target | Setup and start |
|---|---|
| `laravel-rust` | Empty `CARGO_HOME` and `CARGO_TARGET_DIR`; `cargo build --locked`; start the debug binary |
| `laravel-php` | Empty `COMPOSER_CACHE_DIR`; `composer install --prefer-dist --no-interaction`; start Octane on FrankenPHP |
| `lts-node` | `npm ci --cache <empty>`; start with Node |
| `lts-bun` | Empty `BUN_INSTALL_CACHE_DIR`; `bun install`; start with Bun |
| `lts-deno` | Empty `DENO_DIR`; `deno cache --node-modules-dir=auto app/main.ts`; start with Deno |

Fresh setup intentionally includes package-registry download time. Results therefore depend on network latency and registry availability as well as local CPU and storage.

## PHP container fallback

When host PHP and Composer are unavailable, the script builds the repository's pinned `dunglas/frankenphp:1-php8.5` benchmark image and runs PHP commands there. The chirps controller directory is bind-mounted, so the temporary edit is still made and restored on the host. PHP edit/typecheck measurements then include the container command or exec overhead; the JSON records that caveat.

## Interpreting results

Run on an otherwise idle host for reportable numbers. The harness deliberately does not compensate for other host activity, warm OS filesystem caches, registry variance, or network contention. The raw sample arrays in JSON make outliers visible.
