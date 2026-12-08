/* Simplex Assistant PWA Service Worker
 * Minimal network-first app-shell cache.
 * Strictly NEVER caches /api/*, /ws, or non-GET requests.
 */
const CACHE_PREFIX = "simplex-shell-";
const CACHE_NAME = CACHE_PREFIX + "v4";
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
      .then((cache) => cache.addAll(SHELL_ASSETS))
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

  event.respondWith(
    fetch(req)
      .then((response) => {
        if (response && response.ok && response.type === "basic") {
          const copy = response.clone();
          const cacheWrite = caches.open(CACHE_NAME)
            .then((cache) => cache.put(req, copy))
            .catch(() => {});
          event.waitUntil(cacheWrite);
        }
        return response;
      })
      .catch(() =>
        caches.match(req).then((cached) => {
          if (cached) return cached;
          if (isNav) return caches.match("/index.html");
          return new Response("Offline", { status: 503, statusText: "Offline" });
        })
      )
  );
});
