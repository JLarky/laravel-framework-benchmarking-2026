# Developer-experience measurements

This harness measures the feedback loops a developer or coding agent experiences while changing the chirps index handler. It uses every host core available to the native toolchain; unlike the throughput benchmark, it does not pin CPUs. Rust inner-loop builds are debug builds, never release builds.

## Run

From the repository root:

```sh
bench-local/dx/measure.sh
RUNS=5 TARGETS="laravel-rust lts-bun" bench-local/dx/measure.sh
```

`RUNS` defaults to 5. `TARGETS` defaults to all five targets: `laravel-rust`, `laravel-php`, `lts-node`, `lts-bun`, and `lts-deno`.

The script puts `~/.local/share/mise/shims` and `~/.cargo/bin` on `PATH`. Docker is always `sudo -n docker`.

The script prints a Markdown table of medians and writes raw samples plus medians to `bench-local/dx/results/<UTC timestamp>.json`. Results are ignored by Git.

The run owns one MySQL 8.4 container on host port 33081 and gives every target a separate database. Native dev servers use ports 18061–18065. PHP's Octane admin port is 19062, so it does not collide with another Octane on 2019. The script runs each target's migrations once before measuring it.

Sample *k* (1-based) measures the selected targets in the configured order rotated left by *k − 1*. Run 1 uses the configured order; run 2 starts with the second target. The JSON field `sample_orders` records the order used for every metric.

On exit, including an error or interrupt, the script restores every edited handler, kills every watcher and dev server it started, removes its containers and the temporary PHP image, and deletes temporary copies. If `laravel-rust/target` or `laravel-ts/node_modules` existed before the run, that pre-existing developer cache is kept.

## The edit

Each sample changes one string in the chirps index handler, then reverts it. The handlers do not contain a response literal. Rust's `Json::with_header` returns `Response`, which would change `index`'s signature away from `laravel::Result<Json<Paginator<Chirp>>>`. PHP's `response()->json(...)->header(...)` would change `LengthAwarePaginator` to `JsonResponse`. Those type changes are not equivalent to a string edit, so the harness does not use them.

The edit sets the paginator `path` that every index response already serializes in its JSON body. The query, the control flow, and every function signature stay the same. `<nonce>` is `x-dx-<target>-<run>-<pid>` (the untimed PHP probe uses `x-dx-preflight-<pid>`).

Rust, `laravel-rust/src/http/handlers/chirps.rs`:

```diff
-    Ok(Json(chirps))
+    Ok(Json(chirps.with_path("<nonce>")))
```

PHP, `laravel-php/app/Http/Controllers/ChirpController.php`:

```diff
-        return Chirp::with('author')->orderByDesc('id')->paginate(50);
+        return Chirp::with('author')->orderByDesc('id')->paginate(50)->withPath('<nonce>');
```

TypeScript, `laravel-ts/app/http/handlers/chirps.ts` (Node, Bun, and Deno share this file):

```diff
-  return json(chirps);
+  return json({ ...chirps.toJSON(), path: "<nonce>" });
```

`edit.py` writes the file with `os.replace`, so watchers see one complete file. Each sample restores that file in a `finally` path, and the process-exit trap restores it again if the sample is interrupted. The timer starts at the replace and stops when the nonce appears in the `/api/v1/chirps` body. Restoring the file, and waiting until the nonce is gone, is outside the timer.

Node, Bun, and Deno cannot watch one shared tree at the same time, because one save would wake all three. Each runtime gets an isolated copy of `laravel-ts` under the run's temp directory, with `node_modules` symlinked to the install used for typechecking. The copy is deleted on exit. Typecheck edits the real workspace file, not a copy.

## Metrics

Every reported value is the median of `RUNS` samples.

### `edit_to_response_ms`

The dev server is already serving `/up` before the timer starts. The timer includes watcher detection, rebuild or reload, and the following request.

| Target | Dev loop | Watcher recorded in JSON |
|---|---|---|
| `laravel-rust` | `cargo watch -x run` when `cargo-watch` is on `PATH` or after `cargo install cargo-watch`. Install and the first build happen before the timer. cargo-watch's default debounce is 0.5s and is part of the measurement. It uses its own process group so it can replace the running binary; the harness kills that group on exit. If install fails, a host loop hashes the handler every 0.02s, runs `cargo build --locked`, and restarts the debug binary. | `cargo-watch` or `poll-sha256-20ms` |
| `laravel-php` | `php artisan octane:frankenphp --workers=4 --watch` in the FrankenPHP image. FrankenPHP's `--watch` is Caddy's native worker watcher. Octane's Node/Chokidar watcher is only used by Swoole and RoadRunner, so this image does not install Node. The controller tree is bind-mounted and the nonce has to show up before this watcher is accepted. If it does not, the harness uses the same 0.02s `sha256sum` loop as the Rust fallback and that loop runs `php artisan octane:reload`. | `frankenphp-watch` or `poll-sha256-20ms` |
| `lts-node` | `node --watch app/main.ts serve` | `node --watch` |
| `lts-bun` | `bun --hot app/main.ts serve` | `bun --hot` |
| `lts-deno` | `deno run --watch -A app/main.ts serve` | `deno --watch` |

