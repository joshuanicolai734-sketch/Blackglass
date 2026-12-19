// Portable decision vectors for the phone side of Blackglass sync (README.md in this folder). Each case gives what the
// phone holds and what the server returns, and the expected decisions: rebuild or not, where the pull starts, the
// backfills and clears in order, and the cursor to save. The expectations below are written by hand from
// supabase/README.md on PR #9, not generated, so a change to decide.mjs that moves a decision fails here.
//
// Synthetic ids and numbers only. Run from the repository root:
//   node studio/experiments/sync-client-spec/vectors.mjs          writes vectors.json
//   node studio/experiments/sync-client-spec/vectors.mjs --check  writes nothing; exits 1 on any drift
// --check fails if decide.mjs disagrees with a hand-written expectation, if vectors.json differs from what this file
// gives, or if any deliberately wrong rule set (MUTANTS below) still passes every case.
import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { README, syncOnce } from "./decide.mjs";

const OUT = fileURLToPath(new URL("./vectors.json", import.meta.url));

// ---- Synthetic people and links -----------------------------------------------------------------------------------
const COACH = "00000000-0000-4000-8000-00000000c0a1";
const CLIENT = "00000000-0000-4000-8000-00000000a001";
const GONE = "00000000-0000-4000-8000-00000000a002"; // a client whose account was deleted
// The server allows one active link per coach and client (coach_links_one_active), so cases with several active links
// at once give each its own client.
const CLIENT2 = "00000000-0000-4000-8000-00000000a003";
const CLIENT3 = "00000000-0000-4000-8000-00000000a004";
const L1 = "00000000-0000-4000-8000-0000000011a1";
const L2 = "00000000-0000-4000-8000-0000000011a2";
const L3 = "00000000-0000-4000-8000-0000000011a3";
const L4 = "00000000-0000-4000-8000-0000000011a4";

const link = (tx, rev, id, { coach = COACH, client = CLIENT, active = true, share = false } = {}) => ({
  table_name: "coach_links", tx, rev,
  row_data: { id, coach_id: coach, client_id: client, active, share_screening: share },
});
const row = (tx, rev, table = "sessions", owner = CLIENT) => ({
  table_name: table, tx, rev, row_data: { id: `00000000-0000-4000-8000-${String(tx * 1000 + rev).padStart(12, "0")}`, owner_id: owner, deleted: false },
});
const info = (purged_tx, purged_rev, horizon_tx) => ({ purged_tx, purged_rev, horizon_tx });
const c = (tx, rev) => ({ tx, rev });
const held = (coach, client, active, share = false) => ({ coach_id: coach, client_id: client, active, share_screening: share });
const backfill = (link_id, owner, only_tables = null) => ({ do: "pull_owner", link_id, owner, only_tables });
const clear = (link_id, person, only_tables = null) => ({ do: "clear", link_id, person, only_tables });
const SCREENING = ["parq_responses"];

