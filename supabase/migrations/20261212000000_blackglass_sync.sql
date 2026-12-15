-- Blackglass sync, server side: Phase 3 of the Supabase sync build plan (12 Dec 2026).
--
-- Each phone keeps its local SQLite as the truth for every screen and syncs in the background. This schema is the copy
-- it syncs to. Row level security decides who can read or write each row, never the app.
--
-- - Every synced table carries the plan's envelope: id, owner_id (the client the row is about), author_id (who wrote
--   it), rev (one global change counter: the row's version, which push_changes compares with base_rev), tx (the
--   transaction that wrote it, which orders pulls), updated_at (server time), client_updated_at (device time, for
--   display only), deleted (tombstone) and op_id (idempotency key of the last write).
-- - The phone's own fields travel in data (jsonb), so this file doesn't guess the app's local columns. Promoting a
--   field to a typed column is a later, additive migration, once the app's local schema has been read.
-- - Phones write through push_changes() and read through pull_changes(), with pull_owner() to backfill a newly linked
--   person and sync_info() to spot a cursor older than the purge. Direct REST access obeys the same policies.
-- - No keys live here. The app ships only the project URL and the anon key; the service_role key stays in Supabase.
--
-- Tests: supabase/tests/policies.sql (four synthetic users), run by `pnpm check:supabase`.

create schema if not exists private;
revoke all on schema private from public;
grant usage on schema private to authenticated;

-- One counter for every synced row: each write gives the row a new rev. Pulls are ordered by (tx, rev), where tx is
-- the writing transaction's id, because revs can commit out of order: a slow push can take rev 100 and commit after a
-- fast one took 101. pull_changes only hands out rows from transactions older than every one still running, so a
-- phone's cursor never moves past a row that hasn't committed yet.
create sequence private.change_rev as bigint;

create function private.stamp_change() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  new.rev := nextval('private.change_rev');
  new.tx := pg_current_xact_id()::text::bigint;
  new.updated_at := now();
  return new;
end $$;

create function private.keep_identity() returns trigger
language plpgsql set search_path = '' as $$
begin
  if new.id is distinct from old.id or new.owner_id is distinct from old.owner_id then
    raise exception 'A row''s id and owner can''t change' using errcode = 'check_violation';
  end if;
  return new;
end $$;

-- Profiles: one per account, made when the account is. The owner writes their name; only Josh grants the coach role.
create table public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  owner_id uuid not null,
  author_id uuid not null,
  display_name text not null default '' check (char_length(display_name) <= 80),
  role text not null default 'client' check (role in ('client', 'coach')),
  screening_complete boolean not null default false,
  data jsonb not null default '{}'::jsonb check (jsonb_typeof(data) = 'object'),
  rev bigint not null default 0,
  tx bigint not null default 0,
  updated_at timestamptz not null default now(),
  client_updated_at timestamptz,
  deleted boolean not null default false,
  op_id uuid,
  check (owner_id = id and author_id = id)
);
create index profiles_sync on public.profiles (tx, rev);
create trigger stamp before insert or update on public.profiles for each row execute function private.stamp_change();
create trigger keep_identity before update on public.profiles for each row execute function private.keep_identity();

-- The synced tables. Programmes are written by a coach or by the client for themselves; everything else by the client.
do $$
declare t text;
begin
  foreach t in array array['programs', 'program_days', 'day_exercises', 'sessions', 'set_logs', 'food_entries',
                           'body_metrics', 'readiness', 'checkins', 'parq_responses'] loop
    execute format($f$
      create table public.%1$I (
        id uuid primary key,
        owner_id uuid not null default auth.uid() references auth.users (id) on delete cascade,
        author_id uuid not null default auth.uid(),
        data jsonb not null default '{}'::jsonb check (jsonb_typeof(data) = 'object'),
        rev bigint not null default 0,
        tx bigint not null default 0,
        updated_at timestamptz not null default now(),
        client_updated_at timestamptz,
        deleted boolean not null default false,
        op_id uuid
      )$f$, t);
    execute format('create index %I on public.%I (tx, rev)', t || '_sync', t);
    execute format('create index %I on public.%I (owner_id)', t || '_owner', t);
    execute format('create trigger stamp before insert or update on public.%I for each row execute function private.stamp_change()', t);
    execute format('create trigger keep_identity before update on public.%I for each row execute function private.keep_identity()', t);
  end loop;
