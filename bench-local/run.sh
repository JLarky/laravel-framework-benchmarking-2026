#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
case ${1:-} in laravel-rust|laravel-php|lts-node|lts-bun|lts-deno) export TARGET=$1;; *) echo 'Expected an app service name' >&2; exit 2;; esac
case ${2:-} in ramp|steady) profile=$2;; *) echo 'Expected ramp or steady' >&2; exit 2;; esac
exec 9>.run.lock
flock -n 9 || { echo 'Another benchmark is running' >&2; exit 1; }
docker=(docker)
docker info >/dev/null 2>&1 || docker=(sudo -n docker)
files=(-f compose.yaml)
# MULTICORE=1 pins the app to CPUs 0-3 and moves MySQL, nginx and k6 off those cores.
# Unset, the 1-vCPU placement in compose.yaml is unchanged.
if [[ "${MULTICORE:-}" == "1" ]]; then files+=(-f compose.multicore.yaml); fi
dc=(env "TARGET=$TARGET" docker compose "${files[@]}" --profile ts)
if (( ${#docker[@]} > 1 )); then dc=(sudo -n "${dc[@]}"); fi
db=$TARGET-db
cleanup() { "${dc[@]}" stop edge "$TARGET" "$db" >/dev/null; }
trap cleanup EXIT
"${dc[@]}" up -d --wait "$db"
runtime=${TARGET#*-}
"${docker[@]}" build -f "$runtime.Dockerfile" -t "ltsbench-$runtime" ..
"${dc[@]}" run --rm --no-deps "$TARGET" migrate --force
# The app has to exist in Docker DNS before nginx loads a static upstream.
"${dc[@]}" up -d "$TARGET"
"${dc[@]}" up -d edge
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
# Fallback only. summarize.ts anchors the 10s windows on the earliest k6 sample: BusyBox
# `date` has no milliseconds, and this host timestamp is taken before the container starts.
date -u +%Y-%m-%dT%H:%M:%S.%3NZ > "$dir/start"
"${dc[@]}" run --rm --no-deps -T --user "$(id -u):$(id -g)" -v "$dir:/result" --entrypoint sh k6 -ec 'ulimit -n 65536; exec k6 "$@"' sh run --quiet --summary-mode full --summary-trend-stats 'med,p(95),p(99)' --out json=/result/samples.json.gz -e BASE_URL=http://edge -e PROFILE="$profile" -e SMOKE_DURATION="${SMOKE_DURATION:-}" /bench/workload.js | tee "$dir/summary.txt"
date -u +%Y-%m-%dT%H:%M:%S.%3NZ > "$dir/end"
touch "$dir/complete"
