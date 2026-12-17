const CACHE_PREFIX = "simplex-shell-";
const CACHE_NAME = CACHE_PREFIX + "v10";
const SHELL_ASSETS = [
  "/",
  "/index.html",
  "/app.css",
  "/app.js",
  "/ade.css",
  "/ade/context.js",
  "/ade/intent.js",
  "/ade/ledger.js",
  "/ade/run_control.js",
  "/ade/diff_checkpoints.js",
  "/ade/bridge.js",
  "/manifest.webmanifest",
  "/icon.svg",
  "/icon-192.png",
  "/icon-512.png",
  "/icon-maskable-512.png"
];

self.addEventListener("install", (event) => {
  event.waitUntil(
    caches.open(CACHE_NAME)
      .then((cache) => cache.addAll(SHELL_ASSETS.map((path) =>
        new Request(self.location.origin + path, { redirect: "error", credentials: "omit" })
      )))
      .then(() => self.skipWaiting())
  );
});

self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches.keys()
      .then((keys) => Promise.all(
        keys
          .filter((key) => key.startsWith(CACHE_PREFIX) && key !== CACHE_NAME)
          .map((key) => caches.delete(key))
      ))
      .then(() => self.clients.claim())
  );
});

self.addEventListener("fetch", (event) => {
  const req = event.request;
  if (req.method !== "GET") return;

  let url;
  try {
    url = new URL(req.url);
  } catch (_) {
    return;
  }

  if (url.origin !== self.location.origin) return;

  if (url.pathname.startsWith("/api/") || url.pathname === "/api" || url.pathname.startsWith("/ws") || url.pathname.startsWith("/prototypes/") || url.pathname === "/prototypes" || url.pathname.startsWith("/__arena/")) {
    return;
  }

  const isNav = req.mode === "navigate";
  const isShell = SHELL_ASSETS.includes(url.pathname);
  if (!isNav && !isShell) return;

  const canonical = isShell ? url.origin + url.pathname : null;
  event.respondWith(
    fetch(req)
      .then((response) => {
        if (canonical && !url.search && response.ok && response.type === "basic" &&
            !response.redirected && response.url === canonical) {
          const copy = response.clone();
          const cacheWrite = caches.open(CACHE_NAME)
            .then((cache) => cache.put(canonical, copy))
            .catch(() => {});
          event.waitUntil(cacheWrite);
        }
        return response;
      })
      .catch(async () => {
        const cache = await caches.open(CACHE_NAME);
        const cached = (canonical && await cache.match(canonical)) ||
          (isNav && await cache.match("/index.html"));
        return cached || new Response("Offline", { status: 503, statusText: "Offline" });
      })
  );
});
