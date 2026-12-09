/* Simplex Assistant PWA Service Worker
 * Minimal network-first app-shell cache.
 * Strictly NEVER caches /api/*, /ws, or non-GET requests.
 */
const CACHE_PREFIX = "simplex-shell-";
const CACHE_NAME = CACHE_PREFIX + "v7";
const SHELL_ASSETS = [
  "/",
  "/index.html",
  "/app.css",
  "/app.js",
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

  // Only handle same-origin requests
  if (url.origin !== self.location.origin) return;

  // NEVER intercept or cache API or WebSocket endpoints
  if (url.pathname.startsWith("/api/") || url.pathname === "/api" || url.pathname.startsWith("/ws")) {
    return;
  }

  const isNav = req.mode === "navigate";
  const isShell = SHELL_ASSETS.includes(url.pathname);
  if (!isNav && !isShell) return;

  // Query-bearing requests may load the public shell, but neither their request
  // nor their response (which retains its URL) belongs in persistent storage.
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