// A case is one phone over one or more syncs. Each step gives sync_info and the rows of every pull_changes page, in
// (tx, rev) order. The phone carries its saved cursor and links from one step to the next. A step whose `expect` has
// `held` also checks the phone's links after that sync.
const cases = [
  // ---- Cursor and rebuild ----
  { name: "fresh install, nothing on the server: save the horizon", me: CLIENT, saved: c(0, 0), held: {},
    steps: [{ info: info(0, 0, 100), rows: [], expect: { rebuild: false, pullFrom: c(0, 0), actions: [], save: c(100, 0) } }] },
  { name: "fresh install: the last row is below the horizon, so save the horizon", me: CLIENT, saved: c(0, 0), held: {},
    steps: [{ info: info(0, 0, 100), rows: [row(40, 1), row(90, 3)], expect: { rebuild: false, pullFrom: c(0, 0), actions: [], save: c(100, 0) } }] },
  { name: "a row committed after sync_info is above the horizon: save the row", me: CLIENT, saved: c(90, 3), held: {},
    steps: [{ info: info(0, 0, 100), rows: [row(105, 2)], expect: { rebuild: false, pullFrom: c(90, 3), actions: [], save: c(105, 2) } }] },
  { name: "fresh install while a purge mark exists: (0, 0) never rebuilds", me: CLIENT, saved: c(0, 0), held: {},
    steps: [{ info: info(60, 2, 100), rows: [row(70, 1)], expect: { rebuild: false, pullFrom: c(0, 0), actions: [], save: c(100, 0) } }] },
  { name: "cursor below the purge mark: rebuild from (0, 0)", me: CLIENT, saved: c(50, 1), held: {},
    steps: [{ info: info(60, 2, 100), rows: [row(40, 1)], expect: { rebuild: true, pullFrom: c(0, 0), actions: [], save: c(100, 0) } }] },
  { name: "cursor at the purge mark: no rebuild", me: CLIENT, saved: c(60, 2), held: {},
    steps: [{ info: info(60, 2, 100), rows: [], expect: { rebuild: false, pullFrom: c(60, 2), actions: [], save: c(100, 0) } }] },
  { name: "cursor above the purge mark: no rebuild", me: CLIENT, saved: c(60, 3), held: {},
    steps: [{ info: info(60, 2, 100), rows: [], expect: { rebuild: false, pullFrom: c(60, 3), actions: [], save: c(100, 0) } }] },
  { name: "same tx as the mark, lower rev: rebuild", me: CLIENT, saved: c(60, 1), held: {},
    steps: [{ info: info(60, 2, 100), rows: [], expect: { rebuild: true, pullFrom: c(0, 0), actions: [], save: c(100, 0) } }] },
  // The critic's 15 Dec repro, restated: another user's newer tombstone is purged and this user writes nothing.
  { name: "quiet user: one rebuild, then the cursor moves and later syncs don't rebuild", me: CLIENT, saved: c(80, 1), held: {},
    steps: [
      { info: info(90, 5, 140), rows: [row(80, 1)], expect: { rebuild: true, pullFrom: c(0, 0), actions: [], save: c(140, 0) } },
      { info: info(90, 5, 150), rows: [], expect: { rebuild: false, pullFrom: c(140, 0), actions: [], save: c(150, 0) } },
      { info: info(90, 5, 160), rows: [], expect: { rebuild: false, pullFrom: c(150, 0), actions: [], save: c(160, 0) } },
    ] },

  // ---- Links, the coach's phone ----
  { name: "coach: a link's life (new, seen again, sharing on, sharing off, ended, re-made, ended by deletion)", me: COACH, saved: c(200, 0), held: {},
    steps: [
      { info: info(0, 0, 210), rows: [link(210, 1, L1)],
        expect: { rebuild: false, pullFrom: c(200, 0), actions: [backfill(L1, CLIENT)], save: c(210, 1) } },
      // Seen again with nothing that needs a backfill (sharing turned on and off again between syncs).
      { info: info(0, 0, 220), rows: [link(215, 3, L1)],
        expect: { rebuild: false, pullFrom: c(210, 1), actions: [], save: c(220, 0) } },
      { info: info(0, 0, 230), rows: [link(225, 4, L1, { share: true })],
        expect: { rebuild: false, pullFrom: c(220, 0), actions: [backfill(L1, CLIENT, ["parq_responses"])], save: c(230, 0) } },
      // Sharing turned off: the coach's phone deletes that client's screening answers (lead's 16 Dec decision 1).
      { info: info(0, 0, 240), rows: [link(235, 5, L1)],
        expect: { rebuild: false, pullFrom: c(230, 0), actions: [clear(L1, CLIENT, SCREENING)], save: c(240, 0),
          held: { [L1]: held(COACH, CLIENT, true, false) } } },
      // Once the link has ended the coach can't see the client's rows, so the pull brings only the link.
      { info: info(0, 0, 250), rows: [link(245, 6, L1, { active: false })],
        expect: { rebuild: false, pullFrom: c(240, 0), actions: [clear(L1, CLIENT)], save: c(250, 0) } },
      { info: info(0, 0, 260), rows: [link(255, 7, L2)],
        expect: { rebuild: false, pullFrom: c(250, 0), actions: [backfill(L2, CLIENT)], save: c(260, 0) } },
      // The client deleted their account: their side is null on both links, so the pull brings the ended L1 again
      // (nothing to do, the phone already holds it as ended) and L2, whose client the phone finds by the link's id.
      { info: info(0, 0, 270), rows: [link(265, 8, L1, { client: null, active: false }), link(265, 9, L2, { client: null, active: false })],
        expect: { rebuild: false, pullFrom: c(260, 0), actions: [clear(L2, CLIENT)], save: c(270, 0) } },
    ] },
  { name: "coach: ended and re-made in one sync clears, then backfills, in pull order", me: COACH, saved: c(290, 0),
    held: { [L1]: held(COACH, CLIENT, true) },
    steps: [{ info: info(0, 0, 310), rows: [link(300, 1, L1, { active: false }), link(301, 1, L3)],
      expect: { rebuild: false, pullFrom: c(290, 0), actions: [clear(L1, CLIENT), backfill(L3, CLIENT)], save: c(310, 0) } }] },
  { name: "coach: an ended link the phone never held clears nothing", me: COACH, saved: c(290, 0), held: {},
    steps: [{ info: info(0, 0, 310), rows: [link(300, 1, L1, { active: false })],
      expect: { rebuild: false, pullFrom: c(290, 0), actions: [], save: c(310, 0) } }] },
  { name: "coach: a new link that already shares gets one full backfill, not two", me: COACH, saved: c(290, 0), held: {},
    steps: [{ info: info(0, 0, 310), rows: [link(300, 1, L1, { share: true })],
      expect: { rebuild: false, pullFrom: c(290, 0), actions: [backfill(L1, CLIENT)], save: c(310, 0) } }] },

  // ---- Links, the client's phone ----
  { name: "client: a new link backfills the coach (their profile); sharing on needs nothing; coach deleted clears them", me: CLIENT, saved: c(200, 0), held: {},
    steps: [
      { info: info(0, 0, 210), rows: [link(205, 1, L1)],
        expect: { rebuild: false, pullFrom: c(200, 0), actions: [backfill(L1, COACH)], save: c(210, 0) } },
      { info: info(0, 0, 220), rows: [link(215, 2, L1, { share: true })],
        expect: { rebuild: false, pullFrom: c(210, 0), actions: [], save: c(220, 0) } },
      { info: info(0, 0, 230), rows: [link(225, 3, L1, { coach: null, active: false, share: true })],
        expect: { rebuild: false, pullFrom: c(220, 0), actions: [clear(L1, COACH)], save: c(230, 0) } },
    ] },
  { name: "client: sharing turned off needs nothing on the client's phone", me: CLIENT, saved: c(300, 0),
    held: { [L1]: held(COACH, CLIENT, true, true) },
    steps: [{ info: info(0, 0, 320), rows: [link(310, 1, L1)],
      expect: { rebuild: false, pullFrom: c(300, 0), actions: [], save: c(320, 0) } }] },

  // ---- Pulls from (0, 0) ----
  { name: "fresh install: skip backfills for links below the horizon; a link at or above it still gets one", me: COACH, saved: c(0, 0), held: {},
    steps: [{ info: info(0, 0, 500),
      rows: [row(390, 1), link(400, 1, L1), link(500, 1, L2, { client: CLIENT2 }), link(510, 1, L3, { client: CLIENT3 })],
      expect: { rebuild: false, pullFrom: c(0, 0), actions: [backfill(L2, CLIENT2), backfill(L3, CLIENT3)], save: c(510, 1) } }] },
  { name: "rebuild: sharing that turned on before the horizon needs no backfill; one ended clears", me: COACH, saved: c(50, 1),
    held: { [L1]: held(COACH, CLIENT, true), [L4]: held(COACH, CLIENT2, true) },
    steps: [{ info: info(60, 2, 500), rows: [link(400, 1, L4, { client: CLIENT2, active: false }), link(410, 2, L1, { share: true })],
      expect: { rebuild: true, pullFrom: c(0, 0), actions: [clear(L4, CLIENT2)], save: c(500, 0) } }] },
  { name: "rebuild: sharing that turned off still clears the answers; the horizon skip is for backfills only", me: COACH, saved: c(50, 1),
    held: { [L1]: held(COACH, CLIENT, true, true) },
    steps: [{ info: info(60, 2, 500), rows: [link(410, 3, L1)],
      expect: { rebuild: true, pullFrom: c(0, 0), actions: [clear(L1, CLIENT, SCREENING)], save: c(500, 0),
        held: { [L1]: held(COACH, CLIENT, true, false) } } }] },
  // The critic's 16 Dec case: a client (GONE) deleted their account and the coach's phone was offline for more than 90
  // days, so the ended link was purged. The rebuild doesn't return it, so the phone drops it (lead's 16 Dec decision 2)
  // and, because it held the link as active, clears that client after the pull (lead's 17 Dec decision). The coach's
  // other client, still linked through L2, keeps their rows. (The critic's 18 Dec fix: one active link per pair, as the
  // server's coach_links_one_active index allows, and the cleared person is never a returned link's.)
  { name: "rebuild: a held active link the pull doesn't return is dropped, and its person cleared", me: COACH, saved: c(50, 1),
    held: { [L1]: held(COACH, GONE, true), [L2]: held(COACH, CLIENT, true) },
    steps: [{ info: info(60, 2, 500), rows: [row(390, 1), link(410, 2, L2)],
      expect: { rebuild: true, pullFrom: c(0, 0), actions: [clear(L1, GONE)], save: c(500, 0),
        held: { [L2]: held(COACH, CLIENT, true) } } }] },
  // The link to GONE had ended before GONE deleted their account, so the phone cleared them then (rule 7). The purge
  // then removed the link, and the rebuild doesn't return it: it's dropped, with nothing left to clear. The returned
  // session belongs to the client the coach is still linked to through L2.
  { name: "rebuild: a held link that had already ended and isn't returned is dropped with no clear", me: COACH, saved: c(50, 1),
    held: { [L3]: held(COACH, GONE, false), [L2]: held(COACH, CLIENT, true) },
    steps: [{ info: info(60, 2, 500), rows: [row(390, 1), link(410, 2, L2)],
      expect: { rebuild: true, pullFrom: c(0, 0), actions: [], save: c(500, 0), held: { [L2]: held(COACH, CLIENT, true) } } }] },
  { name: "rebuild, then a normal sync: links already held are not backfilled again", me: COACH, saved: c(50, 1), held: {},
    steps: [
      { info: info(60, 2, 500), rows: [link(400, 1, L1)],
        expect: { rebuild: true, pullFrom: c(0, 0), actions: [], save: c(500, 0) } },
      { info: info(60, 2, 520), rows: [link(510, 2, L1)],
        expect: { rebuild: false, pullFrom: c(500, 0), actions: [], save: c(520, 0) } },
    ] },

  // ---- Empty pulls ----
  // The lead's 16 Dec decision 3: when a pull returns nothing, the starting cursor stands in for the last row, so a
  // cursor above the horizon (a row committed after an earlier sync_info) never moves back.
  { name: "empty pull: the starting cursor stands in for the last row, so the cursor never moves back", me: CLIENT, saved: c(90, 3), held: {},
    steps: [
      { info: info(0, 0, 100), rows: [row(105, 2)], expect: { rebuild: false, pullFrom: c(90, 3), actions: [], save: c(105, 2) } },
      { info: info(0, 0, 103), rows: [], expect: { rebuild: false, pullFrom: c(105, 2), actions: [], save: c(105, 2) } },
      { info: info(0, 0, 120), rows: [], expect: { rebuild: false, pullFrom: c(105, 2), actions: [], save: c(120, 0) } },
    ] },
];

