// Replays the sync decision vectors (vectors.mjs) against the real SQL: the same throwaway local PostgreSQL as
// `pnpm check:supabase` (supabase/tests/supabase-shim.sql, then supabase/migrations/*.sql), never a Supabase project.
//
// For each case it builds the server history the case implies, using only the migration's own functions
// (create_invite, accept_invite, end_link, set_screening_sharing, push_changes, account deletion and purge), then
// runs each step the way a phone would: the real sync_info(), then every page of the real pull_changes(). It checks
//   1. the pulled rows, other than profiles, are the case's rows: same order, tables, owners and link fields;
//   2. the real sync_info() agrees with the case's purge mark;
//   3. decide.mjs, given the real rows and sync_info, makes the case's expected decisions.
// tx and rev values differ from the synthetic ones, so each synthetic (tx, rev) point is mapped to the real point
// written at the same place in the history, and the comparison happens in real values.
//
// A case the database refuses to build (a constraint, a policy, a function returning ok: false) FAILS. Only cases that
// this sequential runner can't build by construction are skipped, each by name with the reason.
//
// Synthetic ids only. Run from the repository root:
//   node studio/experiments/sync-client-spec/replay.mjs
//   node studio/experiments/sync-client-spec/replay.mjs --migrations <folder>   (a copy, for the drift check)
//   node studio/experiments/sync-client-spec/replay.mjs --vectors <file>        (another vectors.json)
// Without PostgreSQL 15+ it says so and exits 0; set CHECK_SUPABASE_REQUIRED=1 to make that a failure.
// The cluster start-up below is copied from scripts/check-supabase.mjs.
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { syncOnce } from "./decide.mjs";


const root = path.resolve(import.meta.dirname, "../../..");
const option = (name, fallback) => {
  const i = process.argv.indexOf(name);
  return i > 0 && process.argv[i + 1] ? path.resolve(process.argv[i + 1]) : fallback;
};
const vectorsFile = option("--vectors", path.join(import.meta.dirname, "vectors.json"));
const { cases } = JSON.parse(fs.readFileSync(vectorsFile, "utf8"));
const required = process.env.CHECK_SUPABASE_REQUIRED === "1";
const port = "54331";
const migrationDir = option("--migrations", path.join(root, "supabase/migrations"));

function skipAll(reason) {
  console.log(`sync replay skipped: ${reason}`);
  process.exit(required ? 1 : 0);
}

// ---- Cluster (from scripts/check-supabase.mjs) ----------------------------------------------------------------------
function findBin() {
  const dirs = [];
  if (process.env.PG_BIN) dirs.push(process.env.PG_BIN);
  const debian = "/usr/lib/postgresql";
  if (fs.existsSync(debian)) {
    const versions = fs.readdirSync(debian).filter((v) => /^\d+$/.test(v)).sort((a, b) => Number(b) - Number(a));
    dirs.push(...versions.map((v) => path.join(debian, v, "bin")));
  }
  const config = spawnSync("pg_config", ["--bindir"], { encoding: "utf8" });
  if (config.status === 0) dirs.push(config.stdout.trim());
  return dirs.find((dir) => ["initdb", "pg_ctl", "psql"].every((b) => fs.existsSync(path.join(dir, b))));
}
const bin = findBin();
if (!bin) skipAll("no PostgreSQL found (set PG_BIN to its bin folder)");
const version = spawnSync(path.join(bin, "initdb"), ["--version"], { encoding: "utf8" }).stdout.match(/(\d+)(\.\d+)?/);
if (!version || Number(version[1]) < 15) skipAll(`PostgreSQL 15 or later is needed; found ${version?.[0] ?? "an unknown version"}`);
const asRoot = process.getuid?.() === 0;
let owner = null;
if (asRoot) {
  const uid = spawnSync("id", ["-u", "postgres"], { encoding: "utf8" });
  const gid = spawnSync("id", ["-g", "postgres"], { encoding: "utf8" });
  if (uid.status !== 0) skipAll("running as root and there's no postgres user to run the server as");
  owner = { uid: Number(uid.stdout), gid: Number(gid.stdout) };
}
function server(cmd, args) {
  const exe = path.join(bin, cmd);
  const r = asRoot
    ? spawnSync("runuser", ["-u", "postgres", "--", exe, ...args], { encoding: "utf8" })
    : spawnSync(exe, args, { encoding: "utf8" });
  if (r.status !== 0) throw new Error(`${cmd} failed:\n${r.stdout}${r.stderr}`);
  return r;
}
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "blackglass-replay-"));
if (owner) fs.chownSync(dir, owner.uid, owner.gid);
const data = path.join(dir, "data");

