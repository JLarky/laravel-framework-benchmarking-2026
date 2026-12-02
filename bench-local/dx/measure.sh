#!/usr/bin/env bash
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
DX_DIR="$ROOT/bench-local/dx"
RUST_DIR="$ROOT/laravel-rust"
PHP_DIR="$ROOT/laravel-php"
TS_DIR="$ROOT/laravel-ts"
RUST_HANDLER="$RUST_DIR/src/http/handlers/chirps.rs"
PHP_HANDLER="$PHP_DIR/app/Http/Controllers/ChirpController.php"
TS_HANDLER="$TS_DIR/app/http/handlers/chirps.ts"
RUNS=${RUNS:-5}
TARGETS=${TARGETS:-"laravel-rust laravel-php lts-node lts-bun lts-deno"}
MYSQL_PORT=33081
MYSQL_CONTAINER="ltsdx-mysql-$$"
PHP_IMAGE="ltsdx-php-$$"
RUN_TMP=$(mktemp -d "${TMPDIR:-/tmp}/ltsdx.XXXXXX")
RAW_FILE="$RUN_TMP/samples.tsv"
ACTIVE_PID=
ACTIVE_CONTAINER=
PHP_IMAGE_BUILT=0
MYSQL_STARTED=0
RUST_TARGET_EXISTED=0
TS_NODE_MODULES_EXISTED=0
[[ -d "$RUST_DIR/target" ]] && RUST_TARGET_EXISTED=1
[[ -d "$TS_DIR/node_modules" ]] && TS_NODE_MODULES_EXISTED=1

declare -A PORT=(
  [laravel-rust]=18061
  [laravel-php]=18062
  [lts-node]=18063
  [lts-bun]=18064
  [lts-deno]=18065
)
declare -A MEDIAN

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

log() {
  printf '[dx] %s\n' "$*" >&2
}

atomic_restore() {
  local backup=$1 destination=$2 temporary
  cmp -s "$backup" "$destination" && return 0
  temporary="$(dirname "$destination")/.dx-restore-$$"
  cp -p "$backup" "$temporary"
  touch "$temporary"
  mv -f "$temporary" "$destination"
}

stop_active() {
  if [[ -n ${ACTIVE_PID:-} ]]; then
    kill -TERM -- "-$ACTIVE_PID" 2>/dev/null || true
    wait "$ACTIVE_PID" 2>/dev/null || true
    ACTIVE_PID=
  fi
  if [[ -n ${ACTIVE_CONTAINER:-} ]]; then
    sudo -n docker rm -f "$ACTIVE_CONTAINER" >/dev/null 2>&1 || true
    ACTIVE_CONTAINER=
  fi
}

fix_container_ownership() {
  local path=$1
  ((PHP_IMAGE_BUILT)) || return 0
  sudo -n docker run --rm --user 0:0 -v "$path:/work" \
    --entrypoint chown "$PHP_IMAGE" -R "$(id -u):$(id -g)" /work \
    >/dev/null 2>&1 || true
}

cleanup() {
  local status=$?
  trap - EXIT INT TERM
  stop_active
  [[ -f "$RUN_TMP/rust.original" ]] && atomic_restore "$RUN_TMP/rust.original" "$RUST_HANDLER"
  [[ -f "$RUN_TMP/php.original" ]] && atomic_restore "$RUN_TMP/php.original" "$PHP_HANDLER"
  [[ -f "$RUN_TMP/ts.original" ]] && atomic_restore "$RUN_TMP/ts.original" "$TS_HANDLER"
  if ((MYSQL_STARTED)); then
    sudo -n docker rm -f "$MYSQL_CONTAINER" >/dev/null 2>&1 || true
  fi
  fix_container_ownership "$RUN_TMP"
  if ((PHP_IMAGE_BUILT)); then
    sudo -n docker image rm -f "$PHP_IMAGE" >/dev/null 2>&1 || true
  fi
  ((RUST_TARGET_EXISTED)) || rm -rf "$RUST_DIR/target"
  ((TS_NODE_MODULES_EXISTED)) || rm -rf "$TS_DIR/node_modules"
  rm -rf "$RUN_TMP"
  exit "$status"
}
trap cleanup EXIT INT TERM

