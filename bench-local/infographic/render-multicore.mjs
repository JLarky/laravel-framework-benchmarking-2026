// Multi-core chart: throughput and total memory for Rust (tokio) vs Bun sharded with WEB_CONCURRENCY=N,
// both pinned to the same N cores. Data from the bun-multicore investigation (laravel-ts fc85918):
// 12 s per point, c=64, GET /api/v1/chirps?page=1..4, MySQL on cores 4-5, load generator on cores 6-7.
import { Resvg } from "@resvg/resvg-js";
import { writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const CORES = [1, 2, 4];
const SERIES = [
  { name: "Rust", sub: "tokio, 1 process", color: "#8f8d87", rps: [1280, 2175, 3468], mib: [27, 29, 30] },
  { name: "Bun", sub: "N processes, reusePort", color: "#2a78d6", rps: [1302, 2614, 4373], mib: [98, 226, 422] },
];

const W = 1600, H = 900;
const C = { surface: "#fcfcfb", ink: "#0b0b0b", ink2: "#52514e", muted: "#8a8984", grid: "#e7e6e2" };
const FONT = "Inter";
const esc = (s) => String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;");
const text = (x, y, s, { size = 20, weight = 400, fill = C.ink, anchor = "start" } = {}) =>
  `<text x="${x}" y="${y}" font-family="${FONT}" font-size="${size}" font-weight="${weight}" fill="${fill}" text-anchor="${anchor}">${esc(s)}</text>`;
// Vertical bar, square at the baseline, 4px rounded top.
function bar(x, y, w, h, fill) {
  const r = Math.min(4, w / 2, h / 2);
  return `<path d="M${x},${y + h} V${y + r} Q${x},${y} ${x + r},${y} H${x + w - r} Q${x + w},${y} ${x + w},${y + r} V${y + h} Z" fill="${fill}"/>`;
}

function panel({ x, y, w, h, title, note, key, max, ticks, fmt }) {
  let out = text(x, y, title, { size: 30, weight: 700 }) + text(x, y + 34, note, { size: 18, fill: C.ink2 });
  const px = x + 70, pw = w - 70, top = y + 80, ph = h - 140, base = top + ph;
  for (const t of ticks) {
    const gy = base - (t / max) * ph;
    out += `<line x1="${px}" y1="${gy}" x2="${px + pw}" y2="${gy}" stroke="${C.grid}" stroke-width="1"/>`;
    out += text(px - 12, gy + 5, fmt(t), { size: 15, fill: C.muted, anchor: "end" });
  }
  const groupW = pw / CORES.length, barW = 64, gap = 4;
  CORES.forEach((cores, i) => {
    const gx = px + i * groupW + (groupW - (barW * SERIES.length + gap)) / 2;
    SERIES.forEach((s, j) => {
      const v = s[key][i], bh = Math.max(3, (v / max) * ph), bx = gx + j * (barW + gap);
      out += bar(bx, base - bh, barW, bh, s.color);
      out += text(bx + barW / 2, base - bh - 10, fmt(v), { size: 17, weight: 700, fill: C.ink2, anchor: "middle" });
    });
    out += text(px + i * groupW + groupW / 2, base + 32, `${cores} core${cores > 1 ? "s" : ""}`, { size: 19, weight: 600, anchor: "middle" });
  });
  out += `<line x1="${px}" y1="${base}" x2="${px + pw}" y2="${base}" stroke="${C.ink2}" stroke-width="1.5"/>`;
  return out;
}

const legend = (x, y) => SERIES.map((s, i) => {
  const lx = x + i * 380;
  return `<rect x="${lx}" y="${y - 14}" width="18" height="18" rx="3" fill="${s.color}"/>` +
    text(lx + 28, y, s.name, { size: 19, weight: 700 }) + text(lx + 28 + s.name.length * 13 + 14, y, s.sub, { size: 19, fill: C.ink2 });
}).join("");

const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="${W}" height="${H}" viewBox="0 0 ${W} ${H}">
<rect width="${W}" height="${H}" fill="${C.surface}"/>
${text(64, 92, "Multi-core: sharded Bun vs Laravel Rust", { size: 44, weight: 800 })}
${text(64, 134, "Same chirper app (TS port 5.8k lines) · app pinned to N cores · feed endpoint, 64 concurrent · DB pool 20 total", { size: 22, fill: C.ink2 })}
${legend(64, 184)}
${panel({ x: 64, y: 262, w: 700, h: 520, title: "Throughput", note: "requests/s · higher is better", key: "rps", max: 5000, ticks: [0, 1000, 2000, 3000, 4000, 5000], fmt: (v) => v.toLocaleString("en-US") })}
${panel({ x: 836, y: 262, w: 700, h: 520, title: "Total memory (RSS)", note: "all processes, MiB · lower is better", key: "mib", max: 500, ticks: [0, 100, 200, 300, 400, 500], fmt: (v) => `${v}` })}
${text(64, 836, "Bun: WEB_CONCURRENCY=N processes with Bun.serve reusePort (Linux), DB pool split 20/N. Bun Workers instead of processes: 4,515 rps at 227 MiB on 4 cores.", { size: 16, fill: C.muted })}
${text(64, 862, "12 s per point after warm-up, 0 errors. MySQL on cores 4-5, load generator on 6-7, one shared 8-core VM. Short runs, not the k6 ramp.", { size: 16, fill: C.muted })}
</svg>`;

const here = dirname(fileURLToPath(import.meta.url));
const fonts = join(here, "node_modules/@expo-google-fonts/inter");
const png = new Resvg(svg, {
  font: { loadSystemFonts: false, defaultFontFamily: FONT, fontFiles: ["400Regular", "600SemiBold", "700Bold", "800ExtraBold"].map((w) => join(fonts, `Inter_${w}.ttf`)) },
  fitTo: { mode: "width", value: W },
}).render().asPng();
const out = join(here, "laravel-ts-multicore.png");
writeFileSync(out, png);
writeFileSync(out.replace(/\.png$/, ".svg"), svg);
console.log(out);