class Refused extends Error {}
// Only the database's expected refusals count against a case: a constraint (SQLSTATE class 23) or the helpers' own
// raise exception (P0001, which also carries ONE_ACTIVE). Anything else, such as a syntax error (class 42), is a bug
// in this runner, and it stops the run instead of reading as impossible case data.
function psql(db, args) {
  const r = spawnSync(path.join(bin, "psql"),
    ["-X", "-q", "-At", "-v", "ON_ERROR_STOP=1", "-v", "VERBOSITY=verbose", "-h", dir, "-p", port, "-U", "postgres", "-d", db, ...args],
    { encoding: "utf8" });
  if (r.status !== 0) {
    const detail = r.stderr.trim().split("\n").filter((l) => /ERROR|DETAIL/.test(l)).join(" ") || r.stderr;
    const state = r.stderr.match(/ERROR:\s+([0-9A-Z]{5}):/)?.[1] ?? "";
    if (state.startsWith("23") || state === "P0001") throw new Refused(detail);
    throw new Error(`runner error (SQLSTATE ${state || "unknown"}), not a finding about the case: ${detail}`);
  }
  return r.stdout.split("\n").filter(Boolean);
}
// One call is one transaction: psql sends a multi-statement -c string as a single query.
const sql = (db, text) => psql(db, ["-c", text]);
const q = (v) => (v === null ? "null" : `'${String(v).replaceAll("'", "''")}'`);

// Helpers that call the migration's functions as a signed-in user (role authenticated, auth.uid() from the claim).
const HELPERS = `
create schema replay;
create function replay.as_user(u uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', u::text, true);
  perform set_config('role', 'authenticated', true);
end $$;
create function replay.as_owner() returns void language plpgsql as $$
begin perform set_config('role', 'postgres', true); end $$;
create function replay.link_new(coach uuid, client uuid, share boolean) returns uuid language plpgsql as $$
declare inv jsonb; res jsonb;
begin
  perform replay.as_user(coach);
  inv := public.create_invite();
  perform replay.as_user(client);
  res := public.accept_invite(inv->>'code', share);
  perform replay.as_owner();
  if not coalesce((inv->>'ok')::boolean, false) or not coalesce((res->>'ok')::boolean, false) then
    raise exception 'accept_invite refused: % / %', inv, res;
  end if;
  return (res->'link'->>'id')::uuid;
end $$;
create function replay.link_end(link uuid, by_user uuid) returns void language plpgsql as $$
declare res jsonb;
begin
  perform replay.as_user(by_user);
  res := public.end_link(link);
  perform replay.as_owner();
  if not (res->>'ok')::boolean then raise exception 'end_link refused: %', res; end if;
end $$;
create function replay.link_share(link uuid, client uuid, share boolean) returns void language plpgsql as $$
declare res jsonb;
begin
  perform replay.as_user(client);
  res := public.set_screening_sharing(link, share);
  perform replay.as_owner();
  if not (res->>'ok')::boolean then raise exception 'set_screening_sharing refused: %', res; end if;
end $$;
create function replay.push_row(tbl text, row_id uuid, who uuid, deleted boolean) returns void language plpgsql as $$
declare res jsonb;
begin
  perform replay.as_user(who);
  res := public.push_changes(jsonb_build_array(jsonb_build_object('op_id', gen_random_uuid(), 'table', tbl,
           'row_id', row_id, 'op', 'upsert', 'payload', jsonb_build_object('owner_id', who, 'deleted', deleted))));
  perform replay.as_owner();
  if res->0->>'status' is distinct from 'applied' then raise exception 'push_changes refused: %', res; end if;
end $$;
create function replay.sync_info(me uuid) returns jsonb language plpgsql as $$
declare r jsonb;
begin
  perform replay.as_user(me);
  r := public.sync_info();
  perform replay.as_owner();
  return r;
end $$;
create function replay.pull(me uuid, since_tx bigint, since_rev bigint) returns jsonb language plpgsql as $$
declare out jsonb := '[]'; page jsonb; t bigint := since_tx; v bigint := since_rev;
begin
  perform replay.as_user(me);
  loop
    select coalesce(jsonb_agg(jsonb_build_object('table_name', p.table_name, 'tx', p.tx, 'rev', p.rev, 'row_data', p.row_data)
                              order by p.tx, p.rev), '[]')
      into page from public.pull_changes(t, v, 3) p;
    out := out || page;
    exit when jsonb_array_length(page) < 3;
    t := (page->-1->>'tx')::bigint;
    v := (page->-1->>'rev')::bigint;
  end loop;
  perform replay.as_owner();
  return out;
end $$;
-- The nightly purge, with everything already past its time backdated the way supabase/tests/policies.sql does it.
create function replay.purge() returns void language plpgsql as $$
begin
  perform set_config('session_replication_role', 'replica', true);
  update public.sessions set updated_at = now() - interval '91 days' where deleted;
  update public.coach_links set ended_at = now() - interval '91 days' where not active and (coach_id is null or client_id is null);
  perform set_config('session_replication_role', 'origin', true);
  perform private.purge();
end $$;
-- The helpers switch to the authenticated role mid-call, so that role must be able to finish them.
grant usage on schema replay to authenticated;
grant execute on all functions in schema replay to authenticated;
`;