[[ $RUNS =~ ^[1-9][0-9]*$ ]] || die "RUNS must be a positive integer"
read -r -a SELECTED <<<"$TARGETS"
((${#SELECTED[@]} > 0)) || die "TARGETS must contain at least one target"
for target in "${SELECTED[@]}"; do
  [[ -n ${PORT[$target]:-} ]] || die "unknown target: $target"
done

for command in curl python3 setsid git rsync; do
  command -v "$command" >/dev/null || die "required command not found: $command"
done
sudo -n docker version >/dev/null || die "sudo -n docker is required"

cp -p "$RUST_HANDLER" "$RUN_TMP/rust.original"
cp -p "$PHP_HANDLER" "$RUN_TMP/php.original"
cp -p "$TS_HANDLER" "$RUN_TMP/ts.original"
: >"$RAW_FILE"

db_name() {
  printf 'dx_%s' "${1//-/_}"
}

native_env() {
  local target=$1
  local database
  database=$(db_name "$target")
  printf '%s\n' \
    "APP_ENV=local" \
    "APP_DEBUG=true" \
    "APP_KEY=base64:MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=" \
    "APP_URL=http://127.0.0.1:${PORT[$target]}" \
    "HOST=127.0.0.1" \
    "PORT=${PORT[$target]}" \
    "SERVER_HOST=127.0.0.1" \
    "SERVER_PORT=${PORT[$target]}" \
    "DB_CONNECTION=mysql" \
    "DB_HOST=127.0.0.1" \
    "DB_PORT=$MYSQL_PORT" \
    "DB_DATABASE=$database" \
    "DB_USERNAME=chirper" \
    "DB_PASSWORD=localbench" \
    "DATABASE_URL=mysql://chirper:localbench@127.0.0.1:$MYSQL_PORT/$database"
}

start_native() {
  local target=$1 logfile=$2
  shift 2
  mapfile -t app_env < <(native_env "$target")
  setsid env "${app_env[@]}" "$@" >"$logfile" 2>&1 &
  ACTIVE_PID=$!
}

php_docker_args() {
  local target=$1
  local item
  while IFS= read -r item; do
    printf '%s\0' -e "$item"
  done < <(native_env "$target")
  printf '%s\0' -e "OCTANE_SERVER=frankenphp" -e "OCTANE_WORKERS=4" --network host
}

wait_http() {
  local url=$1 deadline=$((SECONDS + 600))
  until curl --max-time 1 -fsS -o /dev/null "$url" 2>/dev/null; do
    ((SECONDS < deadline)) || return 1
    sleep 0.02
  done
}

header_value() {
  curl --max-time 1 -sS -D - -o /dev/null "$1" 2>/dev/null |
    tr -d '\r' |
    awk -F ': *' 'tolower($1) == "x-dx" { print $2; exit }'
}

wait_for_nonce() {
  local url=$1 nonce=$2 deadline=$((SECONDS + 600)) value
  while ((SECONDS < deadline)); do
    value=$(header_value "$url" || true)
    [[ $value == "$nonce" ]] && return 0
    sleep 0.02
  done
  return 1
}

wait_for_no_nonce() {
  local url=$1 deadline=$((SECONDS + 600)) value
  while ((SECONDS < deadline)); do
    value=$(header_value "$url" || true)
    [[ -z $value ]] && curl --max-time 1 -fsS -o /dev/null "$url" 2>/dev/null && return 0
    sleep 0.02
  done
  return 1
}

elapsed_ms() {
  python3 - "$1" "$2" <<'PY'
import sys
print(f"{(int(sys.argv[2]) - int(sys.argv[1])) / 1_000_000:.3f}")
PY
}

median() {
  python3 - "$@" <<'PY'
import statistics
import sys
print(f"{statistics.median(map(float, sys.argv[1:])):.3f}")
PY
}

record_samples() {
  local target=$1 metric=$2
  shift 2
  MEDIAN["$target.$metric"]=$(median "$@")
  printf '%s\t%s\t%s\n' "$target" "$metric" "$*" >>"$RAW_FILE"
}

timed_command() {
  local logfile=$1
  shift
  local started ended
  started=$(date +%s%N)
  "$@" >>"$logfile" 2>&1
  ended=$(date +%s%N)
  elapsed_ms "$started" "$ended"
}

start_mysql() {
  log "starting MySQL 8.4 on port $MYSQL_PORT"
  sudo -n docker run -d --name "$MYSQL_CONTAINER" \
    -p "127.0.0.1:$MYSQL_PORT:3306" \
    -e MYSQL_DATABASE=chirper \
    -e MYSQL_USER=chirper \
    -e MYSQL_PASSWORD=localbench \
    -e MYSQL_ROOT_PASSWORD=localroot \
    mysql:8.4 --mysql-native-password=ON >"$RUN_TMP/mysql.cid"
  MYSQL_STARTED=1
  local deadline=$((SECONDS + 180))
  until sudo -n docker exec "$MYSQL_CONTAINER" \
    mysql -uroot -plocalroot -e 'SELECT 1' >/dev/null 2>&1; do
    ((SECONDS < deadline)) || die "MySQL did not become ready"
    sleep 1
  done
  local sql="ALTER USER 'chirper'@'%' IDENTIFIED WITH mysql_native_password BY 'localbench';"
  for target in "${SELECTED[@]}"; do
    sql+="CREATE DATABASE IF NOT EXISTS \`$(db_name "$target")\`;"
    sql+="GRANT ALL ON \`$(db_name "$target")\`.* TO 'chirper'@'%';"
  done
  sudo -n docker exec "$MYSQL_CONTAINER" \
    mysql -uroot -plocalroot -e "$sql" >"$RUN_TMP/mysql-setup.log" 2>&1
}

build_php_image() {
  [[ " ${SELECTED[*]} " == *" laravel-php "* ]] || return 0
  if command -v php >/dev/null && command -v composer >/dev/null; then
    log "host PHP exists, but FrankenPHP is supplied by the benchmark image"
  else
    log "host PHP/Composer absent; building the FrankenPHP fallback image"
  fi
  sudo -n docker build -f "$ROOT/bench-local/php.Dockerfile" \
    -t "$PHP_IMAGE" "$ROOT" >"$RUN_TMP/php-image.log" 2>&1
  PHP_IMAGE_BUILT=1
}

prepare_dev_dependencies() {
  if [[ " ${SELECTED[*]} " == *" lts-"* ]]; then
    log "installing TypeScript workspace dependencies for dev-loop measurements"
    (cd "$TS_DIR" && npm ci) >"$RUN_TMP/npm-ci.log" 2>&1
  fi
}

migrate_target() {
  local target=$1
  log "migrating $target"
  mapfile -t app_env < <(native_env "$target")
  case "$target" in
    laravel-rust)
      (cd "$RUST_DIR" && env "${app_env[@]}" cargo run --locked -- migrate --force) \
        >"$RUN_TMP/$target-migrate.log" 2>&1
      ;;
    laravel-php)
      local -a docker_args=()
      while IFS= read -r -d '' item; do docker_args+=("$item"); done < <(php_docker_args "$target")
      sudo -n docker run --rm "${docker_args[@]}" --entrypoint php "$PHP_IMAGE" \
        artisan migrate --force >"$RUN_TMP/$target-migrate.log" 2>&1
      ;;
    lts-node)
      (cd "$TS_DIR" && env "${app_env[@]}" node app/main.ts migrate --force) \
        >"$RUN_TMP/$target-migrate.log" 2>&1
      ;;
    lts-bun)
      (cd "$TS_DIR" && env "${app_env[@]}" bun app/main.ts migrate --force) \
        >"$RUN_TMP/$target-migrate.log" 2>&1
      ;;
    lts-deno)
      (cd "$TS_DIR" && env "${app_env[@]}" deno run -A app/main.ts migrate --force) \
        >"$RUN_TMP/$target-migrate.log" 2>&1
      ;;
  esac
}

