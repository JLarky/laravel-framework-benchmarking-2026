// Renders the laravel-ts benchmark infographic to PNG + SVG: two bar charts, one per measure, never a shared axis.
// Usage:
//   node bench-local/summarize.ts > bench-local/results/SUMMARY.md
//   node bench-local/infographic/render.mjs bench-local/results/SUMMARY.md [more-summaries.md ...] [out.png]
// For each app, it takes the latest full-length (non-smoke) run of each profile across all the summaries given.
// SUBTITLE overrides the subtitle line.
import { Resvg } from "@resvg/resvg-js";
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const APPS = [
  // kind: ts = the TypeScript port, base = a reference app
  { app: "laravel-rust", name: "Rust", sub: "laravel-rust", kind: "base" },
  { app: "lts-bun", name: "Bun", sub: "TS port", kind: "ts" },
  { app: "lts-deno", name: "Deno", sub: "TS port", kind: "ts" },
  { app: "lts-node", name: "Node", sub: "TS port", kind: "ts" },
  { app: "laravel-php", name: "PHP", sub: "Laravel 13 · Octane", kind: "base" },
];
const RAMP_MAX_RPS = 2000; // k6/benchmark.js ramp endRps
const args = process.argv.slice(2);
const summaryPaths = args.filter((a) => a.endsWith(".md"));
const outArg = args.find((a) => a.endsWith(".png"));
if (!summaryPaths.length) {
  console.error("usage: render.mjs <summarize.ts output.md>... [out.png]");
  process.exit(2);
}

