// Reference decisions for the phone side of Blackglass sync (Phase 4), restated from supabase/README.md at 8e294af.
// Pure functions: no network, no Supabase client, no clock. The README stays the source; where this file and the
// README disagree, that's a finding, not a reason to change either quietly.
//
// Cursors are { tx, rev } and compare as the pair (tx, rev). In a port, keep both as 64-bit integers.
// `rules` exists only so vectors.mjs can prove the vectors catch a port that gets a rule wrong. Leave it out.

export const README = Object.freeze({
  rebuildBelowMark: true, // rebuild when the saved cursor isn't (0, 0) and is below (purged_tx, purged_rev)
  saveHorizon: true, // after the last page, save max(last row, (horizon_tx, 0))
  backfillNewLinks: true, // pull_owner(other) when a link the phone hasn't held as active shows as active
  backfillSharing: true, // coach: pull_owner(client, ['parq_responses']) when share_screening turns on
  skipBelowHorizonOnFullPull: true, // during a pull from (0, 0), no backfill for a link whose tx < horizon_tx
  clearByLinkId: true, // an ended link clears the other person, found by the link's id (a side may be null)
});

export const ZERO = Object.freeze({ tx: 0, rev: 0 });
export const cmp = (a, b) => (a.tx !== b.tx ? Math.sign(a.tx - b.tx) : Math.sign(a.rev - b.rev));
const max = (a, b) => (cmp(a, b) >= 0 ? a : b);
const isZero = (c) => c.tx === 0 && c.rev === 0;
const pick = (c) => ({ tx: c.tx, rev: c.rev });

// README "Pull", steps 1–2. `info` is what sync_info() returned at the start of this sync.
export function planSync(saved, info, rules = README) {
  const mark = { tx: info.purged_tx, rev: info.purged_rev };
  const below = rules.rebuildBelowMark ? cmp(saved, mark) < 0 : cmp(saved, mark) <= 0;
  const rebuild = !isZero(saved) && below;
  return { rebuild, from: rebuild ? { ...ZERO } : pick(saved) };
}

// README "Pull", step 5. `lastRow` is the last row of the last page, or null when the pull returned nothing; then the
// pull's starting cursor stands in for it (the README doesn't say; see README.md in this folder, finding 2).
export function cursorAfterPull(from, lastRow, info, rules = README) {
  const last = lastRow ? pick(lastRow) : pick(from);
  return rules.saveHorizon ? max(last, { tx: info.horizon_tx, rev: 0 }) : last;
}

// README "New links and sharing need a backfill" and "Ended coach links". `held` maps link id to the link as the phone
// last stored it. Returns the actions in pull order and the phone's links after this sync. Rows that aren't
// coach_links never cause an action, so callers may pass them or not.
export function linkActions({ me, held, rows, fullPull, horizonTx }, rules = README) {
  const next = { ...held };
  const actions = [];
  for (const r of rows) {
    if (r.table_name !== "coach_links") continue;
    const link = r.row_data;
    const before = next[link.id];
    const other = (l) => (l.coach_id === me ? l.client_id : l.coach_id);
    const skip = fullPull && (rules.skipBelowHorizonOnFullPull === "all" || (rules.skipBelowHorizonOnFullPull && r.tx < horizonTx));
    if (link.active) {
      if (!before?.active) {
        if (rules.backfillNewLinks && !skip) {
          actions.push({ do: "pull_owner", link_id: link.id, owner: other(link), only_tables: null });
        }
      } else if (rules.backfillSharing && link.coach_id === me && !before.share_screening && link.share_screening && !skip) {
        actions.push({ do: "pull_owner", link_id: link.id, owner: link.client_id, only_tables: ["parq_responses"] });
      }
    } else if (before?.active) {
      const person = rules.clearByLinkId ? other(before) : other(link);
      actions.push({ do: "clear", link_id: link.id, person });
    }
    next[link.id] = {
      coach_id: link.coach_id ?? before?.coach_id ?? null,
      client_id: link.client_id ?? before?.client_id ?? null,
      active: link.active,
      share_screening: link.share_screening,
    };
  }
  return { actions, held: next };
}

// One whole sync: sync_info, then every page of pull_changes (given as one list of rows in (tx, rev) order).
export function syncOnce({ me, saved, held, info, rows }, rules = README) {
  const { rebuild, from } = planSync(saved, info, rules);
  const fullPull = isZero(from);
  const links = linkActions({ me, held, rows, fullPull, horizonTx: info.horizon_tx }, rules);
  const save = cursorAfterPull(from, rows.length ? rows[rows.length - 1] : null, info, rules);
  return { rebuild, pullFrom: from, actions: links.actions, save, held: links.held };
}