rust_watch_loop() {
  cd "$RUST_DIR"
  local hash child
  cargo build --locked >>"$RUN_TMP/laravel-rust-dev.log" 2>&1
  hash=$(sha256sum "$RUST_HANDLER")
  "$RUST_DIR/target/debug/chirper-laravel-rust" \
    >>"$RUN_TMP/laravel-rust-dev.log" 2>&1 &
  child=$!
  trap 'kill -TERM "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true' EXIT TERM INT
  while sleep 0.02; do
    if [[ $(sha256sum "$RUST_HANDLER") != "$hash" ]]; then
      hash=$(sha256sum "$RUST_HANDLER")
      if cargo build --locked >>"$RUN_TMP/laravel-rust-dev.log" 2>&1; then
        kill -TERM "$child" 2>/dev/null || true
        wait "$child" 2>/dev/null || true
        "$RUST_DIR/target/debug/chirper-laravel-rust" \
          >>"$RUN_TMP/laravel-rust-dev.log" 2>&1 &
        child=$!
      fi
    fi
  done
}

start_dev_server() {
  local target=$1
  stop_active
  case "$target" in
    laravel-rust)
      if command -v cargo-watch >/dev/null; then
        start_native "$target" "$RUN_TMP/$target-dev.log" \
          bash -c "cd '$RUST_DIR' && exec cargo watch -x run"
      else
        export ROOT RUST_DIR RUST_HANDLER RUN_TMP
        export -f rust_watch_loop
        mapfile -t app_env < <(native_env "$target")
        setsid env "${app_env[@]}" bash -c rust_watch_loop >/dev/null 2>&1 &
        ACTIVE_PID=$!
      fi
      ;;
    laravel-php)
      local -a docker_args=()
      local item
      while IFS= read -r -d '' item; do docker_args+=("$item"); done < <(php_docker_args "$target")
      ACTIVE_CONTAINER="ltsdx-php-dev-$$"
      sudo -n docker run -d --name "$ACTIVE_CONTAINER" "${docker_args[@]}" \
        -v "$PHP_DIR/app/Http/Controllers:/app/app/Http/Controllers" \
        "$PHP_IMAGE" octane:frankenphp --host=127.0.0.1 \
        --port="${PORT[$target]}" --workers=4 >"$RUN_TMP/php-dev.cid"
      ;;
    lts-node)
      start_native "$target" "$RUN_TMP/$target-dev.log" \
        bash -c "cd '$TS_DIR' && exec node --watch app/main.ts serve"
      ;;
    lts-bun)
      start_native "$target" "$RUN_TMP/$target-dev.log" \
        bash -c "cd '$TS_DIR' && exec bun --hot app/main.ts serve"
      ;;
    lts-deno)
      start_native "$target" "$RUN_TMP/$target-dev.log" \
        bash -c "cd '$TS_DIR' && exec deno run --watch -A app/main.ts serve"
      ;;
  esac
  wait_http "http://127.0.0.1:${PORT[$target]}/up" ||
    die "$target dev server did not become ready"
}