// ---- Building one case ---------------------------------------------------------------------------------------------
const OTHER = "00000000-0000-4000-8000-0000000000ff"; // an unlinked user whose rows the phone never sees
const key = (p) => `${p.tx}/${p.rev}`;
const cmp = (a, b) => (a.tx !== b.tx ? a.tx - b.tx : a.rev - b.rev);
const uuidFor = (p, n) => `00000000-0000-4000-9000-${String(p.tx * 1000 + p.rev).padStart(10, "0")}${String(n).padStart(2, "0")}`;

// Cases this runner can't build, by construction. Each is named; none is silent.
function limitOf(kase) {
  // sync_info's horizon_tx is the oldest running transaction. A step whose horizon is below a row an earlier step
  // already pulled needs a transaction held open across syncs; this runner commits each write before the next.
  let seen = null;
  for (const step of kase.steps) {
    const h = { tx: step.info.horizon_tx, rev: 0 };
    if (seen && cmp(h, seen) < 0) {
      return `step ${kase.steps.indexOf(step) + 1}'s horizon (${h.tx}) is below a row an earlier step pulled (${key(seen)}): ` +
        "that needs a transaction held open across syncs, and this runner commits each write in turn";
    }
    for (const r of step.rows) if (!seen || cmp(r, seen) > 0) seen = r;
  }
  return null;
}

