// Line chart: peak ramp throughput per runtime as the TS port grew. Not committed; one-off for the tweet.
import { Resvg } from "@resvg/resvg-js";
import { writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const STAGES = [
  { label: "Initial port", sub: "1.8k lines" },
  { label: "+ kernel, middleware, router", sub: "3.7k lines" },
  { label: "+ per-query DB work", sub: "4.9k lines" },
  { label: "+ context, container, extractors", sub: "5.8k lines" },
];
// Where a stage had two runs, the mean is used. Bun's first point hit the 2,000 rps test ceiling.
const SERIES = [
  { name: "Rust", sub: "control", color: "#8f8d87", values: [1434, 1424, 1424, 1391], dash: "8 6" },
  { name: "Bun", color: "#2a78d6", values: [1980, 1809, 1392, 1325], capped: [true, false, false, false] },
  { name: "Deno", color: "#1baf7a", values: [1809, 1642, 1407, 1290] },
  { name: "Node", color: "#eb6834", values: [1141, 1058, 909, 992] },
];

const W = 1600, H = 900;
const C = { surface: "#fcfcfb", ink: "#0b0b0b", ink2: "#52514e", muted: "#8a8984", grid: "#e7e6e2" };
const FONT = "Inter";
const esc = (s) => String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;");
const text = (x, y, s, { size = 20, weight = 400, fill = C.ink, anchor = "start" } = {}) =>
  `<text x="${x}" y="${y}" font-family="${FONT}" font-size="${size}" font-weight="${weight}" fill="${fill}" text-anchor="${anchor}">${esc(s)}</text>`;

const plot = { x: 150, y: 230, w: 1080, h: 500 };
const yMin = 800, yMax = 2100;
const px = (i) => plot.x + 60 + (i * (plot.w - 120)) / (STAGES.length - 1);
const py = (v) => plot.y + plot.h - ((v - yMin) / (yMax - yMin)) * plot.h;

let body = "";
for (let v = 800; v <= 2000; v += 200) {
  body += `<line x1="${plot.x}" y1="${py(v)}" x2="${plot.x + plot.w}" y2="${py(v)}" stroke="${C.grid}" stroke-width="1"/>`;
  body += text(plot.x - 14, py(v) + 6, v.toLocaleString("en-US"), { size: 16, fill: C.muted, anchor: "end" });
}
body += text(plot.x - 14, plot.y - 22, "peak rps", { size: 16, fill: C.muted, anchor: "end" });
// The k6 ramp tops out at 2,000 rps; anything at the line is a lower bound.
body += `<line x1="${plot.x}" y1="${py(2000)}" x2="${plot.x + plot.w}" y2="${py(2000)}" stroke="${C.muted}" stroke-width="1.5" stroke-dasharray="3 4"/>`;
body += text(plot.x + plot.w, py(2000) - 10, "test ceiling (2,000 rps)", { size: 15, fill: C.muted, anchor: "end" });

STAGES.forEach((s, i) => {
  body += text(px(i), plot.y + plot.h + 40, s.label, { size: 19, weight: 600, anchor: "middle" });
  body += text(px(i), plot.y + plot.h + 64, s.sub, { size: 16, fill: C.muted, anchor: "middle" });
});

// Lines first, then markers on top, then direct labels at the right end and values at each point.
for (const s of SERIES) {
  const pts = s.values.map((v, i) => `${px(i)},${py(v)}`).join(" ");
  body += `<polyline points="${pts}" fill="none" stroke="${s.color}" stroke-width="3" stroke-linejoin="round" stroke-linecap="round"${s.dash ? ` stroke-dasharray="${s.dash}"` : ""}/>`;
}
for (const s of SERIES) {
  s.values.forEach((v, i) => {
    const open = s.capped?.[i];
    body += `<circle cx="${px(i)}" cy="${py(v)}" r="7" fill="${open ? C.surface : s.color}" stroke="${open ? s.color : C.surface}" stroke-width="${open ? 3 : 2}"/>`;
  });
}
// Value labels: above the point, except where lines crowd (Deno/Bun/Rust at the last stage).
const valueOffsets = { Rust: [-16, -16, -16, null], Bun: [-16, -16, 52, null], Deno: [-16, 32, 32, null], Node: [30, 30, 30, null] };
for (const s of SERIES) {
  s.values.forEach((v, i) => {
    if (valueOffsets[s.name][i] === null) return;
    const crowded = i === 2 && (s.name === "Bun" || s.name === "Deno");
    const label = `${crowded ? s.name + " " : ""}${s.capped?.[i] ? "≥ " : ""}${v.toLocaleString("en-US")}`;
    body += text(px(i), py(v) + valueOffsets[s.name][i], label, { size: 17, weight: 700, fill: C.ink2, anchor: "middle" });
  });
}
// End labels carry the final value; ordered by value and pushed at least 34 px apart so they never overlap.
const ends = SERIES.map((s) => ({ s, y: py(s.values.at(-1)) })).sort((a, b) => a.y - b.y);
for (let i = 1; i < ends.length; i++) ends[i].y = Math.max(ends[i].y, ends[i - 1].y + 34);
const shift = Math.max(0, ends.at(-1).y - (plot.y + plot.h));
const center = ends.slice(0, 3).reduce((a, e) => a + py(e.s.values.at(-1)), 0) / 3 - (ends[0].y + ends[2].y) / 2;
for (const e of ends.slice(0, 3)) e.y += center;
for (const { s, y } of ends) {
  const x = px(STAGES.length - 1) + 40, last = s.values.at(-1);
  body += `<line x1="${px(STAGES.length - 1) + 10}" y1="${py(last)}" x2="${x - 4}" y2="${y}" stroke="${s.color}" stroke-width="1.5"/>`;
  body += `<rect x="${x}" y="${y - 9}" width="16" height="16" rx="3" fill="${s.color}"/>`;
  body += text(x + 26, y + 6, s.name, { size: 21, weight: 700 });
  body += text(x + 94, y + 6, last.toLocaleString("en-US"), { size: 21, weight: 700, fill: C.ink2 });
  if (s.sub) body += text(x + 168, y + 6, s.sub, { size: 15, fill: C.muted });
}

const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="${W}" height="${H}" viewBox="0 0 ${W} ${H}">
<rect width="${W}" height="${H}" fill="${C.surface}"/>
${text(64, 92, "As the TS port grew, it converged on Rust", { size: 44, weight: 800 })}
${text(64, 134, "Peak throughput (best 10 s window of the 1→2,000 req/s ramp) · 1 vCPU per app · Laravel Rust as the control", { size: 22, fill: C.ink2 })}
${body}
${text(64, 836, "Each step ports more of what Laravel Rust does per request. Repeat runs vary about ±3%; the last Rust point is the mean of two runs (1,359 and 1,424).", { size: 16, fill: C.muted })}
${text(64, 862, "Open circle = hit the 2,000 rps test ceiling, so the real peak is higher. 1 vCPU per app on one shared 8-core VM.", { size: 16, fill: C.muted })}
</svg>`;

const here = dirname(fileURLToPath(import.meta.url));
const fonts = join(here, "node_modules/@expo-google-fonts/inter");
const png = new Resvg(svg, {
  font: { loadSystemFonts: false, defaultFontFamily: FONT, fontFiles: ["400Regular", "600SemiBold", "700Bold", "800ExtraBold"].map((w) => join(fonts, `Inter_${w}.ttf`)) },
  fitTo: { mode: "width", value: W },
}).render().asPng();
const out = join(here, "laravel-ts-trend.png");
writeFileSync(out, png);
console.log(out);