reload_php() {
  sudo -n docker exec "$ACTIVE_CONTAINER" php artisan octane:reload \
    >>"$RUN_TMP/laravel-php-dev.log" 2>&1
}

measure_edit_to_response() {
  local target=$1 kind handler backup nonce started ended value
  local -a samples=()
  case "$target" in
    laravel-rust) kind=rust; handler=$RUST_HANDLER; backup="$RUN_TMP/rust.original" ;;
    laravel-php) kind=php; handler=$PHP_HANDLER; backup="$RUN_TMP/php.original" ;;
    lts-*) kind=ts; handler=$TS_HANDLER; backup="$RUN_TMP/ts.original" ;;
  esac
  log "measuring $target edit-to-response ($RUNS runs)"
  start_dev_server "$target"
  for ((run = 1; run <= RUNS; run++)); do
    nonce="${target}-${run}-$$"
    started=$(python3 "$DX_DIR/edit.py" "$kind" "$handler" "$nonce")
    [[ $target == laravel-php ]] && reload_php
    wait_for_nonce "http://127.0.0.1:${PORT[$target]}/api/v1/chirps" "$nonce" ||
      die "$target did not serve edit nonce $nonce"
    ended=$(date +%s%N)
    value=$(elapsed_ms "$started" "$ended")
    samples+=("$value")
    atomic_restore "$backup" "$handler"
    [[ $target == laravel-php ]] && reload_php
    wait_for_no_nonce "http://127.0.0.1:${PORT[$target]}/api/v1/chirps" ||
      die "$target did not reload the restored handler"
  done
  stop_active
  record_samples "$target" edit_to_response_ms "${samples[@]}"
}

