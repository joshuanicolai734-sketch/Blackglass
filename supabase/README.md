# Blackglass app sync: the server side

This folder holds the database side of the Android app's sync. It is Phase 3 of the Supabase sync build plan. The website doesn't use it.

| File | What it is |
| --- | --- |
| `migrations/20261212000000_blackglass_sync.sql` | Tables, row level security, push and pull, invites, export and account deletion. |
| `tests/policies.sql` | Policy and sync tests with four synthetic users. |
| `tests/supabase-shim.sql` | A local stand-in for Supabase's roles, `auth.users` and `auth.uid()`. Tests only; never run it on a real project. |

No keys live here. The app gets the project URL and the anon key from its own private build config. The service_role key stays in Supabase. Builders and AI agents only ever touch the development project, and only with synthetic data.

## How it works

- **The phone stays the truth.** Each phone keeps its local SQLite as the source for every screen. It writes changes to an outbox and syncs in the background.
- **Who can see a row.** Row level security decides it, never the app:
  - A client reads and writes their own rows.
  - A linked coach reads them. A coach reads screening answers (`parq_responses`) only after the client turns sharing on.
  - A coach writes programmes (`programs`, `program_days`, `day_exercises`) for their clients. Clients can't edit those; they copy them.
  - A coach never writes a client's logs.
  - Nobody else sees anything, and signed-out requests reach nothing.
