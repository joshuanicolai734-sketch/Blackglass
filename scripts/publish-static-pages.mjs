// Serves every page vinext could render at build time as a static file, so Cloudflare answers it from its asset layer
// without running the Worker: no Worker CPU time (the Free plan allows 10 ms a request), and asset requests don't
// count toward the plan's daily request limit. Runs after `vinext build`, which pre-renders every route that reads no
// request data (`prerender: true` in vite.config.ts). Pages that read the address or cookies (the training tools, the
// retry pages) and /admin stay with the Worker. The site uses plain links, so no page fetches another's RSC payload.
// Run: pnpm build (this is its last step).
import fs from "node:fs";
import path from "node:path";

const root = path.resolve(import.meta.dirname, "..");
const server = path.join(root, "dist/server");
const client = path.join(root, "dist/client");
const manifestPath = path.join(server, "vinext-prerender.json");
const MARK = "# Pre-rendered pages (scripts/publish-static-pages.mjs)";

// Never static: they answer from the address or cookies, or they're private.
const WORKER_ONLY = [/^\/admin(\/|$)/, /^\/api\//, /^\/tools\/./, /\/retry$/];

function fail(message) {
  console.error(`publish-static-pages: ${message}`);
  process.exit(1);
}

if (!fs.existsSync(manifestPath)) fail("no dist/server/vinext-prerender.json; run the build with pre-rendering on (vite.config.ts).");
const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
const pages = manifest.routes.filter((r) => r.status === "rendered" && r.router === "app" && r.route !== "/404");
const leaked = pages.filter((r) => WORKER_ONLY.some((re) => re.test(r.route)));
if (leaked.length) fail(`these must stay with the Worker but were pre-rendered: ${leaked.map((r) => r.route).join(", ")}`);
if (!pages.length) fail("vinext pre-rendered no pages.");

const rules = [];
for (const page of pages) {
  const file = page.route === "/" ? "index.html" : `${page.route.slice(1)}.html`;
  const from = path.join(server, "prerendered-routes", file);
  const to = path.join(client, file);
  if (!fs.existsSync(from)) fail(`${file} is missing from dist/server/prerendered-routes.`);
  // A file from public/ at the same address would shadow or be shadowed; stop rather than guess. A rerun is fine.
  if (fs.existsSync(to) && !fs.readFileSync(to).equals(fs.readFileSync(from))) fail(`dist/client/${file} already exists.`);
  fs.mkdirSync(path.dirname(to), { recursive: true });
  fs.copyFileSync(from, to);
  const headers = Object.entries(page.headers ?? {});
  if (headers.length) rules.push([page.route, ...headers.map(([name, value]) => `  ${name}: ${value}`)].join("\n"));
}

// The headers the Worker would have sent (the font preload), for the asset layer's copies. Replaces an earlier run's.
const headersPath = path.join(client, "_headers");
const existing = fs.existsSync(headersPath) ? fs.readFileSync(headersPath, "utf8") : "";
const kept = existing.includes(MARK) ? existing.slice(0, existing.indexOf(MARK)).trimEnd() : existing.trimEnd();
fs.writeFileSync(headersPath, `${kept}\n\n${MARK}\n${rules.join("\n")}\n`);

console.log(`Static pages (served without the Worker): ${pages.map((r) => r.route).join(", ")}`);
