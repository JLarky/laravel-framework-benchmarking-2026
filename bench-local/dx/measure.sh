#!/usr/bin/env bash
# Developer-experience timings for the five chirper targets.
# Fairness properties this script is built around:
#   * watcher detection is inside edit_to_response_ms for every target
#   * each sample applies the same paginator-path string edit, then reverts it
#   * Rust prefers cargo-watch; PHP prefers FrankenPHP's native --watch
#   * typecheck times a fresh edit per sample, after one untimed warm-up
#   * fresh_setup_ms is install + build + first /up, with empty caches
#   * sample k rotates the target order by k-1, and the JSON records that order
set -Eeuo pipefail

export PATH="${HOME}/.local/share/mise/shims:${HOME}/.cargo/bin:${PATH}"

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
RUN_ID=$$
MYSQL_CONTAINER="ltsdx-${RUN_ID}-mysql"
PHP_IMAGE="ltsdx-php-${RUN_ID}"
PHP_DEV_CONTAINER="ltsdx-${RUN_ID}-php-dev"
PHP_LINT_CONTAINER="ltsdx-${RUN_ID}-php-lint"
PHP_ADMIN_PORT=19062
# Shared by the Rust and PHP fallback watchers. cargo-watch is not this loop;
# its own default debounce is 0.5s and is left unchanged.
WATCH_POLL_INTERVAL=0.02
RUN_TMP=$(mktemp -d "${TMPDIR:-/tmp}/ltsdx.XXXXXX")
RAW_FILE="$RUN_TMP/samples.tsv"
ORDERS_FILE="$RUN_TMP/orders.tsv"
META_FILE="$RUN_TMP/meta.tsv"
ACTIVE_EDIT_BACKUP=
ACTIVE_EDIT_HANDLER=
RUST_WATCHER=
PHP_WATCHER=
BUN_TSC="bun x --bun tsc --noEmit -p laravel-ts"
NODE_TSC="${TS_DIR}/node_modules/.bin/tsc --noEmit -p ${TS_DIR}"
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
declare -A DEV_PID
declare -A DEV_CONTAINER
declare -a TRACKED_PIDS=()
declare -a TRACKED_CONTAINERS=()
FRESH_PID=
FRESH_CONTAINER=

die() {
  printf 'error: %s\n' "$*" >&2
  dump_diagnostics
  exit 1
}

log() {
  printf '[dx] %s\n' "$*" >&2
}