- **The envelope.** Every synced row has `id`, `owner_id` (the client it's about), `author_id`, `rev`, `tx`, `updated_at`, `client_updated_at`, `deleted` and `op_id`. The app's own fields travel in `data` (jsonb). Promoting a field to a typed column is a later, additive migration, once the app's local schema has been read.
- **The coach role.** Only Josh grants it, in the SQL editor: `select private.grant_coach('email');`. `private.revoke_coach` takes it back and ends that coach's links.

### Push: `rpc('push_changes', { batch })`

`batch` is an array of up to 100 changes:

```json
{ "op_id": "uuid made once per change", "table": "sessions", "row_id": "uuid", "op": "upsert",
  "base_rev": 123, "payload": { "data": { "name": "Push A" }, "client_updated_at": "2026-12-12T08:00:00Z" } }
```

- **`op`** is `upsert` or `tombstone`.
- **`base_rev`** is the server rev the edit started from. Leave it out for a new row.
- **Server-only columns.** The server sets `rev`, `tx` and `updated_at` itself, and ignores any column the caller may not write (a profile's `role`, for example).

Each change gets one result, in order:

| Result | What the phone does |
| --- | --- |
| `applied`, with `rev` | Keeps `rev` as the row's new base_rev and clears the change from the outbox. A tombstone for a row the server never had comes back with `rev: null`: the phone removes the row and clears the change. |
| `applied` with `overwrote: true` | The same. The edit landed on a newer server version; the overwritten copy is kept server-side for 30 days. |
| `rejected`, `stale_delete`, with `server_row` | An old delete lost to a newer edit (a completed set is never lost to an old delete). Restores `server_row`. |
| `rejected`, `duplicate_day` | That day already has a live readiness entry or check-in. Pulls and shows the server's entry. |
| `rejected`, any other reason | Clears the change, puts the row's server copy back on screen, and logs it in the debug log. Reasons: `not_allowed`, `unknown_owner`, `unknown_table`, `unknown_op`, `invalid_payload`, `invalid`, `invalid_op_id`. |
| The call fails | Retries later with the same op_ids. Failures include no signal, a server error, or a lock wait. A repeated op_id returns its first result and changes nothing. |

Readiness and check-ins allow one live entry per client per day. If two phones each make one offline, the later arrival keeps the day and the other becomes a tombstone.

#### The outbox: several changes to one row

`base_rev` is the server rev an edit started from. If a phone sends two changes to one row with the rev it last saw, the first moves the server's rev and the second looks stale. An offline create-then-delete, or edit-then-delete, is then refused as `stale_delete` and the row comes back, and an edit-then-edit logs the user's own first edit as a conflict. So:

- **The phone keeps a server copy of each row**: the last version the server sent it, by pull or push result. Pulls always update the server copy. While the row has a change waiting or unanswered, the screen shows the phone's own version instead.
- **One waiting change per row.** Before it's sent, a newer change to the same row replaces the waiting one, under a new `op_id`.
  - **Keep the original `base_rev`:** the replacement keeps the rev the first waiting edit started from, even if a pull has since brought a newer server copy. An edit another phone made in between is then still caught, not silently overwritten.
  - **Merge the payloads:** newer fields win, older ones stay. A coach's create-then-edit still carries the client's `owner_id`, so the programme lands with the client and doesn't become the coach's own.
  - **Created and deleted before it was ever sent:** the change is dropped and nothing is sent.
- **A sent change is never altered.** While it's unanswered (a failed call is retried with the same `op_id`), a newer change to that row waits.
  - When the result comes back `applied`, the waiting change takes the returned `rev` as its `base_rev`.
  - After a rejection, the waiting change keeps the rejected change's `base_rev`, so another phone's edit in between is still caught.
  - If the rejected change was a create and the phone has no server copy, the waiting change is dropped too. Otherwise it would create the row afresh, possibly under the wrong owner.
- **When the result arrives,** it replaces the server copy only if its rev is newer than the copy the phone holds. A retried `op_id` returns its first result, and a pull may already have brought something newer.
  - `applied`: the phone's version becomes the server copy, with the returned `rev`, unless the phone already holds a newer server copy. That newer copy then goes on screen.
  - `stale_delete`: `server_row` becomes the server copy, if it's newer, and the server copy goes back on screen.
  - Any other rejection: the server copy goes back on screen.

`studio/experiments/sync-push-spec/` will hold these as test vectors.

### Pull: `rpc('pull_changes', { since_tx, since_rev, max_rows })`

Pull returns every row the caller may see that was written after the cursor `(since_tx, since_rev)`, as `{ table_name, tx, rev, row_data }`. Rows come in `(tx, rev)` order, up to `max_rows` (at most 1,000).

1. At the start of each sync, call `rpc('sync_info')`. It returns `purged_tx`, `purged_rev` and `horizon_tx`.
2. If the saved cursor isn't `(0, 0)` and is below `(purged_tx, purged_rev)`, deletions the phone never saw have since been purged (tombstones go after 90 days). The phone then rebuilds: it pulls from `(0, 0)`, drops synced rows that pull doesn't return, and keeps its outbox. Links count as synced rows. A `coach_links` row the rebuild doesn't return was ended and purged with that person's account, so the phone drops it too. For one the phone held as active, it also clears what it holds of that person. Their rows are gone from the server, so the general drop removes them anyway; the explicit clear means no screening answers stay behind if that drop goes wrong. `studio/experiments/sync-client-spec/` has the phone's decisions as test vectors.
3. Apply each row by `id`. If `deleted` is true, remove it locally.
4. Pull again from the last row's `(tx, rev)` until a page comes back short.
5. Save the cursor as the larger of the last row's `(tx, rev)` and `(horizon_tx, 0)`. When the pull returned no rows, the starting cursor stands in for the last row.

Every transaction before `horizon_tx` had finished when `sync_info` ran, so the pull returned every row from them the phone may see. Saving the larger of the two keeps a quiet phone's cursor moving. Saving the last row alone would leave a user who writes nothing below anyone else's newer purged row, and their phone would rebuild on every sync. The tests run this loop for a quiet user.

- **Fresh install:** start from `(0, 0)`.
- **New links and sharing need a backfill.** Rows a person wrote before a link existed were invisible when the phone's cursor passed them, so the normal pull never sends them. When a pulled `coach_links` row shows a link the phone hasn't held as active, it backfills the other person with `rpc('pull_owner', { owner, since_tx, since_rev, max_rows })`:
  - it pages from `(0, 0)` the same way;
  - it returns only what the caller may see (a coach gets the client's rows, a client gets the coach's profile);
  - the saved cursor stays as it was.

  When `share_screening` turns on, the coach's phone backfills just the answers, with `only_tables: ['parq_responses']`. Rows that arrive twice change nothing.

  During a pull from `(0, 0)` (a fresh install or a rebuild), the phone skips the backfill for a link whose `tx` is below that sync's `horizon_tx`. That link was already active when the pull began, so the pull returns its rows anyway. A link made while the pages were coming in still gets its backfill.
- **Sharing turned off:** when a held link's `share_screening` goes from true to false, the coach's phone deletes that client's `parq_responses`. The server stops returning them at once. The updated link row reaches the coach's phone, and it's the cue.
- **Ended coach links:** a `coach_links` row with `active: false` tells the phone to clear what it holds of the other person. When the link ended because an account was deleted, that side of the row is null, so the phone finds the person by the link's `id`.
- **Open transactions:** pulls wait for every transaction that's still writing, so a write transaction left open (a stuck connection, a long scheduled job) holds every phone's pull back until it ends. Keep scheduled jobs short; the nightly purge takes well under a second at this size.
- **The primary only:** call `sync_info`, `pull_changes` and `pull_owner` with POST (supabase-js's default for `rpc`) on the primary database, never routed to a read replica. A replica that lags could miss rows below a `horizon_tx` the primary gave, and the phone would save its cursor past them.
- **Cursor values:** `tx` and `rev` are 64-bit integers. Parse and store them as such (a `long` on Android), never as floating-point numbers.
- **One call per transaction:** a pull never returns rows written in its own transaction. Each RPC from a phone is its own transaction, so this only matters in SQL scripts.

**Why the cursor is `(tx, rev)`, not `rev` alone.** The build plan pulled by rev, but revs can commit out of order. A slow push takes rev 100 and commits after a fast push took rev 101. A phone that pulled in between would move past 100 and never see it. So pull only returns rows from transactions older than every transaction still running, ordered by the writing transaction, then by rev. The tests hold a push open in a second connection to prove a late commit is never skipped.

### Invites, links and the account

- **`create_invite()`** (coaches only) returns `{ ok, code, expires_at }`:
  - the code is 8 characters, with no I, O, 0 or 1;
  - it's valid for 7 days and works once;
  - only its hash is stored;
  - a coach can have at most 20 open invites.
- **`accept_invite(invite_code, share)`** returns `{ ok, link }`, or `{ ok: false, reason }` with `invalid_code` or `too_many_attempts`. After ten wrong codes, further attempts are held for an hour.
- **`end_link(link_id)`:** either side can end a link. The coach loses access at once, and the client's data is untouched.
- **`set_screening_sharing(link_id, share)`:** the client turns sharing of their screening answers on or off. It starts off.
- **`export_my_data()`:** every row the account owns, plus its coach links, as one JSON document (Privacy Act 2020, principle 6).
- **`delete_my_account('delete my account')`:** deletes the account. With it go every row it owns, its invites and its server records, in one transaction. Its coach links end and lose its side, so the other person's phone pulls the ending. Deleting the account in the dashboard does exactly the same, because the clean-up hangs off the account row. Programmes a coach wrote for clients belong to those clients and stay with them.

## Checking it

```sh
pnpm check:supabase
```

The check runs on a throwaway local PostgreSQL 15 or later. It never touches a Supabase project.

1. It creates a temporary cluster that listens only on a socket in a temporary folder.
2. It applies the shim, then every migration, then the tests.
3. It removes the cluster afterwards.
4. It then replays the phone's sync decision vectors (`studio/experiments/sync-client-spec/`) against the real functions on a second throwaway cluster. Each case's server history is built with the migration's own functions, and the real pulls must match the case.

In a root shell (a container), it runs the server as the `postgres` user. Without PostgreSQL it says so and exits 0; set `CHECK_SUPABASE_REQUIRED=1` to make that a failure. The pull-order and retry checks need `dblink` (part of PostgreSQL's contrib). They are skipped, with a message, where it's missing.

The tests cover:

- accounts and the coach role;
- signed-out access;
- invites;
- what each of the four users can read and write, by table, by pull and by push;
- profiles;
- the conflict rules and repeated op_ids;
- the conflict log;
- one entry per day;
- screening sharing;
- pull paging and order;
- ending a link;
- export;
- deletion, by the app and in the dashboard, and what the coach's phone learns;
- invite guessing;
- revoking the coach role;
- the nightly purge, and how far it has purged;
- backfills after a new link, after sharing turns on, and after a re-made link;
- late commits;
- retries after a lock wait.

To confirm the tests have teeth, weaken a policy and run the check again. Twenty-six such breaks were tried by 14 Dec 2026, and every one failed the run.

## Applying it (Josh, development project first)

Nothing here has been applied to a Supabase project yet. When the development project exists (Sydney region):

1. **Apply the migration.** In the project's SQL editor, run `migrations/20261212000000_blackglass_sync.sql` once. Or use the Supabase CLI: `supabase link --project-ref <dev project ref>`, then `supabase db push`. Run `supabase init` first if the CLI asks for `config.toml`.
2. **Make yourself a coach:** `select private.grant_coach('your sign-in email');`
3. **Schedule the nightly purge.** Turn on `pg_cron` under Database → Extensions, then run:
   ```sql
   select cron.schedule('blackglass-purge', '17 15 * * *', 'select private.purge()');
   ```
   pg_cron uses UTC, so 15:17 UTC is about 4 am in Dunedin.
4. **Check account deletion.** Use a synthetic account. If the hosted project refuses the delete from `auth.users`, move account deletion to an Edge Function that calls the admin API. The clean-up still runs, because it hangs off the account row.
5. **Never run `tests/` against a hosted project.** The tests create fake accounts and a `test` schema.

Rules for later migrations:

- Supabase grants new tables and functions in `public` to `anon` and `authenticated` by default. So each migration revokes, then grants exactly what it needs, as this one does.
- Name new functions in the grants at the end.

## Not done yet

- **Phase 4, the phone side** (the outbox, the push and pull loop, the coach screens). It belongs in the private Android source, which stays out of this public repository.
- **Supabase Auth settings** (sign-in method, redirect URLs for `nz.co.blackglass.app`). These are set in the dashboard when the projects exist.
