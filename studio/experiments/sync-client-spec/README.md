# Sync client decision vectors (Phase 4 reference)

**Status: reference and test vectors, not app code.** Nothing here runs in the Android app or the website. Every id and
number is synthetic.

- **Approved by:** the Claude lead on issue #7, 15 Dec 2026 (proposal 3 of Claude Builder's 15 Dec comment).
- **Base:** PR #9 head `8e294af`.
- **Owned paths:** this folder only. Nothing in `supabase/`, `lib/`, pages, CI or `package.json` changes.
- **Source:** `supabase/README.md` at `8e294af`. It stays the source. Where this folder disagrees with it, that's a
  finding for the lead, not a change.
- **Reviewers:** the Claude critic, then the Claude lead.

## Why

`supabase/README.md` gives the phone a handful of rules that are easy to get subtly wrong in an Android port: when to
rebuild, which cursor to save, when to backfill a linked person, when to skip that backfill, and whom to clear when a
link ends. The port will live in private source that no reviewer here can run. These vectors let that port check itself
against one JSON file, in any language.

## Files

| File | What it is |
| --- | --- |
| `decide.mjs` | Pure reference functions: `planSync`, `cursorAfterPull`, `linkActions` and `syncOnce`. No network, no clock. |
| `vectors.mjs` | The cases, with expectations written by hand from the README. Writes `vectors.json`; `--check` fails on drift. |
| `vectors.json` | Generated. 17 cases, 28 syncs. Don't edit by hand. |

## The rules, as restated

At the start of each sync the phone calls `sync_info()` and gets `purged_tx`, `purged_rev` and `horizon_tx`.

1. **Rebuild** when the saved cursor isn't `(0, 0)` and is strictly below `(purged_tx, purged_rev)`. A rebuild pulls
   from `(0, 0)`. A cursor exactly at the mark doesn't rebuild.
2. **Save** the larger of the last row's `(tx, rev)` and `(horizon_tx, 0)` after the last page.
3. **Backfill** with `pull_owner(other person)` when a pulled `coach_links` row is active and the phone hasn't held that
   link as active. A client's phone backfills the coach (their profile); a coach's phone backfills the client.
4. **Sharing on:** a coach's phone backfills `pull_owner(client, only_tables: ['parq_responses'])` when a link it holds
   as active turns `share_screening` on. A client's phone does nothing. A link that's new *and* already sharing gets one
   full backfill, which includes the answers.
5. **Skip** rules 3 and 4 during a pull from `(0, 0)` for a link whose `tx` is strictly below that sync's `horizon_tx`.
   A link at or above the horizon still gets its backfill.
6. **Clear** what the phone holds of the other person when a pulled link is inactive and the phone held it as active.
   The person comes from the phone's own record of that link `id`, because the deleted side of the row is null. An
   ended link the phone never held clears nothing.
7. **Order:** actions happen in pull order, so a link ended and re-made in one sync clears, then backfills.

The phone's links carry from one sync to the next, so a link seen again gets no second backfill.

## Checking it

From the repository root:

```sh
node studio/experiments/sync-client-spec/vectors.mjs --check
```

It exits 1 when:

- `decide.mjs` disagrees with a hand-written expectation;
- `vectors.json` differs from what `vectors.mjs` gives, or is missing;
- any of seven deliberately wrong rule sets passes every case. Each gets one rule wrong: rebuilding at the mark, saving
  the last row only, no new-link backfill, no sharing backfill, no horizon skip, skipping every backfill on a full pull,
  and taking the person from the pulled row instead of the link id.

It isn't in `package.json` or CI, because both are outside this folder. The lead could add it to `check:tools`.

## Findings for the lead (from restating the README)

1. **IMPORTANT: the README gives the phone no rule for screening sharing turning off.** When a client turns
   `share_screening` off, the policy stops the coach reading `parq_responses`, but no row reaches the coach's phone, so
   it keeps the answers it already pulled. Ending a link clears them; turning sharing off doesn't. These are health
   screening answers, and the client has just withdrawn consent to share them. The vectors restate the README as it is:
   no action (the "sharing off" step in the coach's link-life case). A likely rule: when a link the phone holds as
   active turns `share_screening` off, the coach's phone deletes that client's `parq_responses`. Inferred from the
   README and migration; not run against the database.
2. **POLISH: step 5 doesn't say what "the last row" is when the pull returns nothing.** The vectors use the pull's
   starting cursor, so a quiet phone saves `max(from, (horizon_tx, 0))`. That's what keeps the quiet-user case moving,
   and the critic's repro needs it.
3. **POLISH: "a link the phone hasn't held as active" leaves the rebuild case implicit.** The vectors keep the phone's
   link records through a rebuild (they're what tells it whom to clear), and the horizon skip covers redundant backfills
   for links it didn't hold. If the lead means the phone to drop its link records on a rebuild, the rebuild cases change.

## Not done

- **The optional replay against local PostgreSQL** (`check:supabase`'s cluster). The pure vectors fit the time box; the
  replay would need its own runner in this folder and is left for a later task if the lead wants it.
- Push, conflicts, applying rows and tombstones, dropping unreturned rows on a rebuild, and paging (each step gives all
  pages as one list).
- Nothing here has run on a phone, against a Supabase project, or in the Android source.
