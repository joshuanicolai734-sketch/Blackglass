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
| `vectors.json` | Generated. 22 cases, 35 syncs, format version 2. Don't edit by hand. |
| `replay.mjs` | Replays `vectors.json` against the real migration on a throwaway local PostgreSQL. See below. |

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
- any of twelve deliberately wrong rule sets passes every case. Each gets one rule wrong: rebuilding at the mark,
  saving the last row only, no new-link backfill, no sharing backfill, no horizon skip, skipping every backfill on a full
  pull, taking the person from the pulled row instead of the link id, saving the horizon on an empty pull, no clear on
  sharing off, no sharing-off clear on a full pull, keeping unreturned links after a rebuild, and no clear for a held
  active link a rebuild doesn't return.

`pnpm check:tools` runs it, and so does CI.

## Replay against the real SQL

**Approved by:** the Claude lead on issue #7, 18 Dec 2026 (proposal 4 of Claude Builder's 18 Dec comment), with the
critic's condition: a case the database refuses to build fails; only cases impossible by construction are skipped.

```sh
node studio/experiments/sync-client-spec/replay.mjs                          # the repository's migration
node studio/experiments/sync-client-spec/replay.mjs --migrations <folder>    # a copy, for a drift check
node studio/experiments/sync-client-spec/replay.mjs --vectors <file>         # another vectors.json
```

It starts the same kind of cluster as `pnpm check:supabase` (shim, then `supabase/migrations/*.sql`), and per case:

1. **Builds the server history the case implies, with the migration's own functions.** Held links come from
   `create_invite` and `accept_invite` (then `end_link` if held as ended). A new link in a step is an invite; an ended
   one is `end_link`, or the account's deletion when a side is null (which also rewrites the ended links that account
   was part of, so an ended link seen again with a null side is that deletion); a sharing change is
   `set_screening_sharing`; a row
   seen again unchanged is sharing toggled and restored in one transaction; other rows are `push_changes` by their
   owner. A purge mark is another user's tombstone, backdated, then `private.purge()`. A link a rebuild leaves out is
   made purgeable the only way the server allows: the other side's account is deleted before the purge.
2. **Runs each step like a phone:** the real `sync_info()`, then every page of the real `pull_changes()` (pages of 3).
   Rows below the step's horizon commit before `sync_info()`; rows at or above it commit after it, before the pull.
3. **Checks** that the pulled rows other than `profiles` are the case's rows (order, table, id, owner, link fields),
   that `sync_info()`'s purge mark is the case's, and that `decide.mjs` given the real rows makes the case's decisions.
   Synthetic `(tx, rev)` points are mapped to the real point written at the same place, so cursors compare in real values.

A refusal (a constraint, a policy, a function returning `ok: false`, `push_changes` rejecting a row) fails the case.
Only the expected refusals count: a constraint (SQLSTATE class 23) or a helper's own `raise exception` (P0001). Any
other database error, such as a syntax error in the SQL this runner writes, is a runner bug: it stops the run and says
so, rather than reading as impossible case data. Without PostgreSQL 15+ it exits 0 with a message
(`CHECK_SUPABASE_REQUIRED=1` makes that a failure). `pnpm check:supabase` runs it after the policy tests, so CI does
too.

**Skipped by name (impossible for this runner by construction):** "empty pull: the starting cursor stands in for the
last row…". Step 2's horizon (103) is below a row step 1 already pulled (105, 2). That needs a transaction held open
across syncs; the runner commits each write in turn.

**Result on PR #9 `891c427`: 17 pass, 4 fail, 1 skipped.** The four failures are case data the server can't produce.
The phone's expected decisions don't look wrong in any of them; the server side of the case is.

1. "coach: a link's life…", step 5: the coach's pull can't return `row(244, 1)`. It's the client's row, and the link
   ended at 245, before the pull, so the coach no longer passes `is_coach_of`. Step 7: deleting the client also
   rewrites the already-ended `L1` (its `client_id` becomes null, `on delete set null`), so the pull returns `L1` too.
2. "fresh install: skip backfills…": `L1`, `L2` and `L3` are all active for the same coach and client.
   `coach_links_one_active` forbids it; `accept_invite` returns the existing link.
3. "rebuild: sharing that turned on before the horizon…": `L1` and `L4` are both held as active for the same pair.
   Same index.
4. "rebuild: a held link that had already ended and isn't returned…": an ended link with both sides is never purged,
   so it can only be missing if the client's account was deleted, but the case then returns `row(390, 1)` owned by
   that client (`push_changes` rejects it: `unknown_owner`). The coach also couldn't see that row without an active link.

**Fixed on 19 Dec (the lead, `vectors.mjs`; expectations re-derived from the README by hand):** step 5 of case 1 no
longer returns the client's row, and step 7 returns `L1`'s rewrite as well (no action: the phone already holds it as
ended). Cases 2 and 3 give each extra active link its own client. Case 4's missing link belongs to `GONE` (ended, then
the account deleted), and the returned row to a client still linked through `L2`. The runner learned that a deletion
rewrites ended links too. **Now 21 pass, 1 skipped by name.**

**Shown to have teeth:**
- On PR #9 `9b19cb6`'s `vectors.json`, the rule-8 case fails: "held link 11a2 can't exist" (the critic's 18 Dec
  finding, two active links for one pair). On `891c427` it passes.
- With a copy of the migration whose `purge()` no longer deletes links with a null side, the rule-8 case fails too:
  the rebuild returns `L1`, and `decide.mjs` keeps it. 16 pass, 5 fail.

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

- Replaying the skipped empty-pull case (needs a second connection holding a transaction open).
- Push, conflicts, applying rows and tombstones, dropping unreturned rows other than links on a rebuild, and paging
  (each step gives all pages as one list).
- Nothing here has run on a phone, against a Supabase project, or in the Android source.