function buildAndRun(db, kase) {
  const me = kase.me;
  const people = new Set([me, OTHER]);
  for (const [, l] of Object.entries(kase.held)) { if (l.coach_id) people.add(l.coach_id); if (l.client_id) people.add(l.client_id); }
  for (const s of kase.steps) for (const r of s.rows) {
    const d = r.row_data;
    for (const p of [d.coach_id, d.client_id, d.owner_id]) if (p) people.add(p);
  }
  const coaches = new Set([...Object.values(kase.held).map((l) => l.coach_id),
    ...kase.steps.flatMap((s) => s.rows.map((r) => r.row_data.coach_id))].filter(Boolean));
  sql(db, [...people].map((p) => `insert into auth.users (id, email) values (${q(p)}, ${q(`${p}@example.test`)});`).join("\n") +
    [...coaches].map((p) => `select private.grant_coach(${q(`${p}@example.test`)});`).join("\n"));

  const realLink = {}; // synthetic link id -> real id
  const linkState = {}; // synthetic link id -> { coach_id, client_id, active, share_screening } on the server
  const deleted = new Set();
  const map = new Map([["0/0", { tx: 0, rev: 0 }]]); // synthetic point -> real point
  const setPoint = (p, real) => {
    const k = key(p);
    if (map.has(k) && cmp(map.get(k), real) !== 0) throw new Refused(`point ${k} maps to two real points`);
    map.set(k, real);
  };
  const lastPoint = (db_, where) => {
    const [line] = sql(db_, `select tx || '/' || rev from (${where}) x`);
    const [tx, rev] = line.split("/").map(Number);
    return { tx, rev };
  };

  // Prelude: the links the phone already holds exist on the server, as it last saw them.
  for (const [id, l] of Object.entries(kase.held)) {
    const [real] = sql(db, `select replay.link_new(${q(l.coach_id)}, ${q(l.client_id)}, ${l.share_screening});`);
    if (Object.values(realLink).includes(real)) {
      throw new Refused(`held link ${id.slice(-4)} can't exist: accept_invite returned the pair's existing active link ` +
        "(coach_links_one_active allows one active link per coach and client)");
    }
    realLink[id] = real;
    sql(db, `insert into replay.links values (${q(id)}, ${q(real)});`);
    if (!l.active) sql(db, `select replay.link_end(${q(real)}, ${q(l.coach_id)});`);
    linkState[id] = { ...l };
  }

  // Statements for one coach_links row, given what the server has for that link.
  const linkOps = (r) => {
    const d = r.row_data;
    const id = d.id;
    const was = linkState[id];
    const ops = [];
    if (!was) {
      if (!d.coach_id || !d.client_id) throw new Refused(`link ${id.slice(-4)} first appears with a null side; not built`);
      ops.push({ newLink: id, text: `select replay.link_new(${q(d.coach_id)}, ${q(d.client_id)}, ${d.share_screening});` });
      if (!d.active) ops.push({ text: `select replay.link_end(${q("@" + id)}, ${q(d.coach_id)});` });
    } else if (!was.active && d.active) {
      throw new Refused(`link ${id.slice(-4)} turns active again; no function re-activates an ended link`);
    } else if (was.active && !d.active) {
      const gone = d.coach_id === null ? was.coach_id : d.client_id === null ? was.client_id : null;
      if (gone) {
        // The same deletion may already have rewritten an earlier link in this sync.
        if (!deleted.has(gone)) ops.push({ text: `delete from auth.users where id = ${q(gone)};` });
        deleted.add(gone);
      } else ops.push({ text: `select replay.link_end(${q("@" + id)}, ${q(d.coach_id)});` });
    } else if (d.active) {
      // Sharing changed, or the row was written again with nothing changed (on then off in one transaction).
      if (was.share_screening === d.share_screening) {
        ops.push({ text: `select replay.link_share(${q("@" + id)}, ${q(d.client_id)}, ${!d.share_screening});` });
      }
      ops.push({ text: `select replay.link_share(${q("@" + id)}, ${q(d.client_id)}, ${d.share_screening});` });
    } else {
      // An ended link written again. The only server path is an account deletion, which nulls that side of every link
      // the account was part of, ended ones included (on delete set null, then the stamp trigger).
      const gone = d.coach_id === null && was.coach_id ? was.coach_id : d.client_id === null && was.client_id ? was.client_id : null;
      if (!gone) throw new Refused(`link ${id.slice(-4)} is written again while ended, with both sides kept; nothing on the server does that`);
      if (!deleted.has(gone)) { ops.push({ text: `delete from auth.users where id = ${q(gone)};` }); deleted.add(gone); }
    }
    linkState[id] = { coach_id: d.coach_id ?? was?.coach_id, client_id: d.client_id ?? was?.client_id,
      active: d.active, share_screening: d.share_screening };
    return ops;
  };

  // Runs one transaction's events; returns the real point of each event in order.
  const runTx = (events) => {
    const ops = [];
    for (const e of events) {
      if (e.kind === "row" && e.row.table_name === "coach_links") ops.push(...linkOps(e.row).map((o) => ({ ...o, event: e })));
      else if (e.kind === "row") {
        const d = e.row.row_data;
        ops.push({ event: e, text: `select replay.push_row(${q(e.row.table_name)}, ${q(d.id)}, ${q(d.owner_id)}, ${!!d.deleted});` });
      } else if (e.kind === "filler" || e.kind === "tombstone") {
        // Server history the phone never sees (another user's row), so it's written directly, not through push_changes.
        ops.push({ event: e, text: `insert into public.sessions (id, owner_id, author_id, deleted) values (${q(e.id)}, ${q(OTHER)}, ${q(OTHER)}, ${e.kind === "tombstone"});` });
      } else if (e.kind === "forget") {
        ops.push({ event: e, text: `delete from auth.users where id = ${q(e.person)};` });
      }
    }
    // One plpgsql block per transaction. A new link's real id is recorded in replay.links, so a later statement in
    // the same transaction can refer to it.
    const body = ops.map((o) => {
      if (o.newLink) {
        return `  real := ${o.text.replace(/^select /, "").replace(/;$/, "")};\n` +
          `  if exists (select 1 from replay.links where real_id = real) then raise exception 'ONE_ACTIVE %', ${q(o.newLink)}; end if;\n` +
          `  insert into replay.links values (${q(o.newLink)}, real);`;
      }
      const t = o.text.replace(/;$/, "").replace(/'@([0-9a-f-]{36})'/g, (_, id) => `(select real_id from replay.links where synth_id = ${q(id)})`);
      return t.startsWith("select ") ? `  perform ${t.slice(7)};` : `  ${t};`;
    }).join("\n");
    try {
      sql(db, `do $$ declare real uuid; begin\n${body}\nend $$;`);
    } catch (error) {
      const m = String(error.message).match(/ONE_ACTIVE (\S+)/);
      if (m) {
        throw new Refused(`link ${m[1].slice(-4)} can't be made: accept_invite returned the pair's existing active link ` +
          "(coach_links_one_active allows one active link per coach and client)");
      }
      throw error;
    }
    for (const row of sql(db, "select synth_id, real_id from replay.links")) {
      const [s, r] = row.split("|");
      realLink[s] = r;
    }
  };

  const results = [];
  let saved = kase.saved;
  let held = kase.held;
  let savedReal = { tx: 0, rev: 0 };
  let purgedOnce = false;

  for (const [si, step] of kase.steps.entries()) {
    const n = si + 1;
    const h = { tx: step.info.horizon_tx, rev: 0 };
    const mark = { tx: step.info.purged_tx, rev: step.info.purged_rev };
    // Events of this step: its rows, the saved cursor (first step), and the purge mark (first time it appears).
    const events = step.rows.map((row) => ({ kind: "row", at: { tx: row.tx, rev: row.rev }, row }));
    if (si === 0 && !map.has(key(saved)) && !step.rows.some((x) => key(x) === key(saved))) events.push({ kind: "filler", at: saved, id: uuidFor(saved, 1) });
    let purgeAt = null;
    if (!purgedOnce && (mark.tx || mark.rev)) {
      purgeAt = mark;
      if (map.has(key(mark))) throw new Refused(`the purge mark ${key(mark)} is already a written point`);
      // A rebuild returns every link the server still has; links the rows leave out must have been purged, which
      // only happens to a link whose other side deleted their account more than 90 days ago.
      const returned = new Set(step.rows.filter((r) => r.table_name === "coach_links").map((r) => r.row_data.id));
      const forgotten = Object.keys(linkState).filter((id) => !returned.has(id));
      if (step.expect.rebuild) {
        for (const id of forgotten) {
          const l = linkState[id];
          const person = l.coach_id === me ? l.client_id : l.coach_id;
          if (!deleted.has(person)) {
            events.push({ kind: "forget", at: mark, before: true, person, id });
            deleted.add(person);
          }
        }
      }
      const existing = events.find((e) => e.kind === "filler" && key(e.at) === key(mark));
      if (existing) existing.kind = "tombstone";
      else events.push({ kind: "tombstone", at: mark, id: uuidFor(mark, 2) });
    }
    events.sort((a, b) => cmp(a.at, b.at) || (a.before ? -1 : 0) - (b.before ? -1 : 0));
    // Rows below this step's horizon commit before sync_info; the rest after it and before the pull.
    const groups = [];
    for (const e of events) {
      const g = groups[groups.length - 1];
      if (g && g.tx === e.at.tx) g.events.push(e); else groups.push({ tx: e.at.tx, events: [e] });
    }
    let info = null;
    const doInfo = () => { info = JSON.parse(sql(db, `select replay.sync_info(${q(me)})`)[0]); };
    for (const g of groups) {
      if (!info && g.tx >= h.tx) doInfo();
      // A later write can't go below a point already written in an earlier transaction.
      runTx(g.events);
      // Record the real point of each event that marks a position.
      for (const e of g.events) {
        if (e.kind === "row") {
          const d = e.row.row_data;
          const real = e.row.table_name === "coach_links"
            ? lastPoint(db, `select tx, rev from public.coach_links where id = ${q(realLink[d.id])}`)
            : lastPoint(db, `select tx, rev from public.${e.row.table_name} where id = ${q(d.id)}`);
          setPoint(e.at, real);
        } else if (e.kind === "filler" || e.kind === "tombstone") {
          setPoint(e.at, lastPoint(db, `select tx, rev from public.sessions where id = ${q(e.id)}`));
        }
      }
      if (purgeAt && g.tx === purgeAt.tx) { sql(db, "select replay.purge();"); purgedOnce = true; }
    }
    if (!info) doInfo();
    if (si === 0) savedReal = map.get(key(saved));
    setPoint(h, { tx: Number(info.horizon_tx), rev: 0 });
    const realMark = { tx: Number(info.purged_tx), rev: Number(info.purged_rev) };
    if (map.has(key(mark)) ? cmp(map.get(key(mark)), realMark) !== 0 : cmp(mark, { tx: 0, rev: 0 }) === 0 && (realMark.tx || realMark.rev)) {
      throw new Refused(`step ${n}: sync_info's purge mark ${key(realMark)} isn't the case's ${key(mark)}`);
    }
    if (!map.has(key(mark))) setPoint(mark, realMark);
    const realInfo = { purged_tx: realMark.tx, purged_rev: realMark.rev, horizon_tx: Number(info.horizon_tx) };

    // The phone's sync, in real values.
    const plan = syncOnce({ me, saved: savedReal, held: translateHeld(held, realLink), info: realInfo, rows: [] });
    const rows = JSON.parse(sql(db, `select replay.pull(${q(me)}, ${plan.pullFrom.tx}, ${plan.pullFrom.rev})`)[0]);
    const r = syncOnce({ me, saved: savedReal, held: translateHeld(held, realLink), info: realInfo, rows });

    // 1. Rows.
    const back = Object.fromEntries(Object.entries(realLink).map(([s, x]) => [x, s]));
    const got = rows.filter((x) => x.table_name !== "profiles").map((x) => describe(x, back));
    const want = step.rows.map((x) => describe(x, null));
    if (JSON.stringify(got) !== JSON.stringify(want)) {
      results.push(`step ${n}: the real pull returns ${JSON.stringify(got)}, the case says ${JSON.stringify(want)}`);
    }
    // 3. Decisions.
    const real = (p) => map.get(key(p)) ?? { unmapped: key(p) };
    const expect = {
      rebuild: step.expect.rebuild, pullFrom: real(step.expect.pullFrom),
      actions: step.expect.actions.map((a) => ({ ...a, link_id: realLink[a.link_id] ?? `unbuilt ${a.link_id.slice(-4)}` })),
      save: real(step.expect.save),
    };
    const actual = { rebuild: r.rebuild, pullFrom: r.pullFrom, actions: r.actions, save: r.save };
    if ("held" in step.expect) {
      expect.held = translateHeld(step.expect.held, realLink);
      actual.held = r.held;
    }
    if (JSON.stringify(sortHeld(actual)) !== JSON.stringify(sortHeld(expect))) {
      results.push(`step ${n}: decide.mjs on the real rows gives ${JSON.stringify(untranslate(actual, back, map))}, ` +
        `the case expects ${JSON.stringify(step.expect)}`);
    }
    // Carry the phone forward on the case's own expectations, so one failure doesn't cascade.
    saved = step.expect.save;
    savedReal = real(saved);
    held = "held" in step.expect ? step.expect.held : backHeld(r.held, back);
  }
  return results;
}

