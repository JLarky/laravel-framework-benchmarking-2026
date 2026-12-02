#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
case ${1:-} in laravel-rust|laravel-php|lts-node|lts-bun|lts-deno) export TARGET=$1;; *) echo 'Expected an app service name' >&2; exit 2;; esac
case ${2:-} in ramp|steady) profile=$2;; *) echo 'Expected ramp or steady' >&2; exit 2;; esac
exec 9>.run.lock
flock -n 9 || { echo 'Another benchmark is running' >&2; exit 1; }
docker=(docker)
docker info >/dev/null 2>&1 || docker=(sudo -n docker)
dc=(env "TARGET=$TARGET" docker compose --profile ts)
if (( ${#docker[@]} > 1 )); then dc=(sudo -n "${dc[@]}"); fi
db=$TARGET-db
cleanup() { "${dc[@]}" stop edge "$TARGET" "$db" >/dev/null; }
trap cleanup EXIT
"${dc[@]}" up -d --wait "$db"
runtime=${TARGET#*-}
"${docker[@]}" build -f "$runtime.Dockerfile" -t "ltsbench-$runtime" ..
"${dc[@]}" run --rm --no-deps "$TARGET" migrate --force
"${dc[@]}" up -d "$TARGET" edge
ready=false
for ((i=0;i<90;i++)); do
  if "${dc[@]}" exec -T edge wget -q -O /dev/null http://edge/up; then ready=true; break; fi
  sleep 1
done
$ready || { "${dc[@]}" logs "$TARGET" edge; exit 1; }
counts=$("${dc[@]}" exec -T "$db" mysql -uchirper -plocalbench chirper -BN -e 'SELECT (SELECT COUNT(*) FROM authors), (SELECT COUNT(*) FROM chirps)')
[[ $counts == $'10\t200' ]] || { echo "Unexpected fixture: $counts" >&2; exit 1; }
dir="$PWD/results/$TARGET/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$dir"
printf '%s\n' "$profile" > "$dir/profile"
printf '%s\n' "${SMOKE_DURATION:-default}" > "$dir/duration"
# Record the start on the host with GNU date: BusyBox `date` inside the k6 image can't emit
# milliseconds, and a whole-second start would skew the 10-second "best window" bucketing.
date -u +%Y-%m-%dT%H:%M:%S.%3NZ > "$dir/start"
"${dc[@]}" run --rm --no-deps -T --user "$(id -u):$(id -g)" -v "$dir:/result" --entrypoint sh k6 -ec 'ulimit -n 65536 || true; exec k6 "$@"' sh run --quiet --summary-mode full --summary-trend-stats 'med,p(95),p(99)' --out json=/result/samples.json.gz -e BASE_URL=http://edge -e PROFILE="$profile" -e SMOKE_DURATION="${SMOKE_DURATION:-}" /bench/workload.js | tee "$dir/summary.txt"
date -u +%Y-%m-%dT%H:%M:%S.%3NZ > "$dir/end"
touch "$dir/complete"