measure_typecheck() {
  local target=$1 kind handler backup nonce logfile value
  local -a command=() samples=()
  case "$target" in
    laravel-rust)
      kind=rust; handler=$RUST_HANDLER; backup="$RUN_TMP/rust.original"
      command=(bash -c "cd '$RUST_DIR' && cargo check --locked")
      ;;
    laravel-php)
      kind=php; handler=$PHP_HANDLER; backup="$RUN_TMP/php.original"
      local -a docker_args=()
      local item
      while IFS= read -r -d '' item; do docker_args+=("$item"); done < <(php_docker_args "$target")
      command=(sudo -n docker run --rm "${docker_args[@]}"
        -v "$PHP_DIR/app/Http/Controllers:/app/app/Http/Controllers"
        --entrypoint php "$PHP_IMAGE" -l /app/app/Http/Controllers/ChirpController.php)
      ;;
    lts-node)
      kind=ts; handler=$TS_HANDLER; backup="$RUN_TMP/ts.original"
      command=(bash -c "cd '$TS_DIR' && npx tsc --noEmit -p '$TS_DIR'")
      ;;
    lts-bun)
      kind=ts; handler=$TS_HANDLER; backup="$RUN_TMP/ts.original"
      command=(bash -c "cd '$TS_DIR' && bun x tsc --noEmit -p '$TS_DIR'")
      ;;
    lts-deno)
      kind=ts; handler=$TS_HANDLER; backup="$RUN_TMP/ts.original"
      command=(bash -c "cd '$TS_DIR' && deno check app/main.ts")
      ;;
  esac
  log "measuring $target typecheck ($RUNS runs after one warm-up)"
  nonce="${target}-typecheck-$$"
  python3 "$DX_DIR/edit.py" "$kind" "$handler" "$nonce" >/dev/null
  logfile="$RUN_TMP/$target-typecheck.log"
  "${command[@]}" >"$logfile" 2>&1 || die "$target typecheck warm-up failed (see $logfile)"
  for ((run = 1; run <= RUNS; run++)); do
    value=$(timed_command "$logfile" "${command[@]}") ||
      die "$target typecheck failed (see $logfile)"
    samples+=("$value")
  done
  atomic_restore "$backup" "$handler"
  record_samples "$target" typecheck_ms "${samples[@]}"
}

fresh_copy() {
  local target=$1 destination=$2
  mkdir -p "$destination"
  case "$target" in
    laravel-rust) git -C "$ROOT" archive HEAD:laravel-rust | tar -x -C "$destination" ;;
    laravel-php) git -C "$ROOT" archive HEAD:laravel-php | tar -x -C "$destination" ;;
    lts-*) git -C "$TS_DIR" archive HEAD | tar -x -C "$destination" ;;
  esac
}