function describe(x, back) {
  const d = x.row_data;
  if (x.table_name === "coach_links") {
    return { table: "coach_links", id: back ? (back[d.id] ?? "unknown") : d.id, coach_id: d.coach_id, client_id: d.client_id,
      active: d.active, share_screening: d.share_screening };
  }
  return { table: x.table_name, id: d.id, owner_id: d.owner_id };
}
const translateHeld = (h, realLink) => Object.fromEntries(Object.entries(h).map(([id, l]) => [realLink[id] ?? `unbuilt ${id}`, l]));
const backHeld = (h, back) => Object.fromEntries(Object.entries(h).map(([id, l]) => [back[id] ?? id, l]));
const sortHeld = (o) => (o.held ? { ...o, held: Object.fromEntries(Object.entries(o.held).sort()) } : o);
function untranslate(o, back, map) {
  const inv = new Map([...map].map(([k, v]) => [key(v), k]));
  const pt = (p) => inv.get(key(p)) ?? `real ${key(p)}`;
  const out = { ...o, pullFrom: pt(o.pullFrom), save: pt(o.save),
    actions: o.actions.map((a) => ({ ...a, link_id: back[a.link_id] ?? a.link_id })) };
  if (o.held) out.held = backHeld(o.held, back);
  return out;
}

