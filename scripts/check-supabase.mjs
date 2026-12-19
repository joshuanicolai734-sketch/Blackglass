// Runs the Supabase sync schema and its policy tests on a throwaway local PostgreSQL (15 or later), never on a real
// Supabase project: supabase/tests/supabase-shim.sql, then supabase/migrations/*.sql in order, then
// supabase/tests/policies.sql. The cluster lives in a temporary folder, listens only on a socket there, and is
// removed afterwards. Run: pnpm check:supabase
// Without PostgreSQL it says so and exits 0; set CHECK_SUPABASE_REQUIRED=1 to make that a failure.
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const root = path.resolve(import.meta.dirname, "..");
const required = process.env.CHECK_SUPABASE_REQUIRED === "1";
const port = "54329";

function skip(reason) {
  console.log(`check:supabase skipped: ${reason}`);
  process.exit(required ? 1 : 0);
}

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
if (!bin) skip("no PostgreSQL found (set PG_BIN to its bin folder)");
const version = spawnSync(path.join(bin, "initdb"), ["--version"], { encoding: "utf8" }).stdout.match(/(\d+)(\.\d+)?/);
if (!version || Number(version[1]) < 15) skip(`PostgreSQL 15 or later is needed; found ${version?.[0] ?? "an unknown version"}`);

// initdb and the server refuse to run as root, so a root shell (a container) runs them as the postgres user.
const asRoot = process.getuid?.() === 0;
let owner = null;
if (asRoot) {
  const uid = spawnSync("id", ["-u", "postgres"], { encoding: "utf8" });
  const gid = spawnSync("id", ["-g", "postgres"], { encoding: "utf8" });
  if (uid.status !== 0) skip("running as root and there's no postgres user to run the server as");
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

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "blackglass-supabase-"));
if (owner) fs.chownSync(dir, owner.uid, owner.gid);
const data = path.join(dir, "data");
let started = false;
let checks = 0;

function psql(file) {
  const r = spawnSync(
    path.join(bin, "psql"),
    ["-X", "-q", "-v", "ON_ERROR_STOP=1", "-v", `sockdir=${dir}`, "-v", `port=${port}`,
     "-h", dir, "-p", port, "-U", "postgres", "-d", "postgres", "-f", file],
    { encoding: "utf8" },
  );
  for (const line of r.stderr.split("\n")) {
    const ok = line.match(/NOTICE:\s+(ok\s.*)$/);
    if (ok) {
      checks++;
      console.log(ok[1]);
    }
  }
  if (r.status !== 0) {
    process.exitCode = 1;
    throw new Error(`${path.relative(root, file)} failed:\n${r.stdout}${r.stderr}`);
  }
  for (const line of r.stdout.split("\n").filter(Boolean)) console.log(line);
}

try {
  server("initdb", ["-D", data, "-U", "postgres", "-A", "trust", "-E", "UTF8", "--locale=C", "--no-sync"]);
  server("pg_ctl", [
    "-D", data, "-l", path.join(dir, "server.log"), "-w",
    "-o", `-k '${dir}' -p ${port} -c listen_addresses='' -c fsync=off -c full_page_writes=off`,
    "start",
  ]);
  started = true;
  const migrations = fs.readdirSync(path.join(root, "supabase/migrations")).filter((f) => f.endsWith(".sql")).sort();
  psql(path.join(root, "supabase/tests/supabase-shim.sql"));
  for (const m of migrations) psql(path.join(root, "supabase/migrations", m));
  psql(path.join(root, "supabase/tests/policies.sql"));
  console.log(`check:supabase: ${migrations.length} migration(s) applied, ${checks} test groups passed on PostgreSQL ${version[0]}`);
} catch (error) {
  process.exitCode = 1;
  console.error(error.message);
} finally {
  if (started) {
    try {
      server("pg_ctl", ["-D", data, "-m", "immediate", "stop"]);
    } catch (error) {
      console.error(error.message);
    }
  }
  fs.rmSync(dir, { recursive: true, force: true });
}
