/* Blackglass training tools, offline. components/tools/offline.tsx registers this with scope /tools, so it controls only
   the tool pages. Every other page, and /api/, goes to the network exactly as before.

   - Tool pages: network first, so a new deploy shows straight away. The plain page of each tool (no query string) is
     kept, and shown when the network fails or takes longer than 3 seconds. Query strings hold the values someone
     entered, so they're never stored.
   - /_next/static/ files carry a content hash in their names: once stored, they're served from the cache.
   - Fonts, brand marks, site.js, intro.js, the icons and the manifest: network first, with the stored copy offline.

   On install it stores all seven tool pages and the files they use, so every tool works offline after one visit.
   To clear stored files, bump VERSION. To retire offline support, replace this file with one that unregisters itself
   (self.registration.unregister() in "activate") and remove ToolsOffline from app/tools/layout.tsx. */

const VERSION = 1;
const CACHE = `bg-tools-v${VERSION}`;
const PAGES = ["/tools", "/tools/plates", "/tools/one-rep-max", "/tools/warm-up", "/tools/rest-timer", "/tools/volume", "/tools/dots"];
const EXTRA = ["/tools.webmanifest", "/icon-192.png", "/icon-512.png", "/icon-maskable-512.png"];
const ASSET = /(?:src|href)="(\/(?:_next\/static|fonts|brand)\/[^"?#]+|\/(?:site|intro)\.js)"/g;
const FONT = /url\((\/fonts\/[^)"'?#]+)\)/g;
const OWN = /^\/(?:fonts|brand)\/|^\/(?:site|intro)\.js$|^\/tools\.webmanifest$|^\/icon-(?:192|512|maskable-512)\.png$/;
const WAIT_MS = 3000;

self.addEventListener("install", (event) => {
  event.waitUntil(precache().finally(() => self.skipWaiting()));
});

self.addEventListener("activate", (event) => {
  event.waitUntil((async () => {
    for (const name of await caches.keys()) {
      if (name.startsWith("bg-tools-") && name !== CACHE) await caches.delete(name);
    }
    await self.clients.claim();
  })());
});

async function precache() {
  const cache = await caches.open(CACHE);
  const files = new Set(EXTRA);
  await Promise.allSettled(PAGES.map(async (path) => {
    const res = await fetch(path, { cache: "no-store" });
    if (!res.ok) return;
    for (const m of (await res.clone().text()).matchAll(ASSET)) files.add(m[1]);
    await cache.put(path, res);
  }));
  await Promise.allSettled([...files].filter((f) => f.endsWith(".css")).map(async (css) => {
    const res = await fetch(css);
    if (res.ok) for (const m of (await res.text()).matchAll(FONT)) files.add(m[1]);
  }));
  await Promise.allSettled([...files].map(async (file) => {
    const res = await fetch(file);
    if (res.ok) await cache.put(file, res);
  }));
}

self.addEventListener("fetch", (event) => {
  const req = event.request;
  if (req.method !== "GET") return;
  const url = new URL(req.url);
  if (url.origin !== self.location.origin || url.pathname.startsWith("/api/")) return;

  if (req.mode === "navigate") {
    if (url.pathname !== "/tools" && !url.pathname.startsWith("/tools/")) return;
    const key = url.pathname.replace(/\/+$/, "") || "/tools";
    const network = fetch(req).then((res) => {
      if (res.ok && !url.search) {
        const copy = res.clone();
        event.waitUntil(caches.open(CACHE).then((cache) => cache.put(key, copy)));
      }
      return res;
    });
    event.waitUntil(network.catch(() => {}));
    event.respondWith(page(key, network));
  } else if (url.pathname.startsWith("/_next/static/")) {
    event.respondWith(cacheFirst(req));
  } else if (OWN.test(url.pathname)) {
    event.respondWith(networkFirst(req));
  }
});

/** The network's page, or the stored one if the network fails or is slow. */
async function page(key, network) {
  const saved = await caches.match(key, { cacheName: CACHE });
  if (!saved) return network;
  return Promise.race([network.catch(() => saved), new Promise((resolve) => setTimeout(resolve, WAIT_MS, saved))]);
}

async function cacheFirst(req) {
  const cache = await caches.open(CACHE);
  const hit = await cache.match(req);
  if (hit) return hit;
  const res = await fetch(req);
  if (res.ok) await cache.put(req, res.clone());
  return res;
}

async function networkFirst(req) {
  const cache = await caches.open(CACHE);
  try {
    const res = await fetch(req);
    if (res.ok) await cache.put(req, res.clone());
    return res;
  } catch (error) {
    const hit = await cache.match(req);
    if (hit) return hit;
    throw error;
  }
}