// ---- Run ------------------------------------------------------------------------------------------------------------
let started = false;
let failed = 0;
let passed = 0;
const skipped = [];
try {
  server("initdb", ["-D", data, "-U", "postgres", "-A", "trust", "-E", "UTF8", "--locale=C", "--no-sync"]);
  server("pg_ctl", ["-D", data, "-l", path.join(dir, "server.log"), "-w",
    "-o", `-k '${dir}' -p ${port} -c listen_addresses='' -c fsync=off -c full_page_writes=off`, "start"]);
  started = true;
  sql("postgres", "create database replay_template");
  psql("replay_template", ["-f", path.join(root, "supabase/tests/supabase-shim.sql")]);
  const migrations = fs.readdirSync(migrationDir).filter((f) => f.endsWith(".sql")).sort();
  for (const m of migrations) psql("replay_template", ["-f", path.join(migrationDir, m)]);
  sql("replay_template", HELPERS);
  sql("replay_template", "create table replay.links (synth_id uuid primary key, real_id uuid not null)");
  console.log(`sync replay: ${migrations.length} migration(s) from ${path.relative(root, migrationDir) || migrationDir}, PostgreSQL ${version[0]}`);

  for (const [i, kase] of cases.entries()) {
    const limit = limitOf(kase);
    if (limit) {
      skipped.push(kase.name);
      console.log(`skip ${kase.name}\n     ${limit}`);
      continue;
    }
    const db = `replay_case_${i}`;
    sql("postgres", `create database ${db} template replay_template`);
    let problems;
    try {
      problems = buildAndRun(db, kase);
    } catch (error) {
      if (!(error instanceof Refused)) throw error;
      problems = [`the database refused to build it: ${error.message}`];
    }
    sql("postgres", `drop database ${db}`);
    if (problems.length) {
      failed++;
      console.log(`FAIL ${kase.name}`);
      for (const p of problems) console.log(`     ${p}`);
    } else {
      passed++;
      console.log(`ok   ${kase.name}`);
    }
  }
  console.log(`sync replay: ${passed} passed, ${failed} failed, ${skipped.length} skipped by name, of ${cases.length} cases`);
  if (failed) process.exitCode = 1;
} catch (error) {
  process.exitCode = 1;
  console.error(error.message);
} finally {
  if (started) {
    try { server("pg_ctl", ["-D", data, "-m", "immediate", "stop"]); } catch (error) { console.error(error.message); }
  }
  fs.rmSync(dir, { recursive: true, force: true });
}