measure_fresh_once() {
  local target=$1 run=$2
  local work="$RUN_TMP/fresh-$target-$run"
  local app="$work/app" cache="$work/cache" logfile="$RUN_TMP/$target-fresh-$run.log"
  local started ended container
  mkdir -p "$cache"
  fresh_copy "$target" "$app"
  mapfile -t app_env < <(native_env "$target")
  started=$(date +%s%N)
  case "$target" in
    laravel-rust)
      mkdir -p "$work/cargo-home" "$work/target"
      (cd "$app" && env CARGO_HOME="$work/cargo-home" CARGO_TARGET_DIR="$work/target" \
        cargo build --locked) >"$logfile" 2>&1 ||
        die "$target fresh cargo build failed (see $logfile)"
      start_native "$target" "$logfile.server" "$work/target/debug/chirper-laravel-rust"
      wait_http "http://127.0.0.1:${PORT[$target]}/up" ||
        die "$target fresh server did not become ready"
      ;;
    laravel-php)
      sudo -n docker run --rm -v "$app:/app" -v "$cache:/cache" \
        -e COMPOSER_CACHE_DIR=/cache --entrypoint composer "$PHP_IMAGE" \
        install --prefer-dist --no-interaction >"$logfile" 2>&1 ||
        die "$target fresh composer install failed (see $logfile)"
      local -a docker_args=()
      local item
      while IFS= read -r -d '' item; do docker_args+=("$item"); done < <(php_docker_args "$target")
      ACTIVE_CONTAINER="ltsdx-php-fresh-$$-$run"
      sudo -n docker run -d --name "$ACTIVE_CONTAINER" "${docker_args[@]}" \
        -v "$app:/app" "$PHP_IMAGE" octane:frankenphp --host=127.0.0.1 \
        --port="${PORT[$target]}" --workers=4 >"$logfile.cid" 2>&1
      wait_http "http://127.0.0.1:${PORT[$target]}/up" ||
        die "$target fresh server did not become ready"
      ;;
    lts-node)
      (cd "$app" && npm ci --cache "$cache") >"$logfile" 2>&1 ||
        die "$target fresh npm ci failed (see $logfile)"
      start_native "$target" "$logfile.server" \
        bash -c "cd '$app' && exec node app/main.ts serve"
      wait_http "http://127.0.0.1:${PORT[$target]}/up" ||
        die "$target fresh server did not become ready"
      ;;
    lts-bun)
      (cd "$app" && BUN_INSTALL_CACHE_DIR="$cache" bun install) >"$logfile" 2>&1 ||
        die "$target fresh bun install failed (see $logfile)"
      start_native "$target" "$logfile.server" \
        bash -c "cd '$app' && exec bun app/main.ts serve"
      wait_http "http://127.0.0.1:${PORT[$target]}/up" ||
        die "$target fresh server did not become ready"
      ;;
    lts-deno)
      (cd "$app" && DENO_DIR="$cache" deno cache --node-modules-dir=auto app/main.ts) \
        >"$logfile" 2>&1 ||
        die "$target fresh deno cache failed (see $logfile)"
      start_native "$target" "$logfile.server" \
        bash -c "cd '$app' && exec env DENO_DIR='$cache' deno run --node-modules-dir=auto -A app/main.ts serve"
      wait_http "http://127.0.0.1:${PORT[$target]}/up" ||
        die "$target fresh server did not become ready"
      ;;
  esac
  ended=$(date +%s%N)
  stop_active
  [[ $target == laravel-php ]] && fix_container_ownership "$work"
  rm -rf "$work"
  elapsed_ms "$started" "$ended"
}

measure_fresh_setup() {
  local target=$1 value
  local -a samples=()
  log "measuring $target fresh setup ($RUNS runs)"
  for ((run = 1; run <= RUNS; run++)); do
    value=$(measure_fresh_once "$target" "$run")
    samples+=("$value")
  done
  record_samples "$target" fresh_setup_ms "${samples[@]}"
}