// ---- Run ----------------------------------------------------------------------------------------------------------
function run(kase, rules = README) {
  let saved = kase.saved;
  let links = kase.held;
  return kase.steps.map((step) => {
    const r = syncOnce({ me: kase.me, saved, held: links, info: step.info, rows: step.rows }, rules);
    saved = r.save;
    links = r.held;
    const out = { rebuild: r.rebuild, pullFrom: r.pullFrom, actions: r.actions, save: r.save };
    if ("held" in step.expect) out.held = r.held;
    return out;
  });
}
const passes = (kase, rules) => {
  try { assert.deepEqual(run(kase, rules), kase.steps.map((s) => s.expect)); return true; } catch { return false; }
};

// Each mutant gets exactly one README rule wrong. Every one must fail at least one case, or the vectors lack teeth.
const MUTANTS = {
  "rebuild at the mark as well as below it": { rebuildBelowMark: false },
  "save the last row only, not max(last row, horizon)": { saveHorizon: false },
  "no backfill for new links": { backfillNewLinks: false },
  "no backfill when sharing turns on": { backfillSharing: false },
  "no horizon skip during a pull from (0, 0)": { skipBelowHorizonOnFullPull: false },
  "skip every backfill during a pull from (0, 0)": { skipBelowHorizonOnFullPull: "all" },
  "find the person on an ended link from the pulled row, not the link id": { clearByLinkId: false },
  "an empty pull saves the horizon, ignoring the starting cursor": { emptyPullUsesFrom: false },
  "no clear on sharing off": { clearOnSharingOff: false },
  "no sharing-off clear during a pull from (0, 0)": { clearOnSharingOff: "notOnFullPull" },
  "keeps unreturned links after a rebuild": { dropUnreturnedOnRebuild: false },
  "no clear for a held active link a rebuild doesn't return": { clearUnreturnedOnRebuild: false },
};

