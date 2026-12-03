// Renders the DX (inner-loop) infographic from a bench-local/dx results JSON: three bar charts, one per metric,
// each with its own axis, lower is better, sorted best first.
// Usage: node bench-local/infographic/render-dx.mjs bench-local/dx/results/<timestamp>.json [out.png]
import { Resvg } from "@resvg/resvg-js";
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const args = process.argv.slice(2);
const input = args.find((a) => a.endsWith(".json"));
if (!input) {
  console.error("usage: render-dx.mjs <dx results.json> [out.png]");
  process.exit(2);
}
const result = JSON.parse(readFileSync(input, "utf8"));

const APPS = [
  { app: "laravel-rust", name: "Rust", kind: "base" },
  { app: "laravel-php", name: "PHP", kind: "base" },
  { app: "lts-node", name: "Node", kind: "ts" },
  { app: "lts-bun", name: "Bun", kind: "ts" },
  { app: "lts-deno", name: "Deno", kind: "ts" },
];
const DATA = APPS.map((a) => {
  const t = result.targets?.[a.app] ?? {};
  return { ...a, ...t.metrics, lintOnly: t.typecheck_kind && t.typecheck_kind !== "typecheck" };
});

const W = 1600, H = 900;
const C = {
  surface: "#fcfcfb", ink: "#0b0b0b", ink2: "#52514e", muted: "#8a8984", grid: "#e7e6e2",
  ts: "#2a78d6", base: "#8f8d87",
};
const FONT = "Inter";
const esc = (s) => String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;");
const text = (x, y, s, { size = 20, weight = 400, fill = C.ink, anchor = "start" } = {}) =>
  `<text x="${x}" y="${y}" font-family="${FONT}" font-size="${size}" font-weight="${weight}" fill="${fill}" text-anchor="${anchor}">${esc(s)}</text>`;
function bar(x, y, w, h, fill) {
  const r = Math.min(4, w / 2, h / 2);
  return `<path d="M${x},${y} H${x + w - r} Q${x + w},${y} ${x + w},${y + r} V${y + h - r} Q${x + w},${y + h} ${x + w - r},${y + h} H${x} Z" fill="${fill}"/>`;
}
// 25 ms, 390 ms, 1.25 s, 11.8 s, 64 s
const fmt = (ms) => (ms < 1000 ? `${Math.round(ms)} ms` : ms < 10000 ? `${(ms / 1000).toFixed(2)} s` : `${(ms / 1000).toFixed(1)} s`);
const tickFmt = (ms) => (ms === 0 ? "0" : ms < 1000 ? `${ms} ms` : `${ms / 1000} s`);
function niceTicks(max) {
  const steps = [100, 250, 500, 1000, 2500, 5000, 10000, 20000, 25000, 50000];
  const step = steps.find((s) => max / s <= 4) ?? 50000;
  const top = Math.ceil(max / step) * step;
  return { top, ticks: Array.from({ length: top / step + 1 }, (_, i) => i * step) };
}

// TS_TYPECHECK_MS: one TypeScript typecheck number (e.g. TS 7 native tsc), replacing the per-runtime rows,
// since the type checker doesn't depend on which runtime later executes the code.
// Without the override, the TS rows collapse into one bar when every TS target ran the same checker
// (measure.sh uses the workspace tsc for all three; the median of their medians is shown).
const tsTargets = Object.entries(result.targets ?? {}).filter(([k]) => k.startsWith("lts-"));
const sameChecker = tsTargets.length > 0 && new Set(tsTargets.map(([, t]) => t.commands?.typecheck)).size === 1;
const tsMedians = tsTargets.map(([, t]) => t.metrics?.typecheck_ms).filter(Number.isFinite).sort((a, b) => a - b);
const tsTypecheck = Number(process.env.TS_TYPECHECK_MS ?? (sameChecker && tsMedians.length ? tsMedians[Math.floor(tsMedians.length / 2)] : NaN));
function rowsFor(key) {
  if (key === "typecheck_ms" && Number.isFinite(tsTypecheck)) {
    return [...DATA.filter((d) => d.kind === "base"), { name: "TS", kind: "ts", typecheck_ms: tsTypecheck }];
  }
  return DATA;
}

