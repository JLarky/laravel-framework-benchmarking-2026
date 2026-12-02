// Uses the Node-compatible standard library shared by all three runtimes.
import {
  createReadStream,
  existsSync,
  readdirSync,
  readFileSync,
} from "node:fs";
import { createGunzip } from "node:zlib";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("./results/", import.meta.url));
const read = (dir: string, name: string) =>
  readFileSync(dir + "/" + name, "utf8").trim();

// k6's sample clock has milliseconds. A `start` file written by BusyBox `date` does not, and
// aligning the 10s grid to that truncated instant pulls the best window upward.
async function earliestSample(dir: string): Promise<number | undefined> {
  const lines = createInterface({
    input: createReadStream(dir + "/samples.json.gz").pipe(createGunzip()),
  });
  let earliest: number | undefined;
  for await (const line of lines) {
    if (!line) continue;
    let row: { type?: string; data?: { time?: string } };
    try {
      row = JSON.parse(line);
    } catch {
      continue;
    }
    if (row.type !== "Point" || !row.data?.time) continue;
    const time = Date.parse(row.data.time);
    if (!Number.isFinite(time)) continue;
    if (earliest === undefined || time < earliest) earliest = time;
  }
  return earliest;
}
function bucket() {
  return {
    ok: 0,
    errors: 0,
    latency: [] as number[],
    drops: 0,
    checksFailed: 0,
  };
}

for (const app of readdirSync(root, { withFileTypes: true }).filter((e) => e.isDirectory()).map((e) => e.name).sort()) {
  for (const profile of ["steady", "ramp"]) {
    const rows: string[] = [];
    for (const stamp of readdirSync(root + app).sort()) {
      const dir = root + app + "/" + stamp;
      if (!existsSync(dir + "/complete") || read(dir, "profile") !== profile) {
        continue;
      }
      const windows = new Map<number, ReturnType<typeof bucket>>();
      const start = (await earliestSample(dir)) ?? Date.parse(read(dir, "start"));
      let failures = 0, requests = 0, drops = 0, checksFailed = 0;
      const lines = createInterface({
        input: createReadStream(dir + "/samples.json.gz").pipe(createGunzip()),
      });
      for await (const line of lines) {
        const { type, metric, data } = JSON.parse(line);
        if (type !== "Point") continue;
        const index = Math.floor((Date.parse(data.time) - start) / 10000);
        if (!windows.has(index)) windows.set(index, bucket());
        const w = windows.get(index)!;
        if (metric === "dropped_iterations") {
          drops += data.value;
          w.drops += data.value;
        }
        if (data.tags?.phase !== "load") continue;
        if (metric === "http_req_duration") w.latency.push(data.value);
        if (metric === "checks" && !data.value) {
          checksFailed++;
          w.checksFailed++;
        }
        if (metric === "http_req_failed") {
          requests++;
          failures += data.value;
          w.errors += data.value;
          w.ok += 1 - data.value;
        }
      }
      const end = Date.parse(read(dir, "end"));
      const candidates = [...windows].filter(([i, w]) =>
        i >= 0 && start + (i + 1) * 10000 <= end &&
        w.latency.length && (profile !== "ramp" || !w.errors)
      );
      candidates.sort(([i, a], [j, b]) => b.ok - a.ok || i - j);
      const best = candidates[0]?.[1];
      const sorted = best?.latency.sort((a, b) => a - b);
      const quantile = (p: number) => {
        if (!sorted) return "—";
        const x = (sorted.length - 1) * p, lo = Math.floor(x);
        return (sorted[lo] + (x - lo) * (sorted[Math.ceil(x)] - sorted[lo]))
          .toFixed(2);
      };
      rows.push(
        [
          stamp,
          read(dir, "duration"),
          best ? (best.ok / 10).toFixed(1) : "—",
          quantile(.5),
          quantile(.95),
          quantile(.99),
          requests ? (100 * failures / requests).toFixed(2) : "—",
          drops,
          checksFailed,
          best?.drops ?? "—",
          best?.checksFailed ?? "—",
        ].join(" | "),
      );
    }
    if (rows.length) {
      console.log(
        `### ${app} · ${profile}\n\n| Run | Duration | Successful RPS | p50 ms | p95 ms | p99 ms | HTTP error % | Drops | Failed checks | Window drops | Window failed checks |\n|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|\n` +
          rows.map((row) => "| " + row + " |").join("\n") + "\n",
      );
    }
  }
}
