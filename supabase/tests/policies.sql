-- Policy and sync tests for supabase/migrations, as the Supabase sync build plan asks: four synthetic users (coach A,
-- coach A's client, coach B and an unlinked client), each checked for exactly what they may read and write, including
-- after the coach link ends. Every check is an ASSERT; the first failure stops the run with its message.
-- Run by `pnpm check:supabase` on a throwaway local PostgreSQL, after supabase-shim.sql and the migration.

\set ON_ERROR_STOP on
\pset pager off

\set coach_a  '00000000-0000-4000-8000-0000000000a1'
\set client_a '00000000-0000-4000-8000-0000000000c1'
\set coach_b  '00000000-0000-4000-8000-0000000000b1'
\set client_u '00000000-0000-4000-8000-0000000000d1'
\set coach_c  '00000000-0000-4000-8000-0000000000a2'
\set client_c '00000000-0000-4000-8000-0000000000c2'

create schema test;
create table test.vars (k text primary key, v text);
-- Readable names for the synthetic ids: test.who('client_a'), test.row(3), test.opid(7), and a change builder.
create function test.who(name text) returns uuid language sql immutable as $$
  select case name when 'coach_a' then '00000000-0000-4000-8000-0000000000a1'
                   when 'client_a' then '00000000-0000-4000-8000-0000000000c1'
                   when 'coach_b' then '00000000-0000-4000-8000-0000000000b1'
                   when 'client_u' then '00000000-0000-4000-8000-0000000000d1'
                   when 'coach_c' then '00000000-0000-4000-8000-0000000000a2'
                   when 'client_c' then '00000000-0000-4000-8000-0000000000c2' end::uuid
$$;
create function test.row(n int) returns uuid language sql immutable as $$
  select format('10000000-0000-4000-8000-%s', lpad(n::text, 12, '0'))::uuid
$$;
create function test.opid(n int) returns uuid language sql immutable as $$
  select format('20000000-0000-4000-8000-%s', lpad(n::text, 12, '0'))::uuid
$$;
create function test.change(op int, tbl text, row_n int, payload jsonb, base_rev bigint default null, kind text default 'upsert')
returns jsonb language sql immutable as $$
  select jsonb_strip_nulls(jsonb_build_object('op_id', test.opid(op), 'table', tbl, 'row_id', test.row(row_n),
                                              'op', kind, 'base_rev', base_rev, 'payload', payload))
$$;
-- The phone's sync loop from supabase/README.md, for the signed-in user: sync_info, rebuild from (0, 0) if the saved
-- cursor is below the purge mark, pull in pages of 3 until one comes back short, then save max(last row, horizon).
create function test.sync(saved text) returns jsonb language plpgsql as $$
declare
  info jsonb := public.sync_info();
  c bigint[] := string_to_array(saved, '/')::bigint[];
  rebuilt boolean := false;
  got int;
  pulled int := 0;
  p record;
begin
  if c <> array[0, 0]::bigint[] and row(c[1], c[2]) < row((info->>'purged_tx')::bigint, (info->>'purged_rev')::bigint) then
    rebuilt := true;
    c := array[0, 0]::bigint[];
  end if;
  loop
    got := 0;
    for p in select * from public.pull_changes(c[1], c[2], 3) loop
      got := got + 1;
      pulled := pulled + 1;
      c := array[p.tx, p.rev];
    end loop;
    exit when got < 3;
  end loop;
  if row(c[1], c[2]) < row((info->>'horizon_tx')::bigint, 0::bigint) then
    c := array[(info->>'horizon_tx')::bigint, 0];
  end if;
  return jsonb_build_object('rebuilt', rebuilt, 'rows', pulled, 'cursor', format('%s/%s', c[1], c[2]));
end $$;
grant usage on schema test to authenticated;
grant select, insert, update on test.vars to authenticated;
grant execute on all functions in schema test to authenticated;

insert into auth.users (id, email) values
  (:'coach_a', 'coach-a@example.test'), (:'client_a', 'client-a@example.test'),
  (:'coach_b', 'coach-b@example.test'), (:'client_u', 'client-u@example.test');

do $$ begin
  perform private.grant_coach('coach-a@example.test');
  perform private.grant_coach('coach-b@example.test');
  assert (select count(*) from public.profiles) = 4, 'every new account gets a profile';
  assert (select role from public.profiles where id = test.who('coach_a')) = 'coach', 'grant_coach gives coach A the coach role';
  assert (select role from public.profiles where id = test.who('client_a')) = 'client', 'a new account is a client';
  raise notice 'ok   accounts: four profiles; the owner granted two coaches';
end $$;

-- Signed out: nothing.
set role anon;
do $$ begin
  begin perform count(*) from public.sessions; raise exception 'anon read sessions'; exception when insufficient_privilege then null; end;
  begin perform count(*) from public.profiles; raise exception 'anon read profiles'; exception when insufficient_privilege then null; end;
  begin perform public.pull_changes(0, 0, 10); raise exception 'anon called pull_changes'; exception when insufficient_privilege then null; end;
  begin perform public.push_changes('[]'::jsonb); raise exception 'anon called push_changes'; exception when insufficient_privilege then null; end;
  begin perform public.pull_owner(test.who('client_a')); raise exception 'anon called pull_owner'; exception when insufficient_privilege then null; end;
  begin perform public.sync_info(); raise exception 'anon called sync_info'; exception when insufficient_privilege then null; end;
  raise notice 'ok   signed out: no table and no function can be reached';
end $$;
reset role;

-- Roles can't be self-granted, and only a coach makes invites.
set request.jwt.claim.sub = :'client_a';
set role authenticated;
do $$ begin
  begin update public.profiles set role = 'coach' where id = test.who('client_a'); raise exception 'a client changed their own role';
  exception when insufficient_privilege then null; end;
  begin perform private.grant_coach('client-a@example.test'); raise exception 'a client called grant_coach';
  exception when insufficient_privilege then null; end;
  begin perform public.create_invite(); raise exception 'a client created an invite';
  exception when insufficient_privilege then null; end;
  begin perform count(*) from private.sync_ops; raise exception 'a client read private.sync_ops';
  exception when insufficient_privilege then null; end;
  begin perform count(*) from private.conflict_log; raise exception 'a client read private.conflict_log';
  exception when insufficient_privilege then null; end;
  raise notice 'ok   roles: a client can''t make themselves a coach, create invites or read server records';
end $$;
reset role;

-- Invites: coach A makes one; their client accepts it, sharing screening answers off by default.
set request.jwt.claim.sub = :'coach_a';
set role authenticated;
do $$ declare r jsonb; begin
  r := public.create_invite();
  assert (r->>'ok')::boolean and r->>'code' ~ '^[A-HJ-NP-Z2-9]{8}$', format('an 8-character code: %s', r);
  insert into test.vars values ('code', r->>'code');
  r := public.accept_invite(r->>'code');
  assert not (r->>'ok')::boolean, 'a coach can''t accept their own invite';
  raise notice 'ok   invite: coach A gets an 8-character code';
end $$;
reset role;

set request.jwt.claim.sub = :'client_a';
set role authenticated;
do $$ declare r jsonb; begin
  r := public.accept_invite(lower((select v from test.vars where k = 'code')));
  assert (r->>'ok')::boolean, format('client A accepts (case doesn''t matter): %s', r);
  assert (r->'link'->>'active')::boolean and not (r->'link'->>'share_screening')::boolean, 'the link is active and not sharing screening';
  insert into test.vars values ('link', r->'link'->>'id');
  r := public.accept_invite((select v from test.vars where k = 'code'));
  assert r->>'reason' = 'invalid_code', 'a code works once';
  raise notice 'ok   invite: client A accepts once; screening sharing starts off';
end $$;
reset role;

-- Client A logs a session, a set, food, readiness and screening answers. Owner and author default to them.
set request.jwt.claim.sub = :'client_a';
set role authenticated;
do $$ declare r jsonb; begin
  r := public.push_changes(jsonb_build_array(
    test.change(1, 'sessions', 1, '{"data": {"name": "Push A"}}'),
    test.change(2, 'set_logs', 2, jsonb_build_object('data', jsonb_build_object('session', test.row(1), 'kg', 100, 'reps', 5))),
    test.change(3, 'food_entries', 3, '{"data": {"name": "Oats", "kcal": 389}}'),
    test.change(4, 'readiness', 4, '{"day": "2026-12-01", "data": {"score": 7}}'),
    test.change(5, 'parq_responses', 5, '{"data": {"answers": [false, false, false, false, false, false, false]}}')));
  assert (select bool_and(e->>'status' = 'applied') from jsonb_array_elements(r) e), format('all five applied: %s', r);
  assert (select author_id from public.sessions where id = test.row(1)) = test.who('client_a'), 'author defaults to the signed-in client';
  assert (select screening_complete from public.profiles where id = test.who('client_a')), 'screening is marked complete';
  raise notice 'ok   push: client A''s session, set, food, readiness and screening rows are stored';
end $$;
reset role;

-- Coach A reads their client's training and food, sees that screening is complete, but not the answers.
set request.jwt.claim.sub = :'coach_a';
set role authenticated;
do $$ declare r jsonb; begin
  assert (select count(*) from public.sessions) = 1 and (select count(*) from public.set_logs) = 1
     and (select count(*) from public.food_entries) = 1 and (select count(*) from public.readiness) = 1,
     'coach A reads the client''s session, set, food and readiness';
  assert (select count(*) from public.parq_responses) = 0, 'screening answers stay private until shared';
  assert (select screening_complete from public.profiles where id = test.who('client_a')), 'coach A sees screening is complete';
  assert (select count(*) from public.profiles) = 2, 'coach A sees their own profile and their client''s';
  r := public.push_changes(jsonb_build_array(
    test.change(6, 'programs', 6, jsonb_build_object('owner_id', test.who('client_a'), 'data', '{"name": "LEAN 55"}'::jsonb)),
    test.change(7, 'set_logs', 8, jsonb_build_object('owner_id', test.who('client_a'), 'data', '{"kg": 200}'::jsonb))));
  assert r->0->>'status' = 'applied', format('coach A writes a programme for the client: %s', r->0);
  assert r->1->>'reason' = 'not_allowed', format('coach A can''t log sets for the client: %s', r->1);
  begin
    insert into public.food_entries (id, owner_id, author_id) values (test.row(9), test.who('client_a'), test.who('coach_a'));
    raise exception 'coach A inserted a food entry for the client';
  exception when insufficient_privilege then null;
  end;
  raise notice 'ok   coach A: reads the client''s history, writes their programme, can''t write their logs';
end $$;
reset role;

-- Client A reads the coach's programme but can't change it (they'd copy it), by push or by a direct update.
set request.jwt.claim.sub = :'client_a';
set role authenticated;
do $$ declare r jsonb; begin
  assert (select data->>'name' from public.programs where id = test.row(6)) = 'LEAN 55', 'client A reads the programme';
  r := public.push_changes(jsonb_build_array(test.change(8, 'programs', 6, '{"data": {"name": "Mine now"}}',
                                                         (select rev from public.programs where id = test.row(6)))));
  assert r->0->>'reason' = 'not_allowed', format('push to a coach-written row is refused: %s', r);
  update public.programs set data = '{"name": "Mine now"}' where id = test.row(6);
  assert (select data->>'name' from public.programs where id = test.row(6)) = 'LEAN 55', 'a direct update changes nothing';
  raise notice 'ok   client A: can''t edit the programme coach A wrote';
end $$;
reset role;

-- Coach B and the unlinked client see nothing of client A's, by table, by pull or by push.
set request.jwt.claim.sub = :'coach_b';
set role authenticated;
do $$ declare r jsonb; begin
  assert (select count(*) from public.sessions) + (select count(*) from public.set_logs) + (select count(*) from public.food_entries)
       + (select count(*) from public.readiness) + (select count(*) from public.programs) + (select count(*) from public.parq_responses) = 0,
       'coach B reads nothing of client A''s';
  assert (select count(*) from public.profiles) = 1, 'coach B sees only their own profile';
  assert not exists (select 1 from public.pull_changes(0, 0, 1000) p where p.row_data->>'owner_id' = test.who('client_a')::text),
       'coach B pulls nothing of client A''s';
  r := public.push_changes(jsonb_build_array(test.change(9, 'programs', 10, jsonb_build_object('owner_id', test.who('client_a')))));
  assert r->0->>'reason' = 'not_allowed', format('coach B can''t write a programme for client A: %s', r);
  raise notice 'ok   coach B: no access to an unlinked client';
end $$;
reset role;

set request.jwt.claim.sub = :'client_u';
set role authenticated;
do $$ declare r jsonb; begin
  assert (select count(*) from public.sessions) + (select count(*) from public.set_logs) + (select count(*) from public.programs) = 0,
       'the unlinked client reads nothing of client A''s';
  r := public.push_changes(jsonb_build_array(test.change(10, 'sessions', 1, '{"data": {"name": "hijack"}}')));
  assert r->0->>'reason' = 'not_allowed', format('a row id that belongs to someone else is refused: %s', r);
  r := public.accept_invite((select v from test.vars where k = 'code'));
  assert r->>'reason' = 'invalid_code', 'a used code doesn''t work for anyone else';
  raise notice 'ok   unlinked client: no access, and can''t take over another client''s row id';
end $$;
reset role;

-- Client A renames their profile; a role in the same change is ignored. Server columns can't be faked.
set request.jwt.claim.sub = :'client_a';
set role authenticated;
do $$ declare r jsonb; begin
  r := public.push_changes(jsonb_build_array(jsonb_build_object('op_id', test.opid(11), 'table', 'profiles',
         'row_id', test.who('client_a'), 'base_rev', (select rev from public.profiles where id = test.who('client_a')),
         'payload', '{"display_name": "Client A", "role": "coach"}'::jsonb)));
  assert r->0->>'status' = 'applied', format('the profile change applies: %s', r);
  assert (select display_name || '/' || role from public.profiles where id = test.who('client_a')) = 'Client A/client',
       'the name changes and the role doesn''t';
  update public.food_entries set rev = 1, updated_at = '2000-01-01' where id = test.row(3);
  assert (select rev > 1 and updated_at > '2001-01-01' from public.food_entries where id = test.row(3)), 'rev and updated_at are set by the server';
  begin
    update public.food_entries set owner_id = test.who('client_u') where id = test.row(3);
    raise exception 'a row was moved to another owner';
  exception when check_violation or insufficient_privilege then null;
  end;
  raise notice 'ok   profile: names change, roles don''t; rev, updated_at and owner can''t be faked';
end $$;
reset role;
-- Not even a coach with two clients, or the owner in the SQL editor, can move a row from one client to another.
do $$ begin
  begin
    update public.programs set owner_id = test.who('client_u') where id = test.row(6);
    raise exception 'a programme was moved to another client';
  exception when check_violation then null;
  end;
end $$;

-- Conflicts on one session row, settled by rev, never by device clocks.
set request.jwt.claim.sub = :'client_a';
set role authenticated;
do $$ declare r jsonb; r14 jsonb; rev0 bigint; rev_now bigint; begin
  rev0 := (select rev from public.sessions where id = test.row(1));
  r := public.push_changes(jsonb_build_array(test.change(12, 'sessions', 1, '{"data": {"name": "Push A, edited"}}', rev0)));
  assert r->0->>'status' = 'applied' and not (r->0->>'overwrote')::boolean, format('an edit from the current rev applies: %s', r);
  r14 := public.push_changes(jsonb_build_array(test.change(14, 'sessions', 1, '{"data": {"name": "Push A, phone 2"}}', rev0)));
  assert r14->0->>'status' = 'applied' and (r14->0->>'overwrote')::boolean, format('an edit from an older rev wins and is flagged: %s', r14);
  r := public.push_changes(jsonb_build_array(test.change(15, 'sessions', 1, '{}', rev0, 'tombstone')));
  assert r->0->>'reason' = 'stale_delete' and r->0->'server_row'->'data'->>'name' = 'Push A, phone 2',
       format('a delete from an older rev is refused, with the server''s row: %s', r);
  assert not (select deleted from public.sessions where id = test.row(1)), 'the session survives the old delete';
  rev_now := (select rev from public.sessions where id = test.row(1));
  r := public.push_changes(jsonb_build_array(test.change(14, 'sessions', 1, '{"data": {"name": "Push A, phone 2"}}', rev0)));
  assert r = r14 and (select rev from public.sessions where id = test.row(1)) = rev_now,
       'the same change sent twice gets the first result and changes nothing';
  r := public.push_changes(jsonb_build_array(test.change(16, 'sessions', 1, '{}', rev_now, 'tombstone')));
  assert r->0->>'status' = 'applied' and (select deleted from public.sessions where id = test.row(1)), 'a delete from the current rev applies';
  r := public.push_changes(jsonb_build_array(test.change(20, 'sessions', 13, '{}', null, 'tombstone')));
  assert r->0->>'status' = 'applied' and not exists (select 1 from public.sessions where id = test.row(13)),
       format('deleting a row the server never had changes nothing: %s', r);
  raise notice 'ok   conflicts: current rev applies; older edit wins and is logged; older delete refused; repeats are no-ops';
end $$;
reset role;

-- The conflict copy can't be forged: log_conflict reads the row itself, and only for someone who could write it.
set request.jwt.claim.sub = :'coach_b';
set role authenticated;
do $$ begin
  begin
    perform private.log_conflict('sessions', test.row(1), test.opid(98), 'overwritten');
    raise exception 'coach B logged a copy of client A''s session';
  exception when insufficient_privilege then null;
  end;
  begin
    perform private.log_conflict('auth.users', test.row(1), test.opid(98), 'overwritten');
    raise exception 'log_conflict read a table that isn''t synced';
  exception when invalid_parameter_value then null;
  end;
  raise notice 'ok   conflict log: an outsider can''t write to it, and it only reads synced tables';
end $$;
reset role;
do $$ begin
  assert (select count(*) from private.conflict_log where row_id = test.row(1) and reason = 'overwritten') = 1, 'the overwritten version is kept';
  assert (select overwritten->'data'->>'name' from private.conflict_log where row_id = test.row(1)) = 'Push A, edited', 'it holds the edit that lost';
end $$;

-- Two phones each made a readiness entry for 1 December offline: the later arrival keeps the day.
set request.jwt.claim.sub = :'client_a';
set role authenticated;
do $$ declare r jsonb; begin
  r := public.push_changes(jsonb_build_array(test.change(17, 'readiness', 7, '{"day": "2026-12-01", "data": {"score": 9}}')));
  assert r->0->>'status' = 'applied', format('the second phone''s entry applies: %s', r);
  assert (select deleted from public.readiness where id = test.row(4)), 'the first entry becomes a tombstone';
  assert (select count(*) from public.readiness where not deleted) = 1, 'one live entry for the day';
  r := public.push_changes(jsonb_build_array(test.change(21, 'readiness', 4, '{"day": "2026-12-01", "data": {"score": 6}}',
                                                         (select rev from public.readiness where id = test.row(4)) - 1)));
  assert r->0->>'reason' = 'duplicate_day', format('an old edit can''t bring back a second entry for the day: %s', r);
  assert (select count(*) from public.readiness where not deleted) = 1, 'still one live entry for the day';
  raise notice 'ok   one per day: the later readiness entry keeps 1 December';
end $$;
reset role;

-- Client A shares screening answers; coach A can then read them.
set request.jwt.claim.sub = :'client_a';
set role authenticated;
do $$ begin
  assert (public.set_screening_sharing((select v from test.vars where k = 'link')::uuid, true)->>'ok')::boolean, 'sharing turns on';
end $$;
reset role;
set request.jwt.claim.sub = :'coach_a';
set role authenticated;
do $$ declare ordered boolean; c_tx bigint := 0; c_rev bigint := 0; got int; walked int := 0; page_row record; begin
  assert (select count(*) from public.parq_responses) = 1, 'coach A reads screening answers once shared';
  assert exists (select 1 from public.pull_changes(0, 0, 1000) p where p.table_name = 'sessions' and p.row_data->>'owner_id' = test.who('client_a')::text),
       'coach A pulls the client''s sessions';
  select bool_and(row(x.tx, x.rev) > row(x.ptx, x.prev)) into ordered
  from (select q.tx, q.rev, lag(q.tx) over w ptx, lag(q.rev) over w prev
        from public.pull_changes(0, 0, 1000) with ordinality as q(t, tx, rev, d, n) window w as (order by q.n)) x
  where x.ptx is not null;
  assert ordered, 'pulls come in (tx, rev) order';
  loop  -- the phone's loop: pages of 3 from the last row it saw, until a page comes back short
    got := 0;
    for page_row in select * from public.pull_changes(c_tx, c_rev, 3) loop
      got := got + 1; walked := walked + 1; c_tx := page_row.tx; c_rev := page_row.rev;
    end loop;
    exit when got < 3;
  end loop;
  assert walked = (select count(*) from public.pull_changes(0, 0, 1000)) and walked > 6, format('paging walks every row once (%s)', walked);
  assert not exists (select 1 from public.pull_changes(c_tx, c_rev, 1000)), 'the cursor skips rows already pulled';
  raise notice 'ok   sharing and pull: screening answers once shared; pulls paged, ordered and resumable';
end $$;
reset role;

-- The client ends the link: coach A loses access at once, and the client's data is untouched.
set request.jwt.claim.sub = :'client_a';
set role authenticated;
do $$ begin
  assert (public.end_link((select v from test.vars where k = 'link')::uuid)->>'ok')::boolean, 'the client ends the link';
end $$;
reset role;
set request.jwt.claim.sub = :'coach_a';
set role authenticated;
do $$ begin
  assert (select count(*) from public.sessions) + (select count(*) from public.set_logs) + (select count(*) from public.food_entries)
       + (select count(*) from public.readiness) + (select count(*) from public.programs) + (select count(*) from public.parq_responses) = 0,
       'coach A reads nothing once the link ends';
  assert not exists (select 1 from public.pull_changes(0, 0, 1000) p where p.table_name <> 'coach_links' and p.row_data->>'owner_id' = test.who('client_a')::text),
       'coach A pulls nothing of the client''s once the link ends';
  assert exists (select 1 from public.pull_changes(0, 0, 1000) p where p.table_name = 'coach_links' and not (p.row_data->>'active')::boolean),
       'coach A pulls the ended link, so the phone can clear the client';
  assert (select count(*) from public.profiles) = 1, 'coach A no longer sees the client''s profile';
  raise notice 'ok   end link: coach A loses access at once and pulls the ended link';
end $$;
reset role;

-- The unlinked client logs a little, so the export and deletion checks have someone else's rows around.
set request.jwt.claim.sub = :'client_u';
set role authenticated;
do $$ declare r jsonb; begin
  r := public.push_changes(jsonb_build_array(test.change(18, 'sessions', 11, '{"data": {"name": "Legs"}}'),
                                             test.change(19, 'food_entries', 12, '{"data": {"name": "Rice"}}')));
  assert (select bool_and(e->>'status' = 'applied') from jsonb_array_elements(r) e), format('client U''s rows apply: %s', r);
end $$;
reset role;

-- Export: every row client A owns, and nothing of anyone else's.
set request.jwt.claim.sub = :'client_a';
set role authenticated;
do $$ declare r jsonb; begin
  r := public.export_my_data();
  assert r->'profile'->>'display_name' = 'Client A', 'the export has the profile';
  assert jsonb_array_length(r->'tables'->'sessions') = 1 and jsonb_array_length(r->'tables'->'set_logs') = 1
     and jsonb_array_length(r->'tables'->'food_entries') = 1 and jsonb_array_length(r->'tables'->'readiness') = 2
     and jsonb_array_length(r->'tables'->'parq_responses') = 1 and jsonb_array_length(r->'tables'->'programs') = 1,
     format('the export has every row client A owns: %s', r->'tables');
  assert position(test.who('client_u')::text in r::text) = 0 and position(test.row(11)::text in r::text) = 0,
       'the export has nothing of client U''s';
  assert jsonb_array_length(r->'coach_links') = 1, 'the export lists the coach link';
  raise notice 'ok   export: every row client A owns, nothing else';
end $$;
reset role;

-- Coach B takes client U on, so the deletion check can show what a coach's phone learns when a client leaves.
set request.jwt.claim.sub = :'coach_b';
set role authenticated;
do $$ begin
  insert into test.vars values ('code_b', public.create_invite()->>'code');
end $$;
reset role;
set request.jwt.claim.sub = :'client_u';
set role authenticated;
do $$ declare r jsonb; begin
  r := public.accept_invite((select v from test.vars where k = 'code_b'));
  assert (r->>'ok')::boolean, format('client U accepts coach B: %s', r);
  insert into test.vars values ('link_b', r->'link'->>'id');
end $$;
reset role;
set request.jwt.claim.sub = :'coach_b';
set role authenticated;
do $$ begin
  assert (select count(*) from public.sessions) = 1 and (select count(*) from public.profiles) = 2, 'coach B now reads client U''s rows';
end $$;
reset role;

-- Delete: needs the typed confirmation, then removes everything the account owns and the account itself.
set request.jwt.claim.sub = :'client_u';
set role authenticated;
do $$ begin
  begin perform public.delete_my_account('yes'); raise exception 'deleted without the typed confirmation';
  exception when invalid_parameter_value then null; end;
  assert (public.delete_my_account('delete my account')->>'ok')::boolean, 'the account deletes';
end $$;
reset role;
do $$ declare t text; n bigint; total bigint := 0; begin
  foreach t in array private.synced_tables() loop
    execute format('select count(*) from public.%I where owner_id = $1 or author_id = $1', t) into n using test.who('client_u');
    total := total + n;
  end loop;
  total := total + (select count(*) from public.coach_links where coach_id = test.who('client_u') or client_id = test.who('client_u'))
                 + (select count(*) from private.sync_ops where user_id = test.who('client_u'))
                 + (select count(*) from private.invite_failures where user_id = test.who('client_u'))
                 + (select count(*) from private.conflict_log where owner_id = test.who('client_u') or by_user = test.who('client_u'))
                 + (select count(*) from auth.users where id = test.who('client_u'));
  assert total = 0, format('%s rows of client U''s remain', total);
  assert (select count(*) from public.set_logs where owner_id = test.who('client_a')) = 1, 'client A''s data is untouched';
  raise notice 'ok   delete: nothing of client U''s remains anywhere; client A''s data is untouched';
end $$;
set request.jwt.claim.sub = :'coach_b';
set role authenticated;
do $$ declare link jsonb; begin
  select p.row_data into link from public.pull_changes(0, 0, 1000) p
  where p.table_name = 'coach_links' and p.row_data->>'id' = (select v from test.vars where k = 'link_b');
  assert link is not null and not (link->>'active')::boolean and link->>'client_id' is null,
       format('coach B pulls the ended link, without the deleted client: %s', link);
  assert not exists (select 1 from public.pull_changes(0, 0, 1000) p
                     where p.table_name <> 'coach_links' and p.row_data->>'owner_id' = test.who('client_u')::text),
       'coach B pulls nothing else of the deleted client''s';
  raise notice 'ok   delete: the coach''s phone pulls the ended link, so it can clear the deleted client';
end $$;
reset role;

-- Invite codes can't be guessed at speed: ten wrong codes in an hour, then the eleventh is refused unchecked.
set request.jwt.claim.sub = :'coach_b';
set role authenticated;
do $$ declare r jsonb; begin
  for i in 1..10 loop r := public.accept_invite('WRONG' || i); end loop;
  assert r->>'reason' = 'invalid_code', 'wrong codes are refused';
  r := public.accept_invite('ANYTHING');
  assert r->>'reason' = 'too_many_attempts', format('the eleventh attempt in an hour is held: %s', r);
  raise notice 'ok   invites: wrong codes are refused, and repeated guessing is held';
end $$;
reset role;

-- The owner can take the coach role back; that ends the coach's links.
do $$ begin
  perform private.revoke_coach('coach-a@example.test');
  assert (select role from public.profiles where id = test.who('coach_a')) = 'client', 'revoke_coach makes them a client';
  raise notice 'ok   owner: revoke_coach removes the coach role';
end $$;

-- Josh deletes coach B's account in the dashboard: the same clean-up happens without delete_my_account.
do $$ begin
  assert (select count(*) from private.invite_failures where user_id = test.who('coach_b')) > 0, 'coach B has failed attempts on record';
  delete from auth.users where id = test.who('coach_b');
  assert (select count(*) from public.profiles where id = test.who('coach_b')) = 0
     and (select count(*) from private.invite_failures where user_id = test.who('coach_b')) = 0
     and (select count(*) from private.invites where coach_id = test.who('coach_b')) = 0
     and (select count(*) from public.coach_links where coach_id = test.who('coach_b')) = 0,
     'nothing of coach B''s remains after a dashboard deletion';
  raise notice 'ok   dashboard deletion: the same clean-up as delete_my_account';
end $$;

-- The nightly purge: tombstones after 90 days, op results after 7, conflict copies after 30, orphaned links after 90.
set session_replication_role = replica;  -- lets the test backdate rows past the stamp trigger
update public.sessions set updated_at = now() - interval '91 days' where id = test.row(1);
update private.sync_ops set created_at = now() - interval '8 days' where op_id = test.opid(1);
update private.conflict_log set logged_at = now() - interval '31 days' where row_id = test.row(1);
update public.coach_links set ended_at = now() - interval '91 days'
where id in (select v::uuid from test.vars where k in ('link', 'link_b'));
reset session_replication_role;
-- The latest (tx, rev) among what will be purged: the old tombstone, or the link whose coach account was deleted.
insert into test.vars
select 'mark', format('%s/%s', m.tx, m.rev)
from (select tx, rev from public.sessions where id = test.row(1)
      union all select tx, rev from public.coach_links where id = (select v::uuid from test.vars where k = 'link_b')
      order by 1 desc, 2 desc limit 1) m;
do $$ declare r jsonb; begin
  r := private.purge();
  assert (r->>'tombstones')::int = 1, format('one tombstone is old enough: %s', r);
  assert not exists (select 1 from public.sessions where id = test.row(1)), 'the old tombstone is purged';
  assert exists (select 1 from public.readiness where id = test.row(4) and deleted), 'a recent tombstone stays';
  assert not exists (select 1 from private.sync_ops where op_id = test.opid(1))
     and exists (select 1 from private.sync_ops where op_id = test.opid(2)), 'only op results older than 7 days go';
  assert not exists (select 1 from private.conflict_log where row_id = test.row(1))
     and exists (select 1 from private.conflict_log where reason = 'same_day'), 'only conflict copies older than 30 days go';
  assert not exists (select 1 from public.coach_links where id = (select v::uuid from test.vars where k = 'link_b'))
     and exists (select 1 from public.coach_links where id = (select v::uuid from test.vars where k = 'link')),
     'an old link with a deleted side goes; an old link between two accounts stays';
  assert (select format('%s/%s', s.purged_tx, s.purged_rev) from private.sync_state s) = (select v from test.vars where k = 'mark'),
       'the purge records how far it removed deleted rows';
  raise notice 'ok   purge: only what''s past its time goes';
end $$;
set request.jwt.claim.sub = :'client_a';
set role authenticated;
do $$ declare info jsonb; begin
  info := public.sync_info();
  assert format('%s/%s', info->>'purged_tx', info->>'purged_rev') = (select v from test.vars where k = 'mark')
     and (info->>'horizon_tx')::bigint > (info->>'purged_tx')::bigint and info ? 'server_time',
       format('sync_info tells a phone how far deletions have been purged: %s', info);
  raise notice 'ok   sync_info: a phone can tell when its cursor is older than the purge';
end $$;
reset role;

-- A quiet phone. Coach A (a client since revoke_coach) has written nothing since before the purged rows, so their
-- newest row is below the purge mark. Saving max(last row, horizon) after each sync, the first sync is a normal pull,
-- the next ones pull nothing, and none rebuilds. A cursor from before the purged deletions rebuilds once.
set request.jwt.claim.sub = :'coach_a';
set role authenticated;
do $$ declare s jsonb; last_row bigint[]; mark bigint[] := string_to_array((select v from test.vars where k = 'mark'), '/')::bigint[]; begin
  select array[q.tx, q.rev] into last_row from public.pull_changes(0, 0, 1000) with ordinality q(t, tx, rev, d, n) order by q.n desc limit 1;
  assert row(last_row[1], last_row[2]) < row(mark[1], mark[2]),
       'coach A''s newest row is older than the purge mark, so a last-row cursor would rebuild on every sync';
  s := test.sync('0/0');
  assert not (s->>'rebuilt')::boolean and (s->>'rows')::int > 0, format('a fresh install pulls everything: %s', s);
  insert into test.vars values ('quiet_cursor', s->>'cursor');
end $$;
do $$ declare s jsonb; begin
  s := test.sync((select v from test.vars where k = 'quiet_cursor'));
  assert not (s->>'rebuilt')::boolean and (s->>'rows')::int = 0, format('the next sync neither rebuilds nor re-sends anything: %s', s);
  s := test.sync(s->>'cursor');
  assert not (s->>'rebuilt')::boolean, format('nor does the one after: %s', s);
  s := test.sync('1/1');
  assert (s->>'rebuilt')::boolean, format('a cursor from before the purged deletions rebuilds: %s', s);
  s := test.sync(s->>'cursor');
  assert not (s->>'rebuilt')::boolean, format('once, and then syncs normally: %s', s);
  raise notice 'ok   quiet phone: no rebuild loop; a cursor older than the purge rebuilds once';
end $$;
reset role;

-- Backfill. A coach's phone has already pulled past a client's older rows when they link, so its normal pull never
-- sends them; pull_owner does, and screening answers once shared. The client's phone backfills the coach's profile.
insert into auth.users (id, email) values (:'coach_c', 'coach-c@example.test'), (:'client_c', 'client-c@example.test');
do $$ begin perform private.grant_coach('coach-c@example.test'); end $$;
set request.jwt.claim.sub = :'client_c';
set role authenticated;
do $$ declare r jsonb; begin
  r := public.push_changes(jsonb_build_array(test.change(40, 'sessions', 40, '{"data": {"name": "Old session"}}'),
                                             test.change(41, 'parq_responses', 41, '{"data": {"answers": []}}')));
  assert (select bool_and(e->>'status' = 'applied') from jsonb_array_elements(r) e), format('client C logs before any link: %s', r);
end $$;
reset role;
set request.jwt.claim.sub = :'coach_c';
set role authenticated;
do $$ declare r jsonb; begin
  r := public.push_changes(jsonb_build_array(
    jsonb_build_object('op_id', test.opid(42), 'table', 'profiles', 'row_id', test.who('coach_c'),
                       'base_rev', (select rev from public.profiles where id = test.who('coach_c')), 'payload', '{"display_name": "Coach C"}'::jsonb),
    test.change(43, 'sessions', 43, '{"data": {"name": "Coach C training"}}')));
  assert (select bool_and(e->>'status' = 'applied') from jsonb_array_elements(r) e), format('coach C names themselves and trains: %s', r);
end $$;
reset role;
set request.jwt.claim.sub = :'client_c';
set role authenticated;
do $$ declare r jsonb; begin
  r := public.push_changes(jsonb_build_array(test.change(44, 'sessions', 44, '{"data": {"name": "New session"}}')));
  assert r->0->>'status' = 'applied', format('client C logs again: %s', r);
end $$;
do $$ declare c record; begin  -- a separate transaction, as each call from a phone is: a pull never sees its own writes
  select q.tx, q.rev into c from public.pull_changes(0, 0, 1000) with ordinality q(t, tx, rev, d, n) order by q.n desc limit 1;
  insert into test.vars values ('client_c_cursor', format('%s/%s', c.tx, c.rev));
end $$;
reset role;
set request.jwt.claim.sub = :'coach_c';
set role authenticated;
do $$ declare c record; begin
  select q.tx, q.rev into c from public.pull_changes(0, 0, 1000) with ordinality q(t, tx, rev, d, n) order by q.n desc limit 1;
  insert into test.vars values ('coach_c_cursor', format('%s/%s', c.tx, c.rev)), ('code_c', public.create_invite()->>'code');
end $$;
reset role;
set request.jwt.claim.sub = :'client_c';
set role authenticated;
do $$ declare r jsonb; begin
  r := public.accept_invite((select v from test.vars where k = 'code_c'));
  assert (r->>'ok')::boolean, format('client C accepts coach C: %s', r);
  insert into test.vars values ('link_c', r->'link'->>'id');
end $$;
reset role;
set request.jwt.claim.sub = :'coach_c';
set role authenticated;
do $$ declare cur text[] := string_to_array((select v from test.vars where k = 'coach_c_cursor'), '/'); got text[]; c record; begin
  select array_agg(coalesce(q.d->'data'->>'name', q.t) order by q.n) into got
  from public.pull_changes(cur[1]::bigint, cur[2]::bigint, 1000) with ordinality q(t, tx, rev, d, n);
  assert 'coach_links' = any (got) and 'New session' = any (got) and not ('Old session' = any (got)),
       format('the normal pull brings the link and newer rows, but not the client''s older ones: %s', got);
  select q.tx, q.rev into c from public.pull_changes(cur[1]::bigint, cur[2]::bigint, 1000) with ordinality q(t, tx, rev, d, n)
  order by q.n desc limit 1;
  update test.vars set v = format('%s/%s', c.tx, c.rev) where k = 'coach_c_cursor';
  select array_agg(z.v order by z.v) into got  -- sorted: the screening flag re-stamped the profile after "Old session"
  from (select q.t || ':' || coalesce(q.d->'data'->>'name', q.d->>'id') v
        from public.pull_owner(test.who('client_c'), 0, 0, 1000) with ordinality q(t, tx, rev, d, n)) z;
  assert got = array['profiles:' || test.who('client_c'), 'sessions:New session', 'sessions:Old session'],
       format('pull_owner backfills the client''s rows, without unshared screening answers: %s', got);
  raise notice 'ok   backfill: a new link''s older rows come through pull_owner, screening answers stay unshared';
end $$;
reset role;
set request.jwt.claim.sub = :'client_c';
set role authenticated;
do $$ declare cur text[] := string_to_array((select v from test.vars where k = 'client_c_cursor'), '/'); got text[]; begin
  assert not exists (select 1 from public.pull_changes(cur[1]::bigint, cur[2]::bigint, 1000) q where q.table_name = 'profiles'),
       'the client''s normal pull doesn''t bring the coach''s profile: it was written before the client''s cursor';
  select array_agg(q.t || ':' || coalesce(q.d->>'display_name', q.d->'data'->>'name') order by q.n) into got
  from public.pull_owner(test.who('coach_c'), 0, 0, 1000) with ordinality q(t, tx, rev, d, n);
  assert got = array['profiles:Coach C'], format('pull_owner brings the coach''s profile and nothing else of theirs: %s', got);
  assert (public.set_screening_sharing((select v::uuid from test.vars where k = 'link_c'), true)->>'ok')::boolean, 'sharing turns on';
end $$;
reset role;
set request.jwt.claim.sub = :'coach_c';
set role authenticated;
do $$ declare cur text[] := string_to_array((select v from test.vars where k = 'coach_c_cursor'), '/'); got text[]; begin
  select array_agg(q.t order by q.n) into got from public.pull_changes(cur[1]::bigint, cur[2]::bigint, 1000) with ordinality q(t, tx, rev, d, n);
  assert got = array['coach_links'], format('turning sharing on syncs only the link: %s', got);
  select array_agg(q.t || ':' || (q.d->>'id') order by q.n) into got
  from public.pull_owner(test.who('client_c'), 0, 0, 1000, array['parq_responses']) with ordinality q(t, tx, rev, d, n);
  assert got = array['parq_responses:' || test.row(41)], format('pull_owner backfills the screening answers once shared: %s', got);
  raise notice 'ok   backfill: shared screening answers come through pull_owner; the client gets the coach''s profile';
end $$;
reset role;
-- The client turns sharing off again. The coach's next pull brings the link with share_screening false, which is the
-- phone's cue to delete that client's screening answers, and the server stops returning them at once.
set request.jwt.claim.sub = :'client_c';
set role authenticated;
do $$ begin
  assert (public.set_screening_sharing((select v::uuid from test.vars where k = 'link_c'), false)->>'ok')::boolean, 'sharing turns off';
end $$;
reset role;
set request.jwt.claim.sub = :'coach_c';
set role authenticated;
do $$ declare cur text[] := string_to_array((select v from test.vars where k = 'coach_c_cursor'), '/'); link jsonb; begin
  select q.row_data into link from public.pull_changes(cur[1]::bigint, cur[2]::bigint, 1000) q where q.table_name = 'coach_links';
  assert link is not null and (link->>'active')::boolean and not (link->>'share_screening')::boolean,
       format('the coach''s pull brings the link with sharing off: %s', link);
  assert (select count(*) from public.parq_responses) = 0
     and not exists (select 1 from public.pull_owner(test.who('client_c'), 0, 0, 1000, array['parq_responses'])),
       'the screening answers are no longer readable or pulled';
  raise notice 'ok   sharing off: the coach''s pull carries the cue to delete the answers; the server stops returning them';
end $$;
reset role;
-- The client ends the link: nothing to backfill. A new link brings it all back, screening answers unshared again.
set request.jwt.claim.sub = :'client_c';
set role authenticated;
do $$ begin
  assert (public.end_link((select v::uuid from test.vars where k = 'link_c'))->>'ok')::boolean, 'client C ends the link';
end $$;
reset role;
set request.jwt.claim.sub = :'coach_c';
set role authenticated;
do $$ begin
  assert not exists (select 1 from public.pull_owner(test.who('client_c'), 0, 0, 1000)), 'an ended link backfills nothing';
  update test.vars set v = public.create_invite()->>'code' where k = 'code_c';
end $$;
reset role;
set request.jwt.claim.sub = :'client_c';
set role authenticated;
do $$ begin
  assert (public.accept_invite((select v from test.vars where k = 'code_c'))->>'ok')::boolean, 'client C links again';
end $$;
reset role;
set request.jwt.claim.sub = :'coach_c';
set role authenticated;
do $$ begin
  assert (select count(*) from public.pull_owner(test.who('client_c'), 0, 0, 1000)) = 3,
       'a re-made link backfills the profile and both sessions again, without the screening answers';
  begin
    perform public.pull_owner(null);
    raise exception 'pull_owner ran without a person';
  exception when invalid_parameter_value then null;
  end;
  raise notice 'ok   backfill: an ended link backfills nothing; a re-made link backfills again';
end $$;
reset role;

-- The next two checks need a second connection, so they use dblink (in PostgreSQL's contrib) when it's there.
select exists (select 1 from pg_available_extensions where name = 'dblink') and :{?sockdir} as two_connections \gset
\if :two_connections
create extension dblink schema test;
\set dsn 'host=' :sockdir ' port=' :port ' dbname=postgres user=postgres'
set blackglass.dsn = :'dsn';

-- Two pushes that commit out of order: a slow one takes the lower rev and commits after a fast one. A pull in between
-- mustn't hand out the fast row yet, or the phone's cursor would move past the slow row and never see it.
set request.jwt.claim.sub = :'client_a';
set role authenticated;
do $$ declare c record; begin
  select q.tx, q.rev into c from public.pull_changes(0, 0, 1000) with ordinality q(t, tx, rev, d, n) order by q.n desc limit 1;
  insert into test.vars values ('cursor_tx', c.tx), ('cursor_rev', c.rev);
end $$;
reset role;
do $$ declare r jsonb; begin
  perform test.dblink_connect('slow', current_setting('blackglass.dsn'));
  perform test.dblink_exec('slow', format('set request.jwt.claim.sub = %L', test.who('client_a')));
  perform test.dblink_exec('slow', 'set role authenticated');
  perform test.dblink_exec('slow', 'begin');
  select x.r::jsonb into r from test.dblink('slow', format('select public.push_changes(%L::jsonb)::text',
    jsonb_build_array(test.change(22, 'sessions', 20, '{"data": {"name": "Slow"}}')))) as x(r text);
  assert r->0->>'status' = 'applied', format('the slow push applies, not yet committed: %s', r);
  insert into test.vars values ('slow_rev', r->0->>'rev');
end $$;
set role authenticated;
do $$ declare r jsonb; begin
  r := public.push_changes(jsonb_build_array(test.change(23, 'sessions', 21, '{"data": {"name": "Fast"}}')));
  assert r->0->>'status' = 'applied', format('the fast push applies: %s', r);
  assert (r->0->>'rev')::bigint > (select v::bigint from test.vars where k = 'slow_rev'), 'the fast push has the later rev but commits first';
end $$;
do $$ begin
  assert not exists (select 1 from public.pull_changes((select v::bigint from test.vars where k = 'cursor_tx'),
                                                       (select v::bigint from test.vars where k = 'cursor_rev'), 1000)),
       'while the slow push is open, the fast row is held back';
end $$;
reset role;
do $$ begin
  perform test.dblink_exec('slow', 'commit');
  perform test.dblink_disconnect('slow');
end $$;
set role authenticated;
do $$ declare names text[]; begin
  select array_agg(q.d->'data'->>'name' order by q.n) into names
  from public.pull_changes((select v::bigint from test.vars where k = 'cursor_tx'),
                           (select v::bigint from test.vars where k = 'cursor_rev'), 1000) with ordinality q(t, tx, rev, d, n);
  assert names = array['Slow', 'Fast'], format('once the slow push commits, both rows arrive, slow first: %s', names);
  raise notice 'ok   pull order: a push that commits late is never skipped by the cursor';
end $$;
reset role;

-- A push that waits too long on a lock fails as a whole and records nothing, so the phone's retry applies normally.
do $$ begin
  perform test.dblink_connect('lock', current_setting('blackglass.dsn'));
  perform test.dblink_exec('lock', 'begin');
  perform * from test.dblink('lock', format('select id::text from public.food_entries where id = %L for update', test.row(3))) as x(id text);
end $$;
set role authenticated;
do $$ declare r jsonb; begin
  perform set_config('lock_timeout', '200ms', true);
  begin
    r := public.push_changes(jsonb_build_array(test.change(24, 'food_entries', 3, '{"data": {"name": "Oats, 50 g"}}')));
    raise exception 'the push returned while the row was locked: %', r;
  exception when lock_not_available then null;
  end;
  assert private.op_result(test.opid(24)) is null, 'nothing is recorded for the op that hit the lock';
end $$;
reset role;
do $$ begin
  perform test.dblink_exec('lock', 'commit');
  perform test.dblink_disconnect('lock');
end $$;
set role authenticated;
do $$ declare r jsonb; begin
  r := public.push_changes(jsonb_build_array(test.change(24, 'food_entries', 3, '{"data": {"name": "Oats, 50 g"}}')));
  assert r->0->>'status' = 'applied', format('the retry applies: %s', r);
  raise notice 'ok   retries: a push that waits too long on a lock fails whole and records nothing; the retry applies';
end $$;
reset role;
\else
\echo 'skipped pull order and retry checks: they need dblink (PostgreSQL contrib)'
\endif

\echo 'Policy tests: all passed.'