dump_diagnostics() {
  local container log
  if ((${#TRACKED_CONTAINERS[@]})); then
    for container in "${TRACKED_CONTAINERS[@]}"; do
      printf '---- docker logs %s ----\n' "$container" >&2
      sudo -n docker logs --tail 40 "$container" >&2 || true
    done
  fi
  if [[ -d $RUN_TMP ]]; then
    shopt -s nullglob
    for log in "$RUN_TMP"/*.log "$RUN_TMP"/*.err; do
      printf '---- %s ----\n' "$log" >&2
      tail -n 30 "$log" >&2 || true
    done
    shopt -u nullglob
    if [[ -s $RUN_TMP/last-body.txt ]]; then
      printf '---- last response body (tail) ----\n' >&2
      tail -c 400 "$RUN_TMP/last-body.txt" >&2 || true
      printf '\n' >&2
    fi
  fi
}

atomic_restore() {
  local backup=$1 destination=$2 temporary
  [[ -f $backup && -n $destination ]] || return 0
  cmp -s "$backup" "$destination" && return 0
  temporary="$(dirname "$destination")/.dx-restore-${RUN_ID}"
  cp -p "$backup" "$temporary"
  touch "$temporary"
  mv -f "$temporary" "$destination"
}

end_edit() {
  if [[ -n ${ACTIVE_EDIT_HANDLER:-} && -n ${ACTIVE_EDIT_BACKUP:-} ]]; then
    atomic_restore "$ACTIVE_EDIT_BACKUP" "$ACTIVE_EDIT_HANDLER"
  fi
  ACTIVE_EDIT_HANDLER=
  ACTIVE_EDIT_BACKUP=
}

restore_handlers() {
  end_edit
  [[ -f $RUN_TMP/rust.original ]] && atomic_restore "$RUN_TMP/rust.original" "$RUST_HANDLER"
  [[ -f $RUN_TMP/php.original ]] && atomic_restore "$RUN_TMP/php.original" "$PHP_HANDLER"
  [[ -f $RUN_TMP/ts.original ]] && atomic_restore "$RUN_TMP/ts.original" "$TS_HANDLER"
}

# cargo-watch puts `cargo run` in its own process group so it can restart the
# binary. Kill those groups too, and never the harness group.
kill_pid_tree() {
  local pid=$1 signal=$2 child pgid self_pgid
  self_pgid=$(ps -o pgid= -p $$ 2>/dev/null | tr -d ' ')
  while read -r child; do
    [[ $child =~ ^[0-9]+$ ]] || continue
    [[ $child == "$pid" ]] && continue
    kill_pid_tree "$child" "$signal"
  done < <(ps -o pid= --ppid "$pid" 2>/dev/null || true)
  pgid=$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ' || true)
  if [[ -n $pgid && -n $self_pgid && $pgid != "$self_pgid" ]]; then
    kill "-$signal" -- "-$pgid" 2>/dev/null || true
  fi
  kill "-$signal" "$pid" 2>/dev/null || true
}

kill_tracked_pids() {
  local pid alive i
  ((${#TRACKED_PIDS[@]})) || return 0
  for pid in "${TRACKED_PIDS[@]}"; do
    kill_pid_tree "$pid" TERM
  done
  for ((i = 0; i < 30; i++)); do
    alive=0
    for pid in "${TRACKED_PIDS[@]}"; do
      if kill -0 "$pid" 2>/dev/null; then
        alive=1
        break
      fi
    done
    ((alive)) || break
    sleep 0.1
  done
  for pid in "${TRACKED_PIDS[@]}"; do
    kill_pid_tree "$pid" KILL
    wait "$pid" 2>/dev/null || true
  done
  TRACKED_PIDS=()
}

# Catch dev servers that left the process group. Match this run's temp dir,
# the Rust binary under this worktree, and cargo-watch on this crate only.
sweep_our_processes() {
  local pid cmd
  while read -r pid cmd; do
    [[ $pid =~ ^[0-9]+$ ]] || continue
    [[ $pid == "$$" || $pid == "$PPID" ]] && continue
    case $cmd in
      *"$RUN_TMP"*|*cargo-watch*|*"cargo watch"*)
        case $cmd in
          *"$RUN_TMP"*|*"$RUST_DIR"*) kill -KILL "$pid" 2>/dev/null || true ;;
        esac
        ;;
      *chirper-laravel-rust*)
        kill -KILL "$pid" 2>/dev/null || true
        ;;
    esac
  done < <(ps -eo pid=,args=)
}

remove_containers() {
  local container id
  if ((${#TRACKED_CONTAINERS[@]})); then
    for container in "${TRACKED_CONTAINERS[@]}"; do
      sudo -n docker rm -f "$container" >/dev/null 2>&1 || true
    done
  fi
  while read -r id; do
    [[ -n $id ]] || continue
    sudo -n docker rm -f "$id" >/dev/null 2>&1 || true
  done < <(sudo -n docker ps -aq --filter "name=ltsdx-${RUN_ID}" 2>/dev/null || true)
  TRACKED_CONTAINERS=()
  FRESH_CONTAINER=
}

fix_container_ownership() {
  local path=$1
  ((PHP_IMAGE_BUILT)) || return 0
  [[ -e $path ]] || return 0
  sudo -n docker run --rm --user 0:0 -v "$path:/work" \
    --entrypoint chown "$PHP_IMAGE" -R "$(id -u):$(id -g)" /work \
    >/dev/null 2>&1 || true
}

cleanup() {
  local status=$?
  # Command substitutions are subshells and inherit this trap. Cleaning up
  # there would kill the run when the substitution returns.
  if ((BASH_SUBSHELL > 0)); then
    return 0
  fi
  set +e
  trap - EXIT INT TERM
  kill_tracked_pids
  sweep_our_processes
  remove_containers
  restore_handlers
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

for command in curl python3 setsid git rsync tar sha256sum; do
  command -v "$command" >/dev/null || die "required command not found: $command"
done
sudo -n docker version >/dev/null || die "sudo -n docker is required"

cp -p "$RUST_HANDLER" "$RUN_TMP/rust.original"
cp -p "$PHP_HANDLER" "$RUN_TMP/php.original"
cp -p "$TS_HANDLER" "$RUN_TMP/ts.original"
: >"$RAW_FILE"
: >"$ORDERS_FILE"
mkdir -p "$RUN_TMP/acc"

targets_match() {
  local pattern=$1 target
  for target in "${SELECTED[@]}"; do
    [[ $target == $pattern ]] && return 0
  done
  return 1
}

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

spawn_logged() {
  local logfile=$1
  shift
  # Monitor mode makes the background command its own process-group leader,
  # and $! is that command. setsid would fork and $! would be the short-lived parent.
  set -m
  "$@" >"$logfile" 2>&1 &
  SPAWNED_PID=$!
  set +m
  TRACKED_PIDS+=("$SPAWNED_PID")
}

track_container() {
  TRACKED_CONTAINERS+=("$1")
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
  local url=$1 timeout=${2:-600} deadline
  deadline=$((SECONDS + timeout))
  until curl --max-time 1 -fsS -o /dev/null "$url" 2>/dev/null; do
    ((SECONDS < deadline)) || return 1
    sleep 0.02
  done
}

body_contains() {
  local url=$1 token=$2 body
  if ! body=$(curl --max-time 2 -fsS "$url" 2>"$RUN_TMP/last-curl.err"); then
    return 1
  fi
  printf '%s' "$body" >"$RUN_TMP/last-body.txt"
  [[ $body == *"$token"* ]]
}

wait_for_token() {
  local url=$1 token=$2 timeout=${3:-600} deadline
  deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    if body_contains "$url" "$token"; then
      return 0
    fi
    sleep 0.02
  done
  return 1
}

wait_for_no_token() {
  local url=$1 token=$2 timeout=${3:-600} deadline body
  deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    if body=$(curl --max-time 2 -fsS "$url" 2>/dev/null); then
      printf '%s' "$body" >"$RUN_TMP/last-body.txt"
      if [[ $body != *"$token"* ]]; then
        return 0
      fi
    fi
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

append_sample() {
  printf '%s\n' "$3" >>"$RUN_TMP/acc/$1.$2"
}

record_samples() {
  local target=$1 metric=$2
  shift 2
  MEDIAN["$target.$metric"]=$(median "$@")
  printf '%s\t%s\t%s\n' "$target" "$metric" "$*" >>"$RAW_FILE"
}

finish_metric() {
  local metric=$1 target
  local -a samples=()
  for target in "${SELECTED[@]}"; do
    mapfile -t samples <"$RUN_TMP/acc/$target.$metric"
    record_samples "$target" "$metric" "${samples[@]}"
  done
}

record_order() {
  local metric=$1 run=$2
  shift 2
  printf '%s\t%s\t%s\n' "$metric" "$run" "$*" >>"$ORDERS_FILE"
}

rotated_targets() {
  local offset=$1
  shift
  local -a items=("$@")
  local n=${#items[@]} i idx
  offset=$((offset % n))
  for ((i = 0; i < n; i++)); do
    idx=$(((i + offset) % n))
    printf '%s\n' "${items[idx]}"
  done
}

kind_of() {
  case $1 in
    laravel-rust) printf 'rust' ;;
    laravel-php) printf 'php' ;;
    lts-*) printf 'ts' ;;
  esac
}

edit_handler() {
  case $1 in
    laravel-rust) printf '%s' "$RUST_HANDLER" ;;
    laravel-php) printf '%s' "$PHP_HANDLER" ;;
    lts-node | lts-bun | lts-deno)
      printf '%s' "$RUN_TMP/dev-$1/app/http/handlers/chirps.ts"
      ;;
  esac
}

edit_backup() {
  case $1 in
    laravel-rust) printf '%s' "$RUN_TMP/rust.original" ;;
    laravel-php) printf '%s' "$RUN_TMP/php.original" ;;
    lts-*) printf '%s' "$RUN_TMP/ts.original" ;;
  esac
}

begin_edit() {
  local kind=$1 handler=$2 backup=$3 nonce=$4
  ACTIVE_EDIT_BACKUP=$backup
  ACTIVE_EDIT_HANDLER=$handler
  python3 "$DX_DIR/edit.py" "$kind" "$handler" "$nonce"
}

# Run a command while an edit is applied. Restore on success and on failure.
# The command's stdout is preserved. The edit timestamp from edit.py is not
# included; callers that need it use begin_edit themselves.
with_edit() {
  local kind=$1 handler=$2 backup=$3 nonce=$4
  shift 4
  local status
  begin_edit "$kind" "$handler" "$backup" "$nonce" >/dev/null
  set +e
  "$@"
  status=$?
  set -e
  end_edit
  return "$status"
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
  log "pulling MySQL 8.4 if needed (excluded from fresh_setup_ms)"
  sudo -n docker pull mysql:8.4 >"$RUN_TMP/mysql-pull.log" 2>&1 ||
    die "docker pull mysql:8.4 failed (see $RUN_TMP/mysql-pull.log)"
  log "starting MySQL 8.4 on port $MYSQL_PORT"
  sudo -n docker run -d --name "$MYSQL_CONTAINER" \
    -p "127.0.0.1:$MYSQL_PORT:3306" \
    -e MYSQL_DATABASE=chirper \
    -e MYSQL_USER=chirper \
    -e MYSQL_PASSWORD=localbench \
    -e MYSQL_ROOT_PASSWORD=localroot \
    mysql:8.4 --mysql-native-password=ON >"$RUN_TMP/mysql.cid" ||
    die "docker run mysql failed"
  track_container "$MYSQL_CONTAINER"
  MYSQL_STARTED=1
  local deadline=$((SECONDS + 180))
  until sudo -n docker exec "$MYSQL_CONTAINER" \
    mysql -uroot -plocalroot -e 'SELECT 1' >/dev/null 2>&1; do
    if ((SECONDS >= deadline)); then
      sudo -n docker logs --tail 40 "$MYSQL_CONTAINER" >&2 || true
      die "MySQL did not become ready"
    fi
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
  targets_match 'laravel-php' || return 0
  log "building the FrankenPHP image (excluded from fresh_setup_ms)"
  if ! sudo -n docker build -f "$ROOT/bench-local/php.Dockerfile" \
    -t "$PHP_IMAGE" "$ROOT" >"$RUN_TMP/php-image.log" 2>&1; then
    tail -n 40 "$RUN_TMP/php-image.log" >&2 || true
    die "PHP image build failed"
  fi
  PHP_IMAGE_BUILT=1
}

install_cargo_watch() {
  targets_match 'laravel-rust' || return 0
  if command -v cargo-watch >/dev/null; then
    RUST_WATCHER=cargo-watch
    return 0
  fi
  log "installing cargo-watch (excluded from timings)"
  if cargo install cargo-watch >"$RUN_TMP/cargo-watch-install.log" 2>&1 &&
    command -v cargo-watch >/dev/null; then
    RUST_WATCHER=cargo-watch
    return 0
  fi
  log "cargo-watch install failed; Rust will use the 20ms hash poller"
  RUST_WATCHER=poll-sha256-20ms
}

prepare_dev_dependencies() {
  targets_match 'lts-*' || return 0
  log "installing TypeScript workspace dependencies for dev-loop and typecheck"
  if ! (cd "$TS_DIR" && npm ci) >"$RUN_TMP/npm-ci.log" 2>&1; then
    tail -n 40 "$RUN_TMP/npm-ci.log" >&2 || true
    die "npm ci failed"
  fi
  [[ -x $TS_DIR/node_modules/.bin/tsc ]] || die "workspace tsc is missing after npm ci"
  verify_bun_tsc
}

verify_bun_tsc() {
  targets_match 'lts-bun' || return 0
  local expected actual
  expected=$(python3 -c "import json; print(json.load(open('${TS_DIR}/node_modules/typescript/package.json'))['version'])")
  if ! actual=$(cd "$TS_DIR" && bun x --bun tsc --version 2>"$RUN_TMP/bun-tsc-verify.err"); then
    log "bun x --bun tsc failed; typecheck will call the workspace tsc binary directly"
    BUN_TSC="${TS_DIR}/node_modules/.bin/tsc --noEmit -p ${TS_DIR}"
    return 0
  fi
  if [[ $actual != *"$expected"* ]]; then
    log "bun x --bun tsc reported '$actual', workspace TypeScript is $expected; using the local binary"
    BUN_TSC="${TS_DIR}/node_modules/.bin/tsc --noEmit -p ${TS_DIR}"
    return 0
  fi
  # A download would have printed a resolve/install line. The version match
  # alone is the workspace package: bun x from this directory binds node_modules.
  if grep -Eiq 'download|resolving package|saved lockfile' "$RUN_TMP/bun-tsc-verify.err"; then
    log "bun x --bun tsc tried to download a compiler; using the local binary"
    BUN_TSC="${TS_DIR}/node_modules/.bin/tsc --noEmit -p ${TS_DIR}"
    return 0
  fi
  BUN_TSC="bun x --bun tsc --noEmit -p ${TS_DIR}"
  log "bun x --bun tsc resolved workspace TypeScript $expected"
}

prepare_ts_copies() {
  local target dest
  for target in "${SELECTED[@]}"; do
    [[ $target == lts-* ]] || continue
    dest="$RUN_TMP/dev-$target"
    mkdir -p "$dest"
    rsync -a --exclude node_modules --exclude .git "$TS_DIR/" "$dest/"
    ln -s "$TS_DIR/node_modules" "$dest/node_modules"
  done
}

migrate_target() {
  local target=$1
  log "migrating $target"
  local -a app_env=()
  mapfile -t app_env < <(native_env "$target")
  case "$target" in
    laravel-rust)
      (cd "$RUST_DIR" && env "${app_env[@]}" cargo run --locked -- migrate --force) \
        >"$RUN_TMP/$target-migrate.log" 2>&1 ||
        die "$target migrate failed (see $RUN_TMP/$target-migrate.log)"
      ;;
    laravel-php)
      local -a docker_args=()
      local item
      while IFS= read -r -d '' item; do docker_args+=("$item"); done < <(php_docker_args "$target")
      sudo -n docker run --rm --name "ltsdx-${RUN_ID}-migrate-php" "${docker_args[@]}" \
        --entrypoint php "$PHP_IMAGE" \
        artisan migrate --force >"$RUN_TMP/$target-migrate.log" 2>&1 ||
        die "$target migrate failed (see $RUN_TMP/$target-migrate.log)"
      ;;
    lts-node)
      (cd "$TS_DIR" && env "${app_env[@]}" node app/main.ts migrate --force) \
        >"$RUN_TMP/$target-migrate.log" 2>&1 ||
        die "$target migrate failed (see $RUN_TMP/$target-migrate.log)"
      ;;
    lts-bun)
      (cd "$TS_DIR" && env "${app_env[@]}" bun app/main.ts migrate --force) \
        >"$RUN_TMP/$target-migrate.log" 2>&1 ||
        die "$target migrate failed (see $RUN_TMP/$target-migrate.log)"
      ;;
    lts-deno)
      (cd "$TS_DIR" && env "${app_env[@]}" deno run -A app/main.ts migrate --force) \
        >"$RUN_TMP/$target-migrate.log" 2>&1 ||
        die "$target migrate failed (see $RUN_TMP/$target-migrate.log)"
      ;;
  esac
}

rust_watch_loop() {
  cd "$RUST_DIR"
  local hash child=
  trap '[[ -n $child ]] && kill -TERM "$child" 2>/dev/null || true; [[ -n $child ]] && wait "$child" 2>/dev/null || true' EXIT
  cargo build --locked >>"$RUN_TMP/laravel-rust-dev.log" 2>&1
  hash=$(sha256sum "$RUST_HANDLER")
  "$RUST_DIR/target/debug/chirper-laravel-rust" \
    >>"$RUN_TMP/laravel-rust-dev.log" 2>&1 &
  child=$!
  while sleep "$WATCH_POLL_INTERVAL"; do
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

php_poll_loop() {
  local hash
  hash=$(sha256sum "$PHP_HANDLER")
  while sleep "$WATCH_POLL_INTERVAL"; do
    if [[ $(sha256sum "$PHP_HANDLER") != "$hash" ]]; then
      hash=$(sha256sum "$PHP_HANDLER")
      sudo -n docker exec "$PHP_DEV_CONTAINER" php artisan octane:reload \
        >>"$RUN_TMP/laravel-php-dev.log" 2>&1 || true
    fi
  done
}

start_php_container() {
  local watch=$1
  local -a docker_args=() extra=() item
  while IFS= read -r -d '' item; do docker_args+=("$item"); done < <(php_docker_args laravel-php)
  if [[ $watch == yes ]]; then
    extra=(--watch)
  fi
  sudo -n docker rm -f "$PHP_DEV_CONTAINER" >/dev/null 2>&1 || true
  sudo -n docker run -d --name "$PHP_DEV_CONTAINER" "${docker_args[@]}" \
    -v "$PHP_DIR/app:/app/app" \
    "$PHP_IMAGE" \
    octane:frankenphp --host=127.0.0.1 --port="${PORT[laravel-php]}" \
    --workers=4 --admin-port="$PHP_ADMIN_PORT" --max-requests=1000000 \
    "${extra[@]}" >"$RUN_TMP/php-dev.cid"
  track_container "$PHP_DEV_CONTAINER"
  DEV_CONTAINER[laravel-php]=$PHP_DEV_CONTAINER
}

container_running() {
  [[ $(sudo -n docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null || echo false) == true ]]
}

wait_php_http() {
  local deadline=$((SECONDS + 90))
  until curl --max-time 1 -fsS -o /dev/null "http://127.0.0.1:${PORT[laravel-php]}/up" 2>/dev/null; do
    container_running "$PHP_DEV_CONTAINER" || return 1
    ((SECONDS < deadline)) || return 1
    sleep 0.1
  done
}

php_probe() {
  local nonce=$1 timeout=$2 url status=0
  url="http://127.0.0.1:${PORT[laravel-php]}/api/v1/chirps"
  # Set the restore target in this shell. edit.py runs in a substitution,
  # which must not be the place that records the path.
  ACTIVE_EDIT_BACKUP="$RUN_TMP/php.original"
  ACTIVE_EDIT_HANDLER=$PHP_HANDLER
  python3 "$DX_DIR/edit.py" php "$PHP_HANDLER" "$nonce" >/dev/null
  wait_for_token "$url" "$nonce" "$timeout" || status=$?
  end_edit
  if ((status == 0)); then
    wait_for_no_token "$url" "$nonce" "$timeout" || return 1
  fi
  return "$status"
}

ensure_php_dev() {
  [[ -n $PHP_WATCHER ]] && return 0
  log "probing FrankenPHP --watch (untimed)"
  start_php_container yes
  if wait_php_http && php_probe "x-dx-preflight-${RUN_ID}" 45; then
    PHP_WATCHER=frankenphp-watch
    log "PHP watcher: frankenphp --watch"
    return 0
  fi
  log "FrankenPHP --watch did not surface the edit; starting the 20ms host poller"
  sudo -n docker logs --tail 40 "$PHP_DEV_CONTAINER" >"$RUN_TMP/php-watch-fail.log" 2>&1 || true
  sudo -n docker rm -f "$PHP_DEV_CONTAINER" >/dev/null 2>&1 || true
  end_edit
  start_php_container no
  wait_php_http || die "PHP dev server did not become ready"
  export PHP_HANDLER PHP_DEV_CONTAINER RUN_TMP WATCH_POLL_INTERVAL
  export -f php_poll_loop
  spawn_logged "$RUN_TMP/php-poll.log" bash -c php_poll_loop
  DEV_PID[laravel-php-poll]=$SPAWNED_PID
  php_probe "x-dx-preflight-${RUN_ID}" 45 ||
    die "PHP host poller did not surface the edit"
  PHP_WATCHER=poll-sha256-20ms
  log "PHP watcher: poll-sha256-20ms"
}

start_dev_server() {
  local target=$1
  local logfile="$RUN_TMP/$target-dev.log"
  local -a app_env=()
  case "$target" in
    laravel-rust)
      [[ -n ${DEV_PID[$target]:-} ]] && return 0
      mapfile -t app_env < <(native_env "$target")
      if [[ $RUST_WATCHER == cargo-watch ]]; then
        # Default process groups let cargo-watch kill the previous binary on
        # each change. The exit trap walks those child groups.
        spawn_logged "$logfile" env "${app_env[@]}" \
          bash -c "cd '$RUST_DIR' && exec cargo watch -x run"
      else
        export ROOT RUST_DIR RUST_HANDLER RUN_TMP WATCH_POLL_INTERVAL
        export -f rust_watch_loop
        spawn_logged /dev/null env "${app_env[@]}" bash -c rust_watch_loop
      fi
      DEV_PID[$target]=$SPAWNED_PID
      ;;
    laravel-php)
      ensure_php_dev
      return 0
      ;;
    lts-node | lts-bun | lts-deno)
      [[ -n ${DEV_PID[$target]:-} ]] && return 0
      local dest="$RUN_TMP/dev-$target"
      mapfile -t app_env < <(native_env "$target")
      case "$target" in
        lts-node)
          spawn_logged "$logfile" env "${app_env[@]}" \
            bash -c "cd '$dest' && exec node --watch app/main.ts serve"
          ;;
        lts-bun)
          spawn_logged "$logfile" env "${app_env[@]}" \
            bash -c "cd '$dest' && exec bun --hot app/main.ts serve"
          ;;
        lts-deno)
          spawn_logged "$logfile" env "${app_env[@]}" \
            bash -c "cd '$dest' && exec deno run --watch -A app/main.ts serve"
          ;;
      esac
      DEV_PID[$target]=$SPAWNED_PID
      ;;
  esac
  wait_http "http://127.0.0.1:${PORT[$target]}/up" 300 ||
    die "$target dev server did not become ready (see $logfile)"
}

stop_dev_servers() {
  kill_tracked_pids
  unset DEV_PID
  declare -gA DEV_PID=()
  local container
  for container in "$PHP_DEV_CONTAINER" "$PHP_LINT_CONTAINER"; do
    sudo -n docker rm -f "$container" >/dev/null 2>&1 || true
  done
  # Drop dev containers from the tracking list without forgetting MySQL.
  local -a kept=()
  if ((${#TRACKED_CONTAINERS[@]})); then
    for container in "${TRACKED_CONTAINERS[@]}"; do
      [[ $container == "$MYSQL_CONTAINER" ]] && kept+=("$container")
    done
  fi
  TRACKED_CONTAINERS=("${kept[@]}")
  sweep_our_processes
}

measure_one_edit() {
  local target=$1 run=$2
  local kind handler backup nonce url started ended value status=0
  kind=$(kind_of "$target")
  handler=$(edit_handler "$target")
  backup=$(edit_backup "$target")
  nonce="x-dx-${target}-${run}-${RUN_ID}"
  url="http://127.0.0.1:${PORT[$target]}/api/v1/chirps"
  ACTIVE_EDIT_BACKUP=$backup
  ACTIVE_EDIT_HANDLER=$handler
  started=$(python3 "$DX_DIR/edit.py" "$kind" "$handler" "$nonce")
  if ! wait_for_token "$url" "$nonce"; then
    status=1
  else
    ended=$(date +%s%N)
    value=$(elapsed_ms "$started" "$ended")
  fi
  end_edit
  ((status == 0)) || die "$target did not serve edit nonce $nonce (see diagnostics above)"
  wait_for_no_token "$url" "$nonce" ||
    die "$target did not reload the restored handler"
  printf '%s\n' "$value"
}

measure_edit_to_response() {
  local run target value
  local -a order=()
  log "measuring edit-to-response ($RUNS run(s); watcher detection is inside the timer)"
  for target in "${SELECTED[@]}"; do
    log "starting $target dev server"
    start_dev_server "$target"
  done
  for ((run = 1; run <= RUNS; run++)); do
    mapfile -t order < <(rotated_targets $((run - 1)) "${SELECTED[@]}")
    record_order edit_to_response_ms "$run" "${order[@]}"
    for target in "${order[@]}"; do
      value=$(measure_one_edit "$target" "$run")
      append_sample "$target" edit_to_response_ms "$value"
      log "$target edit sample $run: ${value} ms"
    done
  done
  finish_metric edit_to_response_ms
  stop_dev_servers
}

typecheck_command() {
  local target=$1
  case "$target" in
    laravel-rust)
      printf '%s\0' bash -c "cd '$RUST_DIR' && cargo check --locked"
      ;;
    laravel-php)
      printf '%s\0' sudo -n docker exec "$PHP_LINT_CONTAINER" \
        php -l /app/app/Http/Controllers/ChirpController.php
      ;;
    lts-node)
      printf '%s\0' bash -c "cd '$TS_DIR' && exec ${NODE_TSC}"
      ;;
    lts-bun)
      printf '%s\0' bash -c "cd '$TS_DIR' && exec ${BUN_TSC}"
      ;;
    lts-deno)
      printf '%s\0' bash -c "cd '$TS_DIR' && deno check app/main.ts"
      ;;
  esac
}

ensure_php_lint_container() {
  targets_match 'laravel-php' || return 0
  sudo -n docker rm -f "$PHP_LINT_CONTAINER" >/dev/null 2>&1 || true
  sudo -n docker run -d --name "$PHP_LINT_CONTAINER" \
    -v "$PHP_DIR/app/Http/Controllers:/app/app/Http/Controllers" \
    --entrypoint sleep "$PHP_IMAGE" infinity >"$RUN_TMP/php-lint.cid"
  track_container "$PHP_LINT_CONTAINER"
  sudo -n docker exec "$PHP_LINT_CONTAINER" php -v >"$RUN_TMP/php-lint-ready.log" 2>&1 ||
    die "PHP lint container did not start"
}

run_typecheck_once() {
  local target=$1 logfile=$2
  local -a command=()
  local item
  while IFS= read -r -d '' item; do command+=("$item"); done < <(typecheck_command "$target")
  "${command[@]}" >"$logfile" 2>&1
}

measure_typecheck() {
  local run target value nonce kind handler backup logfile
  local -a order=()
  log "measuring typecheck ($RUNS fresh edit(s) after one warm-up)"
  ensure_php_lint_container
  for target in "${SELECTED[@]}"; do
    kind=$(kind_of "$target")
    handler=$(case "$target" in
      laravel-rust) printf '%s' "$RUST_HANDLER" ;;
      laravel-php) printf '%s' "$PHP_HANDLER" ;;
      lts-*) printf '%s' "$TS_HANDLER" ;;
    esac)
    backup=$(edit_backup "$target")
    nonce="x-dx-${target}-warm-${RUN_ID}"
    logfile="$RUN_TMP/$target-typecheck.log"
    with_edit "$kind" "$handler" "$backup" "$nonce" \
      run_typecheck_once "$target" "$logfile" ||
      die "$target typecheck warm-up failed (see $logfile)"
  done
  for ((run = 1; run <= RUNS; run++)); do
    mapfile -t order < <(rotated_targets $((run - 1)) "${SELECTED[@]}")
    record_order typecheck_ms "$run" "${order[@]}"
    for target in "${order[@]}"; do
      kind=$(kind_of "$target")
      handler=$(case "$target" in
        laravel-rust) printf '%s' "$RUST_HANDLER" ;;
        laravel-php) printf '%s' "$PHP_HANDLER" ;;
        lts-*) printf '%s' "$TS_HANDLER" ;;
      esac)
      backup=$(edit_backup "$target")
      nonce="x-dx-${target}-tc${run}-${RUN_ID}"
      logfile="$RUN_TMP/$target-typecheck.log"
      # timed_command prints the duration. with_edit restores even if it fails.
      if ! value=$(with_edit "$kind" "$handler" "$backup" "$nonce" \
        timed_command "$logfile" run_typecheck_once "$target" "$logfile"); then
        die "$target typecheck failed (see $logfile)"
      fi
      append_sample "$target" typecheck_ms "$value"
      log "$target typecheck sample $run: ${value} ms"
    done
  done
  finish_metric typecheck_ms
  sudo -n docker rm -f "$PHP_LINT_CONTAINER" >/dev/null 2>&1 || true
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

stop_fresh() {
  if [[ -n ${FRESH_PID:-} ]]; then
    kill -TERM -- "-$FRESH_PID" 2>/dev/null || kill -TERM "$FRESH_PID" 2>/dev/null || true
    local i
    for ((i = 0; i < 30; i++)); do
      kill -0 "$FRESH_PID" 2>/dev/null || break
      sleep 0.1
    done
    kill -KILL -- "-$FRESH_PID" 2>/dev/null || true
    wait "$FRESH_PID" 2>/dev/null || true
    FRESH_PID=
  fi
  if [[ -n ${FRESH_CONTAINER:-} ]]; then
    sudo -n docker rm -f "$FRESH_CONTAINER" >/dev/null 2>&1 || true
    FRESH_CONTAINER=
  fi
}

measure_fresh_once() {
  local target=$1 run=$2
  local work="$RUN_TMP/fresh-$target-$run"
  local app="$work/app" cache="$work/cache" logfile="$RUN_TMP/$target-fresh-$run.log"
  local started ended status=0
  mkdir -p "$cache/composer-cache" "$cache/composer-home" "$cache/mask-composer" \
    "$cache/npm" "$cache/bun" "$cache/deno"
  fresh_copy "$target" "$app"
  local -a app_env=()
  mapfile -t app_env < <(native_env "$target")
  started=$(date +%s%N)
  case "$target" in
    laravel-rust)
      mkdir -p "$work/cargo-home" "$work/target"
      if ! (cd "$app" && env CARGO_HOME="$work/cargo-home" CARGO_TARGET_DIR="$work/target" \
        cargo build --locked) >"$logfile" 2>&1; then
        status=1
      else
        spawn_logged "$logfile.server" env "${app_env[@]}" \
          bash -c "cd '$app' && exec '$work/target/debug/chirper-laravel-rust'"
        FRESH_PID=$SPAWNED_PID
        wait_http "http://127.0.0.1:${PORT[$target]}/up" || status=1
      fi
      ;;
    laravel-php)
      local composer_name="ltsdx-${RUN_ID}-composer-$run"
      track_container "$composer_name"
      if ! sudo -n docker run --rm --name "$composer_name" \
        -v "$app:/app" \
        -v "$cache/composer-cache:/composer-cache" \
        -v "$cache/composer-home:/composer-home" \
        -v "$cache/mask-composer:/root/.cache/composer" \
        -e COMPOSER_HOME=/composer-home \
        -e COMPOSER_CACHE_DIR=/composer-cache \
        --entrypoint composer "$PHP_IMAGE" \
        install --prefer-dist --no-interaction --no-cache >"$logfile" 2>&1; then
        status=1
      else
        local -a docker_args=() item
        while IFS= read -r -d '' item; do docker_args+=("$item"); done < <(php_docker_args "$target")
        FRESH_CONTAINER="ltsdx-${RUN_ID}-php-fresh-$run"
        track_container "$FRESH_CONTAINER"
        sudo -n docker run -d --name "$FRESH_CONTAINER" "${docker_args[@]}" \
          -v "$app:/app" "$PHP_IMAGE" \
          octane:frankenphp --host=127.0.0.1 --port="${PORT[$target]}" \
          --workers=4 --admin-port="$PHP_ADMIN_PORT" --max-requests=1000000 \
          >"$logfile.cid" 2>&1 || status=1
        if ((status == 0)); then
          wait_http "http://127.0.0.1:${PORT[$target]}/up" || status=1
        fi
      fi
      ;;
    lts-node)
      if ! (cd "$app" && npm ci --cache "$cache/npm") >"$logfile" 2>&1; then
        status=1
      else
        spawn_logged "$logfile.server" env "${app_env[@]}" \
          bash -c "cd '$app' && exec node app/main.ts serve"
        FRESH_PID=$SPAWNED_PID
        wait_http "http://127.0.0.1:${PORT[$target]}/up" || status=1
      fi
      ;;
    lts-bun)
      if ! (cd "$app" && env BUN_INSTALL_CACHE_DIR="$cache/bun" \
        bun install --cache-dir "$cache/bun") >"$logfile" 2>&1; then
        status=1
      else
        spawn_logged "$logfile.server" env "${app_env[@]}" \
          bash -c "cd '$app' && exec bun app/main.ts serve"
        FRESH_PID=$SPAWNED_PID
        wait_http "http://127.0.0.1:${PORT[$target]}/up" || status=1
      fi
      ;;
    lts-deno)
      if ! (cd "$app" && env DENO_DIR="$cache/deno" \
        deno cache --node-modules-dir=auto app/main.ts) >"$logfile" 2>&1; then
        status=1
      else
        spawn_logged "$logfile.server" env "${app_env[@]}" \
          bash -c "cd '$app' && exec env DENO_DIR='$cache/deno' deno run --node-modules-dir=auto -A app/main.ts serve"
        FRESH_PID=$SPAWNED_PID
        wait_http "http://127.0.0.1:${PORT[$target]}/up" || status=1
      fi
      ;;
  esac
  ended=$(date +%s%N)
  stop_fresh
  [[ $target == laravel-php ]] && fix_container_ownership "$work"
  rm -rf "$work"
  ((status == 0)) || die "$target fresh setup failed (see $logfile)"
  elapsed_ms "$started" "$ended"
}

measure_fresh_setup() {
  local run target value
  local -a order=()
  log "measuring fresh setup ($RUNS run(s); install + build + first /up)"
  for ((run = 1; run <= RUNS; run++)); do
    mapfile -t order < <(rotated_targets $((run - 1)) "${SELECTED[@]}")
    record_order fresh_setup_ms "$run" "${order[@]}"
    for target in "${order[@]}"; do
      value=$(measure_fresh_once "$target" "$run")
      append_sample "$target" fresh_setup_ms "$value"
      log "$target fresh sample $run: ${value} ms"
    done
  done
  finish_metric fresh_setup_ms
}

write_meta() {
  {
    printf 'rust_watcher\t%s\n' "${RUST_WATCHER:-unused}"
    printf 'php_watcher\t%s\n' "${PHP_WATCHER:-unused}"
    printf 'bun_tsc\t%s\n' "$BUN_TSC"
    printf 'node_tsc\t%s\n' "$NODE_TSC"
  } >"$META_FILE"
}

write_results() {
  local timestamp result_file
  timestamp=$(date -u +%Y%m%dT%H%M%SZ)
  mkdir -p "$DX_DIR/results"
  result_file="$DX_DIR/results/$timestamp.json"
  write_meta
  python3 - "$RAW_FILE" "$result_file" "$RUNS" "$timestamp" "$ORDERS_FILE" "$META_FILE" <<'PY'
import json
from pathlib import Path
import platform
import sys

raw_file, result_file, runs, timestamp, orders_file, meta_file = sys.argv[1:]
meta = {}
for line in Path(meta_file).read_text().splitlines():
    if not line.strip():
        continue
    key, value = line.split("\t", 1)
    meta[key] = value

targets = {}
for line in Path(raw_file).read_text().splitlines():
    if not line.strip():
        continue
    target, metric, values = line.split("\t")
    samples = [float(value) for value in values.split()]
    ordered = sorted(samples)
    middle = len(ordered) // 2
    median = ordered[middle] if len(ordered) % 2 else (ordered[middle - 1] + ordered[middle]) / 2
    entry = targets.setdefault(target, {"metrics": {}, "samples": {}, "notes": []})
    entry["metrics"][metric] = round(median, 3)
    entry["samples"][metric] = samples

sample_orders = {}
for line in Path(orders_file).read_text().splitlines():
    if not line.strip():
        continue
    metric, run, order = line.split("\t")
    sample_orders.setdefault(metric, []).append(order.split())

rust_watcher = meta.get("rust_watcher", "unused")
php_watcher = meta.get("php_watcher", "unused")
node_tsc = meta.get("node_tsc", "node_modules/.bin/tsc --noEmit -p laravel-ts")
bun_tsc = meta.get("bun_tsc", "bun x --bun tsc --noEmit -p laravel-ts")

rust_dev = (
    "cargo watch -x run (cargo-watch default debounce 0.5s; install and the initial build are outside the timer)"
    if rust_watcher == "cargo-watch"
    else "host sha256 poll every 0.02s, then cargo build --locked and restart target/debug/chirper-laravel-rust"
)
php_dev = (
    "php artisan octane:frankenphp --workers=4 --watch (FrankenPHP native Caddy worker watcher; detection is inside the timer)"
    if php_watcher == "frankenphp-watch"
    else "host sha256 poll every 0.02s (same interval and mechanism as the Rust fallback), then php artisan octane:reload"
)

commands = {
    "laravel-rust": {
        "dev": rust_dev,
        "typecheck": "cargo check --locked",
        "fresh_setup": "CARGO_HOME=<empty> CARGO_TARGET_DIR=<empty> cargo build --locked; start debug binary until /up",
    },
    "laravel-php": {
        "dev": php_dev,
        "typecheck": "docker exec php -l app/Http/Controllers/ChirpController.php",
        "fresh_setup": "COMPOSER_HOME=<empty> COMPOSER_CACHE_DIR=<empty> composer install --prefer-dist --no-interaction --no-cache, with /root/.cache/composer masked; start Octane on FrankenPHP until /up",
    },
    "lts-node": {
        "dev": "node --watch app/main.ts serve",
        "typecheck": node_tsc,
        "fresh_setup": "npm ci --cache <empty>; node app/main.ts serve until /up",
    },
    "lts-bun": {
        "dev": "bun --hot app/main.ts serve",
        "typecheck": bun_tsc,
        "fresh_setup": "BUN_INSTALL_CACHE_DIR=<empty> bun install --cache-dir <empty>; bun app/main.ts serve until /up",
    },
    "lts-deno": {
        "dev": "deno run --watch -A app/main.ts serve",
        "typecheck": "cd laravel-ts && deno check app/main.ts",
        "fresh_setup": "DENO_DIR=<empty> deno cache --node-modules-dir=auto app/main.ts; deno run until /up",
    },
}
scopes = {
    "laravel-rust": "cargo check --locked rechecks the app crate against dependencies already checked by the untimed warm-up. It does not rebuild unchanged dependencies and does not produce a binary.",
    "laravel-php": "syntax lint only (no type checker configured). php -l parses ChirpController.php and does not load Laravel or the framework.",
    "lts-node": "The workspace tsc --noEmit project includes packages/framework/src and the app models, http, and routes. It typechecks the framework and the app.",
    "lts-bun": "Same tsc project as Node, executed with bun x --bun so the workspace TypeScript is used and none is downloaded. Bun has no native type checker.",
    "lts-deno": "deno check app/main.ts from laravel-ts checks that entrypoint and the app and framework modules it imports. The working directory lets Deno 2 see the package.json workspace.",
}
watchers = {
    "laravel-rust": rust_watcher,
    "laravel-php": php_watcher,
    "lts-node": "node --watch",
    "lts-bun": "bun --hot",
    "lts-deno": "deno --watch",
}
for target, entry in targets.items():
    entry["commands"] = commands[target]
    entry["watcher"] = watchers[target]
    entry["typecheck_scope"] = scopes[target]
    if target == "laravel-php":
        entry["typecheck_kind"] = "syntax-lint"
        entry["typecheck_label"] = "syntax lint only (no type checker configured)"
        entry["notes"].append("syntax lint only (no type checker configured)")
        entry["notes"].append("PHP runs in the FrankenPHP image. edit_to_response_ms includes watcher detection. typecheck_ms includes docker exec but not container creation. fresh_setup_ms includes composer install and the first boot, not the image build.")
    else:
        entry["typecheck_kind"] = "typecheck"
    if target == "lts-bun":
        entry["notes"].append("Bun has no native type checker; typecheck_ms uses the workspace TypeScript via bun x --bun.")
    if target.startswith("lts-"):
        entry["notes"].append("The dev server watches an isolated copy of laravel-ts so one runtime's edit does not wake the other two. node_modules is the shared workspace install.")

payload = {
    "schema_version": 2,
    "timestamp_utc": timestamp,
    "runs": int(runs),
    "host": {"platform": platform.platform(), "machine": platform.machine()},
    "ordering": {
        "method": "rotate",
        "description": "Sample k (1-based) uses the configured target order rotated left by k-1.",
    },
    "sample_orders": sample_orders,
    "edit": {
        "marker": "paginator path string in the /api/v1/chirps JSON body",
        "rust": 'Ok(Json(chirps.with_path("<nonce>")))',
        "php": "paginate(50)->withPath('<nonce>')",
        "typescript": 'json({ ...chirps.toJSON(), path: "<nonce>" })',
        "signatures": "unchanged",
    },
    "fresh_setup": {
        "definition": "dependency install + build + first /up",
        "excluded_from_timing": [
            "preinstalled toolchains (rustc/cargo, node, bun, deno)",
            "pre-pulled MySQL 8.4 image",
            "PHP runtime image (FrankenPHP, PHP, Composer) built before the timed samples",
        ],
        "caches": "Each sample uses a clean git archive and empty package and build caches. Composer uses --no-cache, a fresh COMPOSER_HOME and COMPOSER_CACHE_DIR, and an empty mount over /root/.cache/composer so the cache baked into the PHP image is hidden. The clean app mount hides vendor/ baked into the image.",
    },
    "watchers": {target: watchers[target] for target in targets},
    "targets": targets,
    "notes": [
        "All reported metrics are medians; raw samples are retained.",
        "fresh_setup_ms means dependency install + build + first /up. Toolchains and the pre-pulled MySQL and PHP images are excluded.",
        "Sample order rotates by one target each run. See sample_orders.",
        "The validation host may be noisy; use an otherwise idle host for reportable measurements.",
    ],
}
Path(result_file).write_text(json.dumps(payload, indent=2) + "\n")
print(result_file)
PY
}

start_mysql
build_php_image
install_cargo_watch
prepare_dev_dependencies
prepare_ts_copies
for target in "${SELECTED[@]}"; do
  migrate_target "$target"
done
measure_edit_to_response
measure_typecheck
measure_fresh_setup

cmp -s "$RUN_TMP/rust.original" "$RUST_HANDLER" || die "rust handler was not restored"
cmp -s "$RUN_TMP/php.original" "$PHP_HANDLER" || die "php handler was not restored"
cmp -s "$RUN_TMP/ts.original" "$TS_HANDLER" || die "typescript handler was not restored"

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
if targets_match 'laravel-php'; then
  printf '\n`laravel-php` typecheck_ms is syntax lint only (no type checker configured).\n'
fi
printf '\nWatchers: rust=%s php=%s\n' "${RUST_WATCHER:-unused}" "${PHP_WATCHER:-unused}"
printf 'Medians of %s run(s). Results: `%s`\n' "$RUNS" "$RESULT_FILE"