end $$;

-- One readiness entry and one check-in per client per day. If two phones each make one offline, the later arrival keeps
-- the day and the other becomes a tombstone (push_changes).
alter table public.readiness add column day date not null;
alter table public.checkins add column day date not null;
create unique index readiness_one_per_day on public.readiness (owner_id, day) where not deleted;
create unique index checkins_one_per_day on public.checkins (owner_id, day) where not deleted;

-- Coach links: written only by the invite functions. They sync too, so both phones see a link start and end. When an
-- account is deleted, its side of each link becomes null and the link ends, so the other phone pulls the ending and
-- clears what it held (it knows the link by id).
create table public.coach_links (
  id uuid primary key default gen_random_uuid(),
  coach_id uuid references auth.users (id) on delete set null,
  client_id uuid references auth.users (id) on delete set null,
  active boolean not null default true,
  share_screening boolean not null default false,
  created_at timestamptz not null default now(),
  ended_at timestamptz,
  rev bigint not null default 0,
  tx bigint not null default 0,
  updated_at timestamptz not null default now(),
  check (coach_id <> client_id),
  check (not active or (coach_id is not null and client_id is not null))
);
create unique index coach_links_one_active on public.coach_links (coach_id, client_id) where active;
create index coach_links_sync on public.coach_links (tx, rev);
create trigger stamp before insert or update on public.coach_links for each row execute function private.stamp_change();

create function private.end_orphaned_link() returns trigger
language plpgsql set search_path = '' as $$
begin
  if new.coach_id is null or new.client_id is null then
    new.active := false;
    new.ended_at := coalesce(new.ended_at, now());
  end if;
  return new;
end $$;
create trigger end_orphaned before update on public.coach_links for each row execute function private.end_orphaned_link();

-- Server-only records.
create table private.invites (
  code_hash text primary key,
  coach_id uuid not null references auth.users (id) on delete cascade,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  used_at timestamptz,
  used_by uuid
);
create table private.invite_failures (user_id uuid not null, at timestamptz not null default now());
create index invite_failures_recent on private.invite_failures (user_id, at);
create table private.sync_ops (
  user_id uuid not null,
  op_id uuid not null,
  result jsonb not null,
  created_at timestamptz not null default now(),
  primary key (user_id, op_id)
);
-- How far the nightly purge has removed deleted rows, in pull order (sync_info, purge).
create table private.sync_state (
  id boolean primary key default true check (id),
  purged_tx bigint not null default 0,
  purged_rev bigint not null default 0
);
insert into private.sync_state default values;
create table private.conflict_log (
  id bigint generated always as identity primary key,
  table_name text not null,
  row_id uuid not null,
  owner_id uuid not null,
  overwritten jsonb not null,
  reason text not null check (reason in ('overwritten', 'same_day')),
  op_id uuid,
  by_user uuid,
  logged_at timestamptz not null default now()
);

-- Helpers used by the policies.
create function private.synced_tables() returns text[]
language sql immutable set search_path = '' as $$
  select array['profiles', 'programs', 'program_days', 'day_exercises', 'sessions', 'set_logs', 'food_entries',
               'body_metrics', 'readiness', 'checkins', 'parq_responses']
$$;

create function private.is_coach_of(client uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.coach_links l
    join public.profiles p on p.id = l.coach_id and p.role = 'coach'
    where l.coach_id = auth.uid() and l.client_id = client and l.active
  )
$$;

create function private.coach_sees_screening(client uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.coach_links l
    join public.profiles p on p.id = l.coach_id and p.role = 'coach'
    where l.coach_id = auth.uid() and l.client_id = client and l.active and l.share_screening
  )
$$;

create function private.is_my_coach(coach uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.coach_links l where l.client_id = auth.uid() and l.coach_id = coach and l.active)
$$;

-- Row level security. No policy means no access, and there are no delete policies: deletes are tombstones.
alter table public.profiles enable row level security;
create policy read on public.profiles for select to authenticated
  using (id = (select auth.uid()) or private.is_coach_of(id) or private.is_my_coach(id));
create policy change on public.profiles for update to authenticated
  using (id = (select auth.uid())) with check (id = (select auth.uid()));

alter table public.coach_links enable row level security;
create policy read on public.coach_links for select to authenticated
  using (coach_id = (select auth.uid()) or client_id = (select auth.uid()));