function panel({ x, y, w, title, note, key }) {
  const labelW = 86, plotX = x + labelW, plotW = w - labelW - 128;
  const rowH = 86, barH = 38, top = y + 96;
  const rows = rowsFor(key).filter((d) => Number.isFinite(d[key])).sort((a, b) => a[key] - b[key]);
  const { top: max, ticks } = niceTicks(Math.max(...rows.map((d) => d[key])));
  let out = text(x, y, title, { size: 28, weight: 700 }) + text(x, y + 34, note, { size: 17, fill: C.ink2 });
  const bottom = top + rowH * rows.length - (rowH - barH) + 14;
  for (const t of ticks) {
    const gx = plotX + (t / max) * plotW;
    out += `<line x1="${gx}" y1="${top - 14}" x2="${gx}" y2="${bottom}" stroke="${C.grid}" stroke-width="1"/>`;
    out += text(gx, bottom + 26, tickFmt(t), { size: 15, fill: C.muted, anchor: "middle" });
  }
  out += `<line x1="${plotX}" y1="${top - 14}" x2="${plotX}" y2="${bottom}" stroke="${C.ink2}" stroke-width="1.5"/>`;
  rows.forEach((d, i) => {
    const by = top + i * rowH, v = d[key];
    out += text(x, by + 26, d.name, { size: 22, weight: 600 });
    const bw = Math.max(3, (v / max) * plotW);
    const lint = key === "typecheck_ms" && d.lintOnly;
    out += lint
      ? `<rect x="${plotX}" y="${by}" width="${Math.max(bw, 6)}" height="${barH}" rx="3" fill="none" stroke="${C.base}" stroke-width="2" stroke-dasharray="5 4"/>`
      : bar(plotX, by, bw, barH, d.kind === "ts" ? C.ts : C.base);
    out += text(plotX + Math.max(bw, 6) + 10, by + 25, fmt(v), { size: 20, weight: 700 });
    if (lint) out += text(plotX + Math.max(bw, 6) + 10, by + 46, "syntax lint only", { size: 14, fill: C.muted });
  });
  return out;
}

const legend = (x, y) =>
  `<rect x="${x}" y="${y - 14}" width="18" height="18" rx="3" fill="${C.ts}"/>` +
  text(x + 28, y, "TypeScript port (Node · Bun · Deno)", { size: 19, fill: C.ink2 }) +
  `<rect x="${x + 380}" y="${y - 14}" width="18" height="18" rx="3" fill="${C.base}"/>` +
  text(x + 408, y, "Reference apps (Laravel Rust · Laravel PHP)", { size: 19, fill: C.ink2 });

const runs = result.runs ?? "?";
const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="${W}" height="${H}" viewBox="0 0 ${W} ${H}">
<rect width="${W}" height="${H}" fill="${C.surface}"/>
${text(64, 92, "Iterating on the same app: the dev & agent loop", { size: 44, weight: 800 })}
${text(64, 134, `Median of ${runs} runs · 8 cores · dev tooling, no release builds · lower is better`, { size: 22, fill: C.ink2 })}
${legend(64, 184)}
${panel({ x: 64, y: 262, w: 480, title: "Edit → new response", note: "save a handler change, server is updated", key: "edit_to_response_ms" })}
${panel({ x: 576, y: 262, w: 480, title: "Typecheck after edit", note: Number.isFinite(tsTypecheck) ? (process.env.TS_TYPECHECK_NOTE ?? "cargo check · tsc --noEmit (TS 7)") : "cargo check · tsc --noEmit · deno check", key: "typecheck_ms" })}
${panel({ x: 1088, y: 262, w: 480, title: "Fresh checkout → serving", note: "empty caches: install + build + first /up", key: "fresh_setup_ms" })}
${text(64, 836, `Watchers: cargo watch (Rust), FrankenPHP --watch (PHP), node --watch, bun --hot, deno --watch. ${Number.isFinite(tsTypecheck) ? "TS typecheck: TypeScript 7 native tsc, framework + app." : "tsc checks the framework + app; cargo check rechecks the app crate."}`, { size: 16, fill: C.muted })}
${text(64, 862, "Fresh setup includes registry downloads; toolchains and container images were pre-installed. One shared 8-core VM.", { size: 16, fill: C.muted })}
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
const out = args.find((a) => a.endsWith(".png")) ?? join(here, "laravel-ts-dx.png");
writeFileSync(out, png);
writeFileSync(out.replace(/\.png$/, ".svg"), svg);
console.log(out);
