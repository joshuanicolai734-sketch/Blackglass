// Portable test vectors for the app tools spec's first build: plates, warm-up and the rest timer (README.md in this
// folder, "Keeping the app and the website in step", point 2). It writes vectors.json from the website's maths in
// lib/tools/, so a port in any language can check itself against one file instead of reading TypeScript tests.
//
// Synthetic numbers only. Run from the repository root:
//   node --experimental-strip-types --no-warnings --import ./tests/ts-resolve.mjs studio/experiments/app-tools-spec/vectors.mjs
//   node --experimental-strip-types --no-warnings --import ./tests/ts-resolve.mjs studio/experiments/app-tools-spec/vectors.mjs --check
// --check writes nothing. It fails if vectors.json differs from what lib/tools/ gives now, or if the spec's worked
// example no longer holds; `pnpm check:tools` runs it. Change lib/tools/, re-run without --check, and review the diff.
import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { BARS, COLLAR_KG, MAX_KG, PLATE_SETS, nearestLoadable, plateLoading } from "../../../lib/tools/plates.ts";
import { warmup } from "../../../lib/tools/warmup.ts";
import {
  ANNOUNCE_AT, MAX_SECONDS, MIN_SECONDS, PRESETS, adjust, clampSeconds, clock, idle, left, pause, remaining, spoken, start,
} from "../../../lib/tools/timer.ts";

const OUT = fileURLToPath(new URL("./vectors.json", import.meta.url));

// ---- Plates -------------------------------------------------------------------------------------------------------
const loading = (l) => (l ? { total: l.total, perSide: l.perSide.map((p) => ({ kg: p.kg, count: p.count })) } : null);
const platesCase = (name, target, bar = 20, plateSet = "standard", collars = false) => {
  const r = plateLoading(target, bar, plateSet, collars);
  const expect = r.ok
    ? { ok: true, exact: r.exact, empty: r.empty, loading: loading(r.loading), below: loading(r.below), above: loading(r.above) }
    : { ok: false, error: r.error };
  return { name, input: { target, bar, plateSet, collars }, expect };
};
const plates = [
  platesCase("spec table: working set 100 kg", 100),
  platesCase("spec table: 101 kg can't be made", 101),
  platesCase("small plates, no drift", 142.5),
  platesCase("empty bar", 20),
  platesCase("collars take 2.5 kg a side", 62.5, 20, "standard", true),
  platesCase("fractional plates", 60.5, 20, "fractional"),
  platesCase("fractional, between loads", 60.6, 20, "fractional"),
  platesCase("15 kg bar", 55, 15),
  platesCase("10 kg bar, home plates", 47.5, 10, "home"),
  platesCase("home plates", 50, 20, "home"),
  platesCase("home plates, between loads", 51, 20, "home"),
  platesCase("maximum load", MAX_KG),
  platesCase("maximum load, between loads", 499, 20),
  platesCase("over the maximum", 501),
  platesCase("lighter than the empty bar", 10),
  platesCase("lighter than bar and collars", 22.5, 20, "standard", true),
  platesCase("zero", 0),
  platesCase("negative", -5),
];

const nearestCase = (name, kg, bar = 20, plateSet = "standard", collars = false) =>
  ({ name, input: { kg, bar, plateSet, collars }, expect: loading(nearestLoadable(kg, bar, plateSet, collars)) });
const nearest = [
  nearestCase("rounds down", 51.2),
  nearestCase("rounds up", 51.3),
  nearestCase("a tie goes to the lighter", 51.25),
  nearestCase("never below the empty bar", 10),
  nearestCase("home plates", 33, 20, "home"),
  nearestCase("with collars", 40, 20, "standard", true),
];

