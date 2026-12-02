#!/usr/bin/env bash
# Run the full local suite, one run at a time: steady for every app, then ramp for every app.
# Then summarize and render the infographic. Takes about 2.5 hours with the upstream profiles.
#
#   bench-local/run-all.sh                   # every app, both profiles
#   APPS="laravel-rust lts-bun" bench-local/run-all.sh
#   PROFILES=ramp bench-local/run-all.sh
#
# Keep the host quiet while it runs. Stop other containers, and don't run builds or
# summarize.ts at the same time: every app is pinned to one core, and any other CPU load skews results.
set -uo pipefail
cd "$(dirname "$0")/.."
APPS=${APPS:-"laravel-rust laravel-php lts-node lts-bun lts-deno"}
PROFILES=${PROFILES:-"steady ramp"}
docker=(docker); docker info >/dev/null 2>&1 || docker=(sudo -n docker)

for profile in $PROFILES; do
  for app in $APPS; do
    dst=bench-local/results/$app
    mkdir -p "$dst"
    for attempt in 1 2; do
      echo "$profile $app attempt $attempt $(uptime)" | tee -a "$dst/host-load.txt"
      bench-local/run.sh "$app" "$profile" > "$dst/$profile-run.log" 2>&1 &
      pid=$!
      # Sample app CPU (of its 1 vCPU) every 25 s to show whether it hit its ceiling.
      while kill -0 "$pid" 2>/dev/null; do
        v=$("${docker[@]}" stats --no-stream --format '{{.CPUPerc}}' "ltsbench-$app-1" 2>/dev/null)
        [[ -n $v ]] && echo "$(date -u +%FT%TZ) $v" >> "$dst/$profile-cpu.txt"
        sleep 25
      done
      wait "$pid" && break
      echo "exit $? (attempt $attempt)" | tee -a "$dst/host-load.txt"
    done
  done
done

node bench-local/summarize.ts | tee bench-local/results/SUMMARY.md
if [[ -d bench-local/infographic/node_modules ]]; then
  node bench-local/infographic/render.mjs bench-local/results/SUMMARY.md bench-local/results/laravel-ts-bench.png
fi