for (const kase of cases) {
  assert.deepEqual(run(kase), kase.steps.map((s) => s.expect), `decide.mjs disagrees with the README case "${kase.name}"`);
}
const mutantResults = Object.entries(MUTANTS).map(([name, change]) => {
  const caught = cases.filter((k) => !passes(k, { ...README, ...change })).map((k) => k.name);
  return { name, caught: caught.length };
});
const toothless = mutantResults.filter((m) => m.caught === 0);
if (toothless.length) {
  console.error(`These wrong rule sets pass every case: ${toothless.map((m) => m.name).join("; ")}`);
  process.exit(1);
}

const vectors = {
  about:
    "Decision vectors for the phone side of Blackglass sync (studio/experiments/sync-client-spec/README.md), restating " +
    "supabase/README.md on PR #9 (as of 17 Dec 2026). Generated by vectors.mjs; don't edit by hand. Synthetic ids and numbers only. " +
    "A case is one phone over one or more syncs: start from `saved` and `held`, and for each step call sync_info " +
    "(`info`), pull every page from `pullFrom` (the step's `rows`, in (tx, rev) order), then compare. A port passes " +
    "when, for every step, rebuild, pullFrom, save and the ordered actions match exactly, and, when the step's " +
    "`expect` has `held`, the phone's links after the sync match it exactly. Carry the saved cursor and the phone's " +
    "links into the next step. Cursors compare as the pair (tx, rev). Parse and keep `tx` and `rev` as 64-bit " +
    "integers (a `long` on Android), never as floating-point numbers. Actions: pull_owner calls rpc('pull_owner', " +
    "{ owner, only_tables }) paging from (0, 0) without moving the saved cursor; clear removes what the phone holds of " +
    "`person`: everything when `only_tables` is null, otherwise only those tables.",
  version: 2,
  source: ["supabase/README.md", "supabase/migrations/20261212000000_blackglass_sync.sql"],
  notInScope:
    "Push results, conflict handling, applying rows and tombstones, dropping synced rows other than links on a " +
    "rebuild, and paging " +
    "(the steps give every page as one list). `held` records a link's sides as the phone last saw them non-null.",
  cases: cases.map(({ name, me, saved, held: h, steps }) => ({ name, me, saved, held: h, steps })),
};

const json = `${JSON.stringify(vectors, null, 2)}\n`;
const steps = cases.reduce((n, k) => n + k.steps.length, 0);
const summary = `${cases.length} cases, ${steps} syncs; ${mutantResults.length} wrong rule sets each fail ` +
  `${Math.min(...mutantResults.map((m) => m.caught))}+ cases`;

if (process.argv.includes("--check")) {
  let current = "";
  try { current = readFileSync(OUT, "utf8"); } catch { /* missing counts as drift */ }
  if (current !== json) {
    console.error("vectors.json is out of date with vectors.mjs. Re-run without --check and review the diff.");
    process.exit(1);
  }
  console.log(`vectors.json matches (${summary}).`);
} else {
  writeFileSync(OUT, json);
  console.log(`Wrote vectors.json (${summary}).`);
  for (const m of mutantResults) console.log(`  ${m.name}: fails ${m.caught}`);
}