// ---- Warm-up ------------------------------------------------------------------------------------------------------
const warmupCase = (name, work, workReps = 5, bar = 20, plateSet = "standard") => {
  const r = warmup(work, workReps, bar, plateSet);
  const expect = r.ok
    ? {
        ok: true,
        sets: r.sets.map((s) => ({
          load: s.load, reps: s.reps, percent: s.percent, bar: s.bar, perSide: s.perSide.map((p) => ({ kg: p.kg, count: p.count })),
        })),
      }
    : { ok: false, error: r.error };
  return { name, input: { work, workReps, bar, plateSet }, expect };
};
const warmups = [
  warmupCase("spec table: 100 kg × 5", 100, 5),
  warmupCase("heavy, 5 reps", 140, 5),
  warmupCase("8 reps: no top single", 140, 8),
  warmupCase("light work", 40, 5),
  warmupCase("steps that round onto the bar are dropped", 22.5, 5),
  warmupCase("15 kg bar, home plates", 60, 3, 15, "home"),
  warmupCase("maximum load", MAX_KG, 1),
  warmupCase("20 reps (the maximum)", 100, 20),
  warmupCase("the empty bar", 20),
  warmupCase("over the maximum", 501),
  warmupCase("zero reps", 100, 0),
  warmupCase("21 reps", 100, 21),
  warmupCase("fractional reps", 100, 2.5),
];

// ---- Rest timer ---------------------------------------------------------------------------------------------------
// The timer stores when the rest ends. A sequence applies ops in order; "read" records left() at that moment.
// Times are milliseconds since an arbitrary origin; durations and deltas are seconds.
const OPS = {
  idle: (_s, op) => idle(op.duration),
  start: (s, op) => start(s, op.now),
  pause: (s, op) => pause(s, op.now),
  adjust: (s, op) => adjust(s, op.delta, op.now),
};
const sequence = (name, ops) => {
  let state = null;
  const reads = [];
  for (const op of ops) {
    if (op.op === "read") reads.push({ now: op.now, left: left(state, op.now), clock: clock(left(state, op.now)) });
    else state = OPS[op.op](state, op);
  }
  return { name, ops, expect: { reads, final: { ...state } } };
};
const timerSequences = [
  sequence("spec table: 3:00, two taps of +15 s at 1:00, read at 2:00", [
    { op: "idle", duration: 180 }, { op: "start", now: 0 },
    { op: "adjust", delta: 15, now: 60_000 }, { op: "adjust", delta: 15, now: 60_000 },
    { op: "read", now: 120_000 },
  ]),
  sequence("rounds up: never 0:00 before the end", [
    { op: "idle", duration: 60 }, { op: "start", now: 0 },
    { op: "read", now: 59_001 }, { op: "read", now: 59_999 }, { op: "read", now: 60_000 }, { op: "read", now: 75_000 },
  ]),
  // Paused at 59.5 s left, the timer keeps 60 s (time left rounds up), so the resumed rest ends at 560,000.
  sequence("pause keeps the time left, rounded up to a whole second", [
    { op: "idle", duration: 90 }, { op: "start", now: 0 }, { op: "pause", now: 30_500 },
    { op: "read", now: 500_000 }, { op: "start", now: 500_000 },
    { op: "read", now: 559_000 }, { op: "read", now: 559_500 }, { op: "read", now: 560_000 },
  ]),
  sequence("−15 s past the end finishes now", [
    { op: "idle", duration: 60 }, { op: "start", now: 0 }, { op: "adjust", delta: -15, now: 50_000 }, { op: "read", now: 50_000 },
  ]),
  sequence("adjusting a paused timer stops at 5 s", [
    { op: "idle", duration: 60 }, { op: "start", now: 0 }, { op: "pause", now: 50_000 },
    { op: "adjust", delta: -15, now: 50_000 }, { op: "read", now: 50_000 },
  ]),
  sequence("adjusting an idle timer clamps to 5 s and 15 min", [
    { op: "idle", duration: 10 }, { op: "adjust", delta: -15, now: 0 }, { op: "read", now: 0 },
    { op: "idle", duration: 900 }, { op: "adjust", delta: 15, now: 0 }, { op: "read", now: 0 },
  ]),
  sequence("idle durations clamp", [
    { op: "idle", duration: 1 }, { op: "read", now: 0 }, { op: "idle", duration: 3600 }, { op: "read", now: 0 },
  ]),
];
const timer = {
  clampSeconds: [0, 4, 5, 5.4, 5.6, 90, 900, 901, 3600, -10].map((input) => ({ input, expect: clampSeconds(input) })),
  remaining: [[10_000, 0], [10_000, 9_001], [10_000, 10_000], [10_000, 12_000], [180_000, 1]]
    .map(([endsAt, now]) => ({ input: { endsAt, now }, expect: remaining(endsAt, now) })),
  clock: [0, 5, 59, 60, 90, 125, 900, -3].map((input) => ({ input, expect: clock(input) })),
  spoken: [0, 1, 30, 60, 61, 90, 120, 900].map((input) => ({ input, expect: spoken(input) })),
  sequences: timerSequences,
};