do $$
declare t text;
begin
  -- Client-authored: the client writes; a linked coach reads.
  foreach t in array array['sessions', 'set_logs', 'food_entries', 'body_metrics', 'readiness', 'checkins', 'parq_responses'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('create policy write on public.%I for insert to authenticated with check (owner_id = (select auth.uid()) and author_id = (select auth.uid()))', t);
    execute format('create policy change on public.%I for update to authenticated using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()) and author_id = (select auth.uid()))', t);
    if t = 'parq_responses' then
      -- Screening answers: the coach reads them only when the client shares them.
      execute format('create policy read on public.%I for select to authenticated using (owner_id = (select auth.uid()) or private.coach_sees_screening(owner_id))', t);
    else
      execute format('create policy read on public.%I for select to authenticated using (owner_id = (select auth.uid()) or private.is_coach_of(owner_id))', t);
    end if;
  end loop;
  -- Programmes: the author (the client, or their coach) writes; a client can't edit a coach-written row, they copy it.
  foreach t in array array['programs', 'program_days', 'day_exercises'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('create policy read on public.%I for select to authenticated using (owner_id = (select auth.uid()) or private.is_coach_of(owner_id))', t);
    execute format('create policy write on public.%I for insert to authenticated with check (author_id = (select auth.uid()) and (owner_id = (select auth.uid()) or private.is_coach_of(owner_id)))', t);
    execute format('create policy change on public.%I for update to authenticated using (author_id = (select auth.uid()) and (owner_id = (select auth.uid()) or private.is_coach_of(owner_id))) with check (author_id = (select auth.uid()) and (owner_id = (select auth.uid()) or private.is_coach_of(owner_id)))', t);
  end loop;
end $$;

-- A profile for every new account, and the coach-visible "screening complete" flag kept in step with parq_responses.
create function private.new_profile() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.profiles (id, owner_id, author_id) values (new.id, new.id, new.id) on conflict (id) do nothing;
  return new;
end $$;
create trigger blackglass_new_profile after insert on auth.users for each row execute function private.new_profile();

create function private.sync_screening() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  update public.profiles p
  set screening_complete = exists (select 1 from public.parq_responses r where r.owner_id = p.id and not r.deleted)
  where p.id = new.owner_id;
  return null;
end $$;
create trigger screening after insert or update on public.parq_responses for each row execute function private.sync_screening();

-- However an account is deleted (delete_my_account, or Josh in the dashboard), everything of it goes: the synced rows
-- and invites cascade, its side of each coach link becomes null (ending the link), and its server records go here.
create function private.forget_account() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  delete from private.sync_ops where user_id = old.id;
  delete from private.invite_failures where user_id = old.id;
  delete from private.conflict_log where owner_id = old.id or by_user = old.id;
  return null;
end $$;
create trigger blackglass_forget_account after delete on auth.users for each row execute function private.forget_account();

-- Coach role: granted and removed by Josh in the SQL editor, e.g. select private.grant_coach('name@example.com');
create function private.grant_coach(account_email text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  update public.profiles set role = 'coach'
  where id = (select u.id from auth.users u where lower(u.email) = lower(account_email));
  if not found then raise exception 'No account with that email'; end if;
end $$;

create function private.revoke_coach(account_email text) returns void
language plpgsql security definer set search_path = '' as $$
declare account uuid := (select u.id from auth.users u where lower(u.email) = lower(account_email));
begin
  if account is null then raise exception 'No account with that email'; end if;
  update public.profiles set role = 'client' where id = account;
  update public.coach_links set active = false, ended_at = now() where coach_id = account and active;
end $$;

-- Invites: an 8-character code, stored only as a hash, valid for 7 days and one use.
create function private.hash_code(code text) returns text
language sql immutable set search_path = '' as $$
  select encode(sha256(convert_to(upper(btrim(code)), 'UTF8')), 'hex')
$$;

create function private.new_invite_code() returns text
language plpgsql volatile set search_path = '' as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';  -- no I, O, 0 or 1
  b bytea := uuid_send(gen_random_uuid());
  bits bigint := 0;
  code text := '';
begin
  for i in 0..4 loop bits := (bits << 8) | get_byte(b, i); end loop;  -- 40 random bits
  for i in 1..8 loop code := code || substr(alphabet, ((bits >> (5 * (8 - i))) & 31)::int + 1, 1); end loop;
  return code;
end $$;

create function public.create_invite() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  me uuid := auth.uid();
  code text;
  expires timestamptz := now() + interval '7 days';
begin
  if me is null or not exists (select 1 from public.profiles p where p.id = me and p.role = 'coach') then
    raise exception 'Only a coach can create an invite' using errcode = 'insufficient_privilege';
  end if;
  if (select count(*) from private.invites i where i.coach_id = me and i.used_at is null and i.expires_at > now()) >= 20 then
    return jsonb_build_object('ok', false, 'reason', 'too_many_open_invites');
  end if;
  code := private.new_invite_code();
  insert into private.invites (code_hash, coach_id, expires_at) values (private.hash_code(code), me, expires);
  return jsonb_build_object('ok', true, 'code', code, 'expires_at', expires);
end $$;

-- Expected failures return {ok: false, reason}, so a wrong code is recorded and too many wrong codes are slowed down.
create function public.accept_invite(invite_code text, share boolean default false) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  me uuid := auth.uid();
  inv private.invites%rowtype;
  link public.coach_links%rowtype;
begin
  if me is null then raise exception 'Sign in first' using errcode = 'insufficient_privilege'; end if;
  if (select count(*) from private.invite_failures f where f.user_id = me and f.at > now() - interval '1 hour') >= 10 then
    return jsonb_build_object('ok', false, 'reason', 'too_many_attempts');
  end if;
  select * into inv from private.invites i where i.code_hash = private.hash_code(invite_code) for update;
  if not found or inv.used_at is not null or inv.expires_at <= now() or inv.coach_id = me
     or not exists (select 1 from public.profiles p where p.id = inv.coach_id and p.role = 'coach') then
    insert into private.invite_failures (user_id) values (me);
    return jsonb_build_object('ok', false, 'reason', 'invalid_code');
  end if;
  update private.invites set used_at = now(), used_by = me where code_hash = inv.code_hash;
  select * into link from public.coach_links l where l.coach_id = inv.coach_id and l.client_id = me and l.active;
  if not found then
    insert into public.coach_links (coach_id, client_id, share_screening)
    values (inv.coach_id, me, coalesce(share, false)) returning * into link;
  end if;
  return jsonb_build_object('ok', true, 'link', to_jsonb(link));
end $$;

-- Either side ends a link; the coach loses access at once and the client's data is untouched.
create function public.end_link(link_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'Sign in first' using errcode = 'insufficient_privilege'; end if;
  update public.coach_links set active = false, ended_at = now()
  where id = link_id and active and (coach_id = me or client_id = me);
  return jsonb_build_object('ok', found);
end $$;

-- The client turns sharing of screening answers with their coach on or off (off by default).
create function public.set_screening_sharing(link_id uuid, share boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'Sign in first' using errcode = 'insufficient_privilege'; end if;
  update public.coach_links set share_screening = coalesce(share, false) where id = link_id and active and client_id = me;
  return jsonb_build_object('ok', found);
end $$;

-- Push. Each change is {op_id, table, row_id, op: 'upsert' | 'tombstone', base_rev, payload}, where base_rev is the
-- server rev the edit started from:
--   row doesn't exist           -> insert it (a tombstone for a row the server never had changes nothing)
--   server rev = base_rev       -> apply
--   server rev newer, an edit   -> apply (later arrival wins) and keep the overwritten version in conflict_log
--   server rev newer, a delete  -> reject with the server's row (a completed set is never lost to an old delete)
--   same op_id already seen     -> return the first result and change nothing
-- An error that may pass on a retry (a lock wait, a serialization failure, a restart) fails the whole push instead, so
-- the phone sends it again and nothing is recorded against its op_ids. push_changes runs as the caller, so the
-- policies above decide every write.
create function private.rejected(op uuid, reason text, server_row jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select jsonb_strip_nulls(jsonb_build_object('op_id', op, 'status', 'rejected', 'reason', reason, 'server_row', server_row))
$$;

create function private.op_result(op uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select s.result from private.sync_ops s where s.user_id = auth.uid() and s.op_id = op
$$;

create function private.save_op_result(op uuid, result jsonb) returns void
language sql security definer set search_path = '' as $$
  insert into private.sync_ops (user_id, op_id, result) values (auth.uid(), op, result) on conflict do nothing
$$;

-- Keeps a copy of a row that's about to be overwritten. It reads the row itself, so a caller can only log a true copy
-- of a row they could write anyway.
create function private.log_conflict(tbl text, row_id uuid, op uuid, reason text) returns void
language plpgsql security definer set search_path = '' as $$
declare cur jsonb;
begin
  if tbl is null or not (tbl = any (private.synced_tables())) then
    raise exception 'Unknown table' using errcode = 'invalid_parameter_value';
  end if;
  execute format('select to_jsonb(r) from public.%I r where r.id = $1', tbl) into cur using row_id;
  if cur is null then return; end if;
  if not ((cur->>'owner_id')::uuid = auth.uid() or private.is_coach_of((cur->>'owner_id')::uuid)) then
    raise exception 'Not your row' using errcode = 'insufficient_privilege';
  end if;
  insert into private.conflict_log (table_name, row_id, owner_id, overwritten, reason, op_id, by_user)
  values (tbl, row_id, (cur->>'owner_id')::uuid, cur, reason, op, auth.uid());
end $$;

-- Columns the caller may write that the change actually carries. The server sets rev, tx and updated_at itself.
create function private.writable_columns(tbl text, rec jsonb, privilege text, skip text[]) returns text[]
language sql stable set search_path = '' as $$
  select coalesce(array_agg(a.attname::text order by a.attnum), '{}')
  from pg_catalog.pg_attribute a
  where a.attrelid = format('public.%I', tbl)::regclass and a.attnum > 0 and not a.attisdropped
    and not (a.attname::text = any (skip || array['rev', 'tx', 'updated_at']))
    and rec ? a.attname::text
    and pg_catalog.has_column_privilege(format('public.%I', tbl), a.attname::text, privilege)
$$;

create function private.insert_row(tbl text, rec jsonb) returns bigint
language plpgsql set search_path = '' as $$
declare
  cols text[] := private.writable_columns(tbl, rec, 'INSERT', '{}');
  list text;
  new_rev bigint;
begin
  if cardinality(cols) = 0 then raise exception 'Nothing you can write' using errcode = 'insufficient_privilege'; end if;
  select string_agg(format('%I', c), ', ') into list from unnest(cols) c;
  execute format('insert into public.%1$I (%2$s) select %2$s from jsonb_populate_record(null::public.%1$I, $1) returning rev', tbl, list)
    into new_rev using rec;
  return new_rev;
end $$;

create function private.update_row(tbl text, row_id uuid, rec jsonb) returns bigint
language plpgsql set search_path = '' as $$
declare
  cols text[] := private.writable_columns(tbl, rec, 'UPDATE', array['id', 'owner_id']);
  sets text;
  new_rev bigint;
begin
  if cardinality(cols) = 0 then raise exception 'Nothing you can change' using errcode = 'insufficient_privilege'; end if;
  select string_agg(format('%1$I = r.%1$I', c), ', ') into sets from unnest(cols) c;
  execute format('update public.%1$I t set %2$s from jsonb_populate_record(null::public.%1$I, $2) r where t.id = $1 returning t.rev', tbl, sets)
    into new_rev using row_id, rec;
  if new_rev is null then raise exception 'Not your row to change' using errcode = 'insufficient_privilege'; end if;
  return new_rev;
end $$;

create function private.apply_change(item jsonb, op uuid) returns jsonb
language plpgsql set search_path = '' as $$
declare
  tbl text := item->>'table';
  kind text := coalesce(item->>'op', 'upsert');
  payload jsonb := coalesce(item->'payload', '{}'::jsonb);
  row_id uuid;
  base bigint;
  rec jsonb;
  cur jsonb;
  same_day jsonb;
  new_rev bigint;
  overwrote boolean := false;
  failed_constraint text;
begin
  if tbl is null or not (tbl = any (private.synced_tables())) then return private.rejected(op, 'unknown_table', null); end if;
  if kind not in ('upsert', 'tombstone') then return private.rejected(op, 'unknown_op', null); end if;
  if jsonb_typeof(payload) <> 'object' then return private.rejected(op, 'invalid_payload', null); end if;
  begin
    row_id := (item->>'row_id')::uuid;
    base := (item->>'base_rev')::bigint;
  exception when others then
    return private.rejected(op, 'invalid', null);
  end;
  if row_id is null then return private.rejected(op, 'invalid', null); end if;

  -- The op decides deleted: an upsert says the row exists, a tombstone that it's gone.
  rec := payload || jsonb_build_object('id', row_id, 'op_id', op, 'deleted', kind = 'tombstone');

  begin
    execute format('select to_jsonb(r) from public.%I r where r.id = $1 for update', tbl) into cur using row_id;
    if cur is null and kind = 'tombstone' then
      return jsonb_build_object('op_id', op, 'status', 'applied', 'rev', null, 'overwrote', false);
    elsif cur is null then
      if tbl in ('readiness', 'checkins') then
        execute format('select to_jsonb(r) from public.%I r where r.owner_id = $1 and r.day = $2 and not r.deleted for update', tbl)
          into same_day using coalesce((rec->>'owner_id')::uuid, auth.uid()), (rec->>'day')::date;
        if same_day is not null then
          perform private.log_conflict(tbl, (same_day->>'id')::uuid, op, 'same_day');
          perform private.update_row(tbl, (same_day->>'id')::uuid, jsonb_build_object('deleted', true, 'op_id', op));
        end if;
      end if;
      new_rev := private.insert_row(tbl, rec);
    elsif base is not null and base = (cur->>'rev')::bigint then
      new_rev := private.update_row(tbl, row_id, rec);
    elsif kind = 'tombstone' then
      return private.rejected(op, 'stale_delete', cur);
    else
      perform private.log_conflict(tbl, row_id, op, 'overwritten');
      new_rev := private.update_row(tbl, row_id, rec);
      overwrote := true;
    end if;
    return jsonb_build_object('op_id', op, 'status', 'applied', 'rev', new_rev, 'overwrote', overwrote);
  exception
    when insufficient_privilege then
      return private.rejected(op, 'not_allowed', null);
    when unique_violation then
      -- A second live entry for a day, or a row id that belongs to someone else.
      get stacked diagnostics failed_constraint = constraint_name;
      return private.rejected(op, case when failed_constraint like '%one_per_day' then 'duplicate_day' else 'not_allowed' end, null);
    when foreign_key_violation then
      return private.rejected(op, 'unknown_owner', null);
    when others then
      if sqlstate = '55P03' or left(sqlstate, 2) in ('40', '53', '57', '58', 'XX') then raise; end if;
      return private.rejected(op, 'invalid', jsonb_build_object('sqlstate', sqlstate));
  end;
end $$;

create function public.push_changes(batch jsonb) returns jsonb
language plpgsql set search_path = '' as $$
declare
  item jsonb;
  op uuid;
  result jsonb;
  results jsonb := '[]'::jsonb;
begin
  if auth.uid() is null then raise exception 'Sign in first' using errcode = 'insufficient_privilege'; end if;
  if jsonb_typeof(batch) is distinct from 'array' or jsonb_array_length(batch) > 100 then
    raise exception 'A batch is an array of up to 100 changes' using errcode = 'invalid_parameter_value';
  end if;
  for item in select e.value from jsonb_array_elements(batch) e loop
    begin
      op := (item->>'op_id')::uuid;
    exception when others then
      op := null;
    end;
    if op is null then
      results := results || jsonb_build_object('op_id', item->'op_id', 'status', 'rejected', 'reason', 'invalid_op_id');
      continue;
    end if;
    result := private.op_result(op);
    if result is null then
      result := private.apply_change(item, op);
      perform private.save_op_result(op, result);
    end if;
    results := results || result;
  end loop;
  return results;
end $$;

-- Pull: every row the caller may see that was written after the cursor (since_tx, since_rev), in (tx, rev) order, up
-- to max_rows (at most 1,000). Only rows from transactions older than every transaction still running are returned,
-- so nothing can later commit behind the cursor. The phone keeps the last row's (tx, rev), pulls again until a page
-- comes back short, and starts from (0, 0) on a fresh install. Runs as the caller, so the policies decide every row.
create function private.pull(since_tx bigint, since_rev bigint, max_rows integer, owner uuid, only_tables text[])
returns table (table_name text, tx bigint, rev bigint, row_data jsonb)
language plpgsql stable set search_path = '' as $$
declare q text;
begin
  if auth.uid() is null then raise exception 'Sign in first' using errcode = 'insufficient_privilege'; end if;
  select string_agg(format('select %1$L::text, r.tx, r.rev, to_jsonb(r) from public.%1$I r, horizon h
                            where (r.tx, r.rev) > ($1, $2) and r.tx < h.xmin%2$s', t,
                           case when owner is null then '' else ' and r.owner_id = $4' end), ' union all ')
    into q
  from unnest(private.synced_tables() || case when owner is null then array['coach_links'] else '{}'::text[] end) t
  where only_tables is null or t = any (only_tables);
  if q is null then return; end if;
  return query execute 'with horizon as (select pg_snapshot_xmin(pg_current_snapshot())::text::bigint as xmin) '
                       || q || ' order by 2, 3 limit $3'
    using coalesce(since_tx, 0), coalesce(since_rev, 0), least(greatest(coalesce(max_rows, 500), 1), 1000), owner;
end $$;

create function public.pull_changes(since_tx bigint default 0, since_rev bigint default 0, max_rows integer default 500)
returns table (table_name text, tx bigint, rev bigint, row_data jsonb)
language sql stable set search_path = '' as $$
  select * from private.pull(since_tx, since_rev, max_rows, null, null)
$$;

-- Backfill: the rows one person owns that the caller may see, paged the same way from (0, 0). Rows a person wrote
-- before a link existed were invisible when the phone's cursor passed them, so the normal pull never sends them. A phone
-- runs this when a link becomes active (for the other person), or with only_tables => '{parq_responses}' when a client
-- turns screening sharing on.
create function public.pull_owner(owner uuid, since_tx bigint default 0, since_rev bigint default 0,
                                  max_rows integer default 500, only_tables text[] default null)
returns table (table_name text, tx bigint, rev bigint, row_data jsonb)
language plpgsql stable set search_path = '' as $$
begin
  if owner is null then raise exception 'Name the person to backfill' using errcode = 'invalid_parameter_value'; end if;
  return query select * from private.pull(since_tx, since_rev, max_rows, owner, only_tables);
end $$;

-- Called at the start of each sync.
-- - purged_tx, purged_rev: how far the nightly purge has removed deleted rows. If the phone's saved cursor isn't (0, 0)
--   and is below this, deletions it never saw are gone: it pulls again from (0, 0) and drops synced rows that pull
--   doesn't return, keeping its outbox.
-- - horizon_tx: every transaction before it had finished when sync_info ran, so the pull that follows returns every row
--   from them that the phone may see. After its last page the phone saves max(last row, (horizon_tx, 0)). A quiet
--   phone's cursor then still moves forward, and it rebuilds only when deletions it never saw have been purged; with
--   the last row alone, a user who writes nothing stays below anyone's newer purged row and rebuilds on every sync.
create function public.sync_info() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if auth.uid() is null then raise exception 'Sign in first' using errcode = 'insufficient_privilege'; end if;
  return (select jsonb_build_object('purged_tx', s.purged_tx, 'purged_rev', s.purged_rev,
                                    'horizon_tx', pg_snapshot_xmin(pg_current_snapshot())::text::bigint,
                                    'server_time', now())
          from private.sync_state s);
end $$;

-- Export my data (NZ Privacy Act 2020, IPP 6): every row the account owns, and the coach links it's part of.
create function public.export_my_data() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  me uuid := auth.uid();
  t text;
  rows jsonb;
  result jsonb;
begin
  if me is null then raise exception 'Sign in first' using errcode = 'insufficient_privilege'; end if;
  result := jsonb_build_object(
    'exported_at', now(),
    'account', me,
    'profile', (select to_jsonb(p) from public.profiles p where p.id = me),
    'coach_links', coalesce((select jsonb_agg(to_jsonb(l) order by l.created_at) from public.coach_links l
                             where l.client_id = me or l.coach_id = me), '[]'::jsonb),
    'tables', '{}'::jsonb);
  foreach t in array private.synced_tables() loop
    continue when t = 'profiles';
    execute format('select coalesce(jsonb_agg(to_jsonb(r) order by r.rev), ''[]''::jsonb) from public.%I r where r.owner_id = $1', t)
      into rows using me;
    result := jsonb_set(result, array['tables', t], rows);
  end loop;
  return result;
end $$;

-- Delete my account: the account, and with it (by the cascades and forget_account above) every row it owns, its
-- invites and server records, in one transaction. Its coach links end and lose its side. Programmes a coach wrote for
-- clients belong to those clients and stay with them.
create function public.delete_my_account(confirm text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'Sign in first' using errcode = 'insufficient_privilege'; end if;
  if confirm is distinct from 'delete my account' then
    raise exception 'Type "delete my account" to confirm' using errcode = 'invalid_parameter_value';
  end if;
  delete from auth.users where id = me;
  return jsonb_build_object('ok', true);
end $$;

-- Nightly housekeeping (schedule with pg_cron; see supabase/README.md): tombstones after 90 days, processed op_ids
-- after 7, conflict copies after 30, links whose account was deleted after 90, and spent or expired invites.
create function private.purge() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  t text;
  n bigint;
  tombstones bigint := 0;
  mark_tx bigint;
  mark_rev bigint;
  last_tx bigint;
  last_rev bigint;
begin
  select s.purged_tx, s.purged_rev into mark_tx, mark_rev from private.sync_state s;
  foreach t in array private.synced_tables() loop
    continue when t = 'profiles';
    execute format('select r.tx, r.rev from public.%I r where r.deleted and r.updated_at < now() - interval ''90 days''
                    order by r.tx desc, r.rev desc limit 1', t) into last_tx, last_rev;
    if last_tx is not null and (last_tx, last_rev) > (mark_tx, mark_rev) then
      mark_tx := last_tx;
      mark_rev := last_rev;
    end if;
    execute format('delete from public.%I where deleted and updated_at < now() - interval ''90 days''', t);
    get diagnostics n = row_count;
    tombstones := tombstones + n;
  end loop;
  select l.tx, l.rev into last_tx, last_rev from public.coach_links l
  where not l.active and (l.coach_id is null or l.client_id is null) and l.ended_at < now() - interval '90 days'
  order by l.tx desc, l.rev desc limit 1;
  if last_tx is not null and (last_tx, last_rev) > (mark_tx, mark_rev) then
    mark_tx := last_tx;
    mark_rev := last_rev;
  end if;
  update private.sync_state set purged_tx = mark_tx, purged_rev = mark_rev;
  delete from public.coach_links
  where not active and (coach_id is null or client_id is null) and ended_at < now() - interval '90 days';
  delete from private.sync_ops where created_at < now() - interval '7 days';
  delete from private.conflict_log where logged_at < now() - interval '30 days';
  delete from private.invites where expires_at < now() - interval '1 day' or used_at < now() - interval '1 day';
  delete from private.invite_failures where at < now() - interval '1 day';
  return jsonb_build_object('tombstones', tombstones);
end $$;

-- Grants. Supabase grants everything in public to anon and authenticated by default; take that back and give
-- exactly what the policies above expect. No delete for anyone: deletes are tombstones.
revoke all on all tables in schema public from anon, authenticated;
revoke all on all tables in schema private from anon, authenticated;
revoke all on all sequences in schema private from anon, authenticated;
grant select, insert, update on public.programs, public.program_days, public.day_exercises, public.sessions,
  public.set_logs, public.food_entries, public.body_metrics, public.readiness, public.checkins, public.parq_responses
  to authenticated;
grant select on public.profiles, public.coach_links to authenticated;
grant update (display_name, data, client_updated_at, op_id) on public.profiles to authenticated;

revoke execute on all functions in schema public from public, anon, authenticated;
revoke execute on all functions in schema private from public, anon, authenticated;
grant execute on function public.push_changes(jsonb), public.pull_changes(bigint, bigint, integer),
  public.pull_owner(uuid, bigint, bigint, integer, text[]), public.sync_info(), public.create_invite(),
  public.accept_invite(text, boolean), public.end_link(uuid), public.set_screening_sharing(uuid, boolean),
  public.export_my_data(), public.delete_my_account(text) to authenticated;
grant execute on function private.synced_tables(), private.is_coach_of(uuid), private.coach_sees_screening(uuid),
  private.is_my_coach(uuid), private.rejected(uuid, text, jsonb), private.op_result(uuid),
  private.save_op_result(uuid, jsonb), private.log_conflict(text, uuid, uuid, text),
  private.writable_columns(text, jsonb, text, text[]), private.insert_row(text, jsonb),
  private.update_row(text, uuid, jsonb), private.apply_change(jsonb, uuid),
  private.pull(bigint, bigint, integer, uuid, text[]) to authenticated;
-- grant_coach, revoke_coach and purge have no grants: they run only as the database owner.