The image's opcache has `validate_timestamps=On` and `revalidate_freq=2`. A FrankenPHP worker restart loads the new file in a new process. The harness does not tighten opcache.

### `typecheck_ms`

Each target is warmed once, untimed: apply the edit, run the check, revert. Every timed sample then applies its own edit, runs the check, and reverts. Repeating the check against an already-edited file is not used, because that measures a no-op incremental check.

| Target | Command | Scope |
|---|---|---|
| `laravel-rust` | `cargo check --locked` | Rechecks the app crate against dependencies already checked by the warm-up (and by the dev-loop build, when that ran). It does not produce a binary and does not recompile unchanged dependencies. |
| `laravel-php` | `php -l app/Http/Controllers/ChirpController.php` | Syntax lint only (no type checker configured). It parses that one controller and does not load Laravel. The PHP runtime stays in a container started before the timer; each sample is `docker exec`, so container creation is not included. A short `docker exec` hop remains. |
| `lts-node` | `<laravel-ts>/node_modules/.bin/tsc --noEmit -p laravel-ts` | The workspace TypeScript. The root `tsconfig.json` includes `packages/framework/src` and the app's `models`, `http`, and `routes`. It typechecks the framework and the app and emits nothing. |
| `lts-bun` | `bun x --bun tsc --noEmit -p laravel-ts` | Same project and the same local TypeScript as Node. The harness checks that this prints the workspace `typescript` version and does not download a compiler. Bun has no native type checker. |
| `lts-deno` | `deno check app/main.ts` | Working directory is `laravel-ts`, which Deno 2 needs in order to see the package.json workspace. It checks `app/main.ts` and the app and framework modules that entrypoint imports. |

PHP's JSON object includes `typecheck_kind: "syntax-lint"` and `typecheck_label: "syntax lint only (no type checker configured)"`. The other targets use `typecheck_kind: "typecheck"`. The printed table repeats the PHP label under the numbers so a chart can treat that bar differently.

### `fresh_setup_ms`

`fresh_setup_ms` is **dependency install + build + first `/up`**.

Toolchains and container images are prepared before any timed sample and are excluded: the Rust, Node, Bun, and Deno toolchains already on the host; the PHP runtime image (FrankenPHP, PHP, and Composer); and the MySQL 8.4 image. MySQL is already running. Pulling or building those images is not part of the sample.

Each sample starts from `git archive` (no `vendor/`, `node_modules/`, or `target/`) and from empty package and build caches:

| Target | Empty caches | Install and build, then `/up` |
|---|---|---|
| `laravel-rust` | Fresh `CARGO_HOME` and `CARGO_TARGET_DIR` | `cargo build --locked`, then the debug binary |
| `laravel-php` | Fresh `COMPOSER_HOME` and `COMPOSER_CACHE_DIR`, `composer install --no-cache`, and an empty mount over the image's `/root/.cache/composer` (the cache the image build leaves behind). The clean app is mounted on `/app`, which hides `vendor/` baked into the image. | `composer install --prefer-dist --no-interaction --no-cache`, then Octane on FrankenPHP until `/up` |
| `lts-node` | `npm ci --cache <empty directory>` | `npm ci`, then `node app/main.ts serve` |
| `lts-bun` | `BUN_INSTALL_CACHE_DIR` and `bun install --cache-dir` both point at an empty directory | `bun install`, then `bun app/main.ts serve` |
| `lts-deno` | Fresh `DENO_DIR` | `deno cache --node-modules-dir=auto app/main.ts`, then `deno run` until `/up` |

`HOME` is left alone. The Node, Bun, and Deno binaries are mise shims, and a temporary `HOME` makes mise reinstall the toolchain inside the timer.

Network download time is part of the metric. An idle host with a quiet network is required for numbers worth publishing.

## PHP runtime

PHP always runs in the repository's FrankenPHP image (`bench-local/php.Dockerfile`, `dunglas/frankenphp:1-php8.5`), including when the host has PHP. The image build is outside every timer. `edit_to_response_ms` includes FrankenPHP's watcher and worker restart. `typecheck_ms` includes `docker exec` but not container creation. `fresh_setup_ms` includes `composer install` and the first Octane boot, not the image build.

## Interpreting results

Run on an otherwise idle host for reportable numbers. The harness does not compensate for other host activity, warm OS filesystem caches, registry variance, or network contention. The raw sample arrays and `sample_orders` in the JSON make outliers and position visible.

These differences are properties of the tools, and the JSON names them:

- cargo-watch waits 0.5s after a change before it rebuilds. The other watchers are event-driven. That debounce is the Rust tool's default, not an extra sleep added by the harness.
- PHP's timed "typecheck" is a syntax lint of one file, not a typecheck of the framework and the app.
- `cargo check` rechecks one app crate. `tsc` typechecks the framework and the app. `deno check` follows the entrypoint graph. `php -l` parses one file.
- PHP's lint and dev server pay a container hop. The other four targets run their toolchains on the host.
- `fresh_setup_ms` includes registry downloads and excludes toolchains and the pre-pulled MySQL and PHP images.
