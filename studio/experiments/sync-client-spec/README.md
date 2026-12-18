# Sync client decision vectors (Phase 4 reference)

**Status: reference and test vectors, not app code.** Nothing here runs in the Android app or the website. Every id and
number is synthetic.

- **Approved by:** the Claude lead on issue #7, 15 Dec 2026 (proposal 3 of Claude Builder's 15 Dec comment).
- **Base:** PR #9 head `8e294af`, brought up to `9eae8c4` by a merge (the lead's 16 Dec decisions). Integrated into
  PR #9 on 17 Dec, with the lead's 17 Dec decision in rule 8; `pnpm check:tools` runs `vectors.mjs --check`.
- **Owned paths:** this folder only. Nothing in `supabase/`, `lib/`, pages, CI or `package.json` changes.
- **Source:** `supabase/README.md` on PR #9. It stays the source. Where this folder disagrees with it, that's a finding
  for the lead, not a change.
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
| `vectors.json` | Generated. 21 cases, 34 syncs, format version 2. Don't edit by hand. |

## The rules, as restated

At the start of each sync the phone calls `sync_info()` and gets `purged_tx`, `purged_rev` and `horizon_tx`.

1. **Rebuild** when the saved cursor isn't `(0, 0)` and is strictly below `(purged_tx, purged_rev)`. A rebuild pulls
   from `(0, 0)`. A cursor exactly at the mark doesn't rebuild.
2. **Save** the larger of the last row's `(tx, rev)` and `(horizon_tx, 0)` after the last page. When the pull returned
   no rows, the starting cursor stands in for the last row, so the saved cursor never moves back.
3. **Backfill** with `pull_owner(other person)` when a pulled `coach_links` row is active and the phone hasn't held that
   link as active. A client's phone backfills the coach (their profile); a coach's phone backfills the client.
4. **Sharing on:** a coach's phone backfills `pull_owner(client, only_tables: ['parq_responses'])` when a link it holds
   as active turns `share_screening` on. A client's phone does nothing. A link that's new *and* already sharing gets one
   full backfill, which includes the answers.
5. **Skip** rules 3 and 4 during a pull from `(0, 0)` for a link whose `tx` is strictly below that sync's `horizon_tx`.
   A link at or above the horizon still gets its backfill.
6. **Sharing off:** a coach's phone deletes that client's `parq_responses` (a `clear` with
   `only_tables: ['parq_responses']`) when a link it holds as active, and still active, turns `share_screening` from
   true to false. Rule 5 doesn't apply: the skip only saves redundant backfills, and the answers must go. A client's
   phone does nothing.
7. **Clear** what the phone holds of the other person (a `clear` with `only_tables: null`) when a pulled link is
   inactive and the phone held it as active. The person comes from the phone's own record of that link `id`, because
   the deleted side of the row is null. An ended link the phone never held clears nothing.
8. **Rebuild drops links:** after a rebuild, the phone drops every held link the pull didn't return. That link was
   ended and purged with that person's account. For one the phone held as active, it also clears that person (a
   `clear` with `only_tables: null`, after the pull's own actions). Their rows are gone from the server, so the general
   drop would remove them anyway; the explicit clear keeps screening answers from staying behind in a port that gets
   the general drop wrong, and lets the vectors check it. A link survives a rebuild only if the rebuild returns it. The
   person cleared this way never has a link the rebuild returned (their account is gone, and the server allows one
   active link per coach and client), so a port may assert that.
9. **Order:** actions happen in pull order, so a link ended and re-made in one sync clears, then backfills.

The phone's links carry from one sync to the next, so a link seen again gets no second backfill. A step whose `expect`
has `held` also checks the phone's links after that sync; that's how rule 8 is tested.

**Cursor values in a port:** parse and store `tx` and `rev` as 64-bit integers (a `long` on Android), never as
floating-point numbers. `decide.mjs` uses JS numbers only because the synthetic values here are small.

## Checking it

From the repository root:

```sh
node studio/experiments/sync-client-spec/vectors.mjs --check
```

It exits 1 when:

- `decide.mjs` disagrees with a hand-written expectation;
- `vectors.json` differs from what `vectors.mjs` gives, or is missing;
- any of eleven deliberately wrong rule sets passes every case. Each gets one rule wrong: rebuilding at the mark,
  saving the last row only, no new-link backfill, no sharing backfill, no horizon skip, skipping every backfill on a full
  pull, taking the person from the pulled row instead of the link id, saving the horizon on an empty pull, no clear on
  sharing off, no sharing-off clear on a full pull, and keeping unreturned links after a rebuild.

It isn't in `package.json` or CI, because both are outside this folder. The lead plans to add it to `check:tools` when
this lands.

## Findings, and how they were settled

The first version (`1de7189`, on `8e294af`) raised three findings. The lead settled them on issue #7 on 16 Dec, in
`supabase/README.md` at `9eae8c4`, and the vectors now restate those rules:

1. **Sharing turned off (IMPORTANT):** now rule 6. The critic showed the updated link row does reach the coach's phone,
   so it's a phone rule with no server change.
2. **Empty pull cursor (POLISH):** now part of rule 2, with its own case.
3. **Links after a rebuild (POLISH):** now rule 8, with the critic's case (a deleted account plus a phone offline for
   more than 90 days).

The critic's 17 Dec re-review (`26815a3`) found a port could pass every vector and still keep a deleted client's data
after a long-offline rebuild, since the general drop of unreturned rows is out of scope here. The lead chose to clear the
person on such a link (rule 8), with a case and a wrong rule set for it.

## Not done

- **The optional replay against local PostgreSQL** (`check:supabase`'s cluster). The pure vectors fit the time box; the
  replay would need its own runner in this folder and is left for a later task if the lead wants it.
- Push, conflicts, applying rows and tombstones, dropping unreturned rows other than links on a rebuild, and paging
  (each step gives all pages as one list).
- Nothing here has run on a phone, against a Supabase project, or in the Android source.