// Parse "### <app> · <profile>" sections and their markdown tables.
const latest = {};
let section;
for (const line of summaryPaths.flatMap((p) => readFileSync(p, "utf8").split("\n"))) {
  const h = line.match(/^### (\S+) · (\S+)/);
  if (h) { section = `${h[1]}|${h[2]}`; continue; }
  const cells = line.split("|").slice(1, -1).map((c) => c.trim());
  if (!section || cells.length < 4 || !/^\d{8}T\d{6}Z$/.test(cells[0]) || cells[1] !== "default") continue;
  const prev = latest[section];
  if (!prev || cells[0] > prev.run) latest[section] = { run: cells[0], rps: Number(cells[2]), p50: Number(cells[3]) };
}
const DATA = APPS.map((a) => {
  const ramp = latest[`${a.app}|ramp`], steady = latest[`${a.app}|steady`];
  const rps = ramp && Number.isFinite(ramp.rps) ? Math.round(ramp.rps) : null;
  return { ...a, rps, capped: rps != null && rps >= RAMP_MAX_RPS * 0.98, p50: steady && Number.isFinite(steady.p50) ? steady.p50 : null };
});
const capped = DATA.filter((d) => d.capped).map((d) => d.name);

const W = 1600, H = 900;
const C = {
  surface: "#fcfcfb", ink: "#0b0b0b", ink2: "#52514e", muted: "#8a8984", grid: "#e7e6e2",
  ts: "#2a78d6", base: "#8f8d87",
};
const FONT = "Inter";
const esc = (s) => String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;");

function text(x, y, s, { size = 20, weight = 400, fill = C.ink, anchor = "start" } = {}) {
  return `<text x="${x}" y="${y}" font-family="${FONT}" font-size="${size}" font-weight="${weight}" fill="${fill}" text-anchor="${anchor}">${esc(s)}</text>`;
}

// Horizontal bar, square at the baseline, 4px rounded data end.
function bar(x, y, w, h, fill) {
  const r = Math.min(4, w / 2, h / 2);
  return `<path d="M${x},${y} H${x + w - r} Q${x + w},${y} ${x + w},${y + r} V${y + h - r} Q${x + w},${y + h} ${x + w - r},${y + h} H${x} Z" fill="${fill}"/>`;
}

function panel({ x, y, w, title, note, key, max, ticks, fmt, unit, desc = false }) {
  const labelW = 190, plotX = x + labelW, plotW = w - labelW - 150;
  const rowH = 86, barH = 38, top = y + 96;
  let out = text(x, y, title, { size: 30, weight: 700 });
  out += text(x, y + 36, note, { size: 19, fill: C.ink2 });
  const bottom = top + rowH * DATA.length - (rowH - barH) + 14;
  for (const t of ticks) {
    const gx = plotX + (t / max) * plotW;
    out += `<line x1="${gx}" y1="${top - 14}" x2="${gx}" y2="${bottom}" stroke="${C.grid}" stroke-width="1"/>`;
    out += text(gx, bottom + 26, fmt(t), { size: 16, fill: C.muted, anchor: "middle" });
  }
  out += `<line x1="${plotX}" y1="${top - 14}" x2="${plotX}" y2="${bottom}" stroke="${C.ink2}" stroke-width="1.5"/>`;
  [...DATA].sort((a, b) => (a[key] ?? Infinity) * (desc ? -1 : 1) - (b[key] ?? Infinity) * (desc ? -1 : 1) || 0).forEach((d, i) => {
    const by = top + i * rowH;
    out += text(x, by + 17, d.name, { size: 24, weight: 600 });
    out += text(x, by + 40, d.sub, { size: 15, fill: C.muted });
    const v = d[key];
    if (v == null) {
      out += `<rect x="${plotX}" y="${by}" width="${plotW * 0.18}" height="${barH}" rx="4" fill="none" stroke="${C.ts}" stroke-width="2" stroke-dasharray="6 5"/>`;
      out += text(plotX + plotW * 0.18 + 12, by + 24, "running…", { size: 19, fill: C.muted });
      return;
    }
    const bw = Math.max(3, (v / max) * plotW);
    out += bar(plotX, by, bw, barH, d.kind === "ts" ? C.ts : C.base);
    const label = `${d.capped && key === "rps" ? "≥ " : ""}${fmt(v)}${unit}`;
    out += text(plotX + bw + 12, by + 25, label, { size: 22, weight: 700 });
  });
  return out;
}

const legend = (x, y) =>
  `<rect x="${x}" y="${y - 14}" width="18" height="18" rx="3" fill="${C.ts}"/>` +
  text(x + 28, y, "TypeScript port (Node · Bun · Deno)", { size: 19, fill: C.ink2 }) +
  `<rect x="${x + 380}" y="${y - 14}" width="18" height="18" rx="3" fill="${C.base}"/>` +
  text(x + 408, y, "Reference apps (Laravel Rust · Laravel PHP)", { size: 19, fill: C.ink2 });

const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="${W}" height="${H}" viewBox="0 0 ${W} ${H}">
<rect width="${W}" height="${H}" fill="${C.surface}"/>
${text(64, 92, "Laravel for Rust, ported to TypeScript by AI agents", { size: 44, weight: 800 })}
${text(64, 134, process.env.SUBTITLE ?? "Same chirper app, same k6 workload · 1 vCPU / 4 GiB per app · MySQL 8.4", { size: 22, fill: C.ink2 })}
${legend(64, 184)}
${panel({ x: 64, y: 262, w: 720, title: "Peak throughput", note: "best 10 s window, ramp 1→2000 req/s · higher is better",
  key: "rps", desc: true, max: 2000, ticks: [0, 500, 1000, 1500, 2000], fmt: (v) => v.toLocaleString("en-US"), unit: " rps" })}
${panel({ x: 832, y: 262, w: 720, title: "Median latency", note: "p50 at a steady 50 req/s · lower is better",
  key: "p50", max: 20, ticks: [0, 5, 10, 15, 20], fmt: (v) => (Number.isInteger(v) ? String(v) : v.toFixed(1)), unit: " ms" })}
${text(64, 860, `Preliminary: single runs on one shared 8-core VM, local nginx edge, not Laravel Cloud.${capped.length ? ` ${capped.join(" and ")} hit the ${RAMP_MAX_RPS.toLocaleString("en-US")} rps test ceiling.` : ""}`, { size: 17, fill: C.muted })}
</svg>`;

const here = dirname(fileURLToPath(import.meta.url));
const fonts = join(here, "node_modules/@expo-google-fonts/inter");
const png = new Resvg(svg, {
  font: {
    loadSystemFonts: false, defaultFontFamily: FONT,
    fontFiles: ["400Regular", "600SemiBold", "700Bold", "800ExtraBold"].map((w) => join(fonts, `Inter_${w}.ttf`)),
  },
  fitTo: { mode: "width", value: W },
}).render().asPng();
const out = outArg ?? join(here, "laravel-ts-bench.png");
writeFileSync(out, png);
writeFileSync(out.replace(/\.png$/, ".svg"), svg);
console.log(out);