// ---- Spec worked example ------------------------------------------------------------------------------------------
// The README's table, restated. If lib/tools/ changes these, the README must change with it.
const side = (perSide) => perSide.map((p) => `${p.count}×${p.kg}`).join(" ");
function checkWorkedExample() {
  const w = warmups[0].expect;
  assert.deepEqual(w.sets.map((s) => `${s.load}×${s.reps}`), ["20×10", "40×5", "60×3", "80×2", "90×1"], "warm-up row");
  assert.deepEqual(w.sets.map((s) => side(s.perSide)), ["", "1×10", "1×20", "1×25 1×5", "1×25 1×10"], "warm-up plates");
  assert.equal(side(plates[0].expect.loading.perSide), "1×25 1×15", "working set row");
  assert.equal(plates[1].expect.below.total, 100, "101 kg row, below");
  assert.equal(plates[1].expect.above.total, 102.5, "101 kg row, above");
  assert.equal(timerSequences[0].expect.reads[0].clock, "1:30", "rest row");
}

const vectors = {
  about:
    "Conformance vectors for the app tools spec (studio/experiments/app-tools-spec/README.md). Generated by vectors.mjs " +
    "from lib/tools/; don't edit by hand. Synthetic values only. Loads are kilograms, timer times are milliseconds and " +
    "durations, deltas and results are seconds. A port passes when every expect matches: compare every load in " +
    "kilograms as the integer round(kg × 1000), in grams, and every other value exactly. Error strings are part of the " +
    "spec (the same plain wording, README point 3), so check ok first, then the wording; if the app's copy ever has to " +
    "differ, add stable error codes to lib/tools/ before changing it. A timer sequence's final is the website's stored " +
    "state; a port that stores state differently can check its reads only.",
  version: 1,
  source: ["lib/tools/plates.ts", "lib/tools/warmup.ts", "lib/tools/timer.ts"],
  notInScope:
    "Next-set load (lib/tools/strength.ts) is the second build; weekly volume and DOTS aren't planned for the app. " +
    "Non-finite inputs (NaN, Infinity) aren't representable in JSON: lib/tools/ rejects them as plates and warm-up " +
    "input, and clampSeconds() treats them as 90.",
  constants: {
    plateSets: PLATE_SETS, bars: BARS, collarKg: COLLAR_KG, maxKg: MAX_KG,
    timerPresets: PRESETS, minSeconds: MIN_SECONDS, maxSeconds: MAX_SECONDS, announceAt: [...ANNOUNCE_AT].sort((a, b) => b - a),
  },
  plates,
  nearestLoadable: nearest,
  warmup: warmups,
  timer,
};

checkWorkedExample();
const json = `${JSON.stringify(vectors, null, 2)}\n`;
const count = plates.length + nearest.length + warmups.length +
  timer.clampSeconds.length + timer.remaining.length + timer.clock.length + timer.spoken.length + timer.sequences.length;

if (process.argv.includes("--check")) {
  let current = "";
  try { current = readFileSync(OUT, "utf8"); } catch { /* missing counts as drift */ }
  if (current !== json) {
    console.error("vectors.json is out of date with lib/tools/. Re-run vectors.mjs without --check and review the diff.");
    process.exit(1);
  }
  console.log(`vectors.json matches lib/tools/ (${count} cases) and the spec's worked example holds.`);
} else {
  writeFileSync(OUT, json);
  console.log(`Wrote ${count} cases to vectors.json.`);
}