write_results() {
  local timestamp result_file
  timestamp=$(date -u +%Y%m%dT%H%M%SZ)
  mkdir -p "$DX_DIR/results"
  result_file="$DX_DIR/results/$timestamp.json"
  python3 - "$RAW_FILE" "$result_file" "$RUNS" "$timestamp" <<'PY'
import json
from pathlib import Path
import platform
import sys

raw_file, result_file, runs, timestamp = sys.argv[1:]
targets = {}
for line in Path(raw_file).read_text().splitlines():
    target, metric, values = line.split("\t")
    samples = [float(value) for value in values.split()]
    ordered = sorted(samples)
    middle = len(ordered) // 2
    median = ordered[middle] if len(ordered) % 2 else (ordered[middle - 1] + ordered[middle]) / 2
    entry = targets.setdefault(target, {"metrics": {}, "samples": {}, "notes": []})
    entry["metrics"][metric] = round(median, 3)
    entry["samples"][metric] = samples

commands = {
    "laravel-rust": {
        "dev": "cargo watch -x run when cargo-watch is installed; otherwise cargo build and restart target/debug/chirper-laravel-rust on each edit",
        "typecheck": "cargo check --locked",
        "fresh_setup": "CARGO_HOME=<empty> CARGO_TARGET_DIR=<empty> cargo build --locked; start debug binary",
    },
    "laravel-php": {
        "dev": "php artisan octane:frankenphp; php artisan octane:reload after each edit",
        "typecheck": "php -l app/Http/Controllers/ChirpController.php",
        "fresh_setup": "COMPOSER_CACHE_DIR=<empty> composer install --prefer-dist --no-interaction; start Octane on FrankenPHP",
    },
    "lts-node": {
        "dev": "node --watch app/main.ts serve",
        "typecheck": "npx tsc --noEmit -p laravel-ts",
        "fresh_setup": "npm ci --cache <empty>; node app/main.ts serve",
    },
    "lts-bun": {
        "dev": "bun --hot app/main.ts serve",
        "typecheck": "bun x tsc --noEmit -p laravel-ts",
        "fresh_setup": "BUN_INSTALL_CACHE_DIR=<empty> bun install; bun app/main.ts serve",
    },
    "lts-deno": {
        "dev": "deno run --watch -A app/main.ts serve",
        "typecheck": "cd laravel-ts && deno check app/main.ts",
        "fresh_setup": "DENO_DIR=<empty> deno cache --node-modules-dir=auto app/main.ts; deno run --node-modules-dir=auto -A app/main.ts serve",
    },
}
for target, entry in targets.items():
    entry["commands"] = commands[target]
    if target == "laravel-php":
        entry["metrics"]["phpstan_ms"] = None
        entry["notes"].append("PHPStan is not configured in laravel-php; phpstan_ms is null.")
        entry["notes"].append("PHP ran in the FrankenPHP container, so commands include container exec/start overhead.")
        entry["notes"].append("Octane --watch is unavailable without Node/Chokidar; explicit octane:reload is included in edit_to_response_ms.")
    if target == "lts-bun":
        entry["notes"].append("Bun has no native type checker; typecheck_ms uses TypeScript through bun x.")

payload = {
    "schema_version": 1,
    "timestamp_utc": timestamp,
    "runs": int(runs),
    "host": {"platform": platform.platform(), "machine": platform.machine()},
    "targets": targets,
    "notes": [
        "All reported metrics are medians; raw samples are retained.",
        "Fresh setup uses empty dependency/build caches and includes network download time.",
        "The validation host may be noisy; use an otherwise idle host for reportable measurements.",
    ],
}
Path(result_file).write_text(json.dumps(payload, indent=2) + "\n")
print(result_file)
PY
}

start_mysql
build_php_image
prepare_dev_dependencies
for target in "${SELECTED[@]}"; do
  migrate_target "$target"
  measure_edit_to_response "$target"
  measure_typecheck "$target"
  measure_fresh_setup "$target"
done

RESULT_FILE=$(write_results)

printf '| Target | edit_to_response_ms | typecheck_ms | fresh_setup_ms |\n'
printf '|---|---:|---:|---:|\n'
for target in "${SELECTED[@]}"; do
  printf '| %s | %s | %s | %s |\n' \
    "$target" \
    "${MEDIAN[$target.edit_to_response_ms]}" \
    "${MEDIAN[$target.typecheck_ms]}" \
    "${MEDIAN[$target.fresh_setup_ms]}"
done
printf '\nMedians of %s run(s). Results: `%s`\n' "$RUNS" "$RESULT_FILE"
