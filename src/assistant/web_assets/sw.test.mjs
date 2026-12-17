import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";

const swPath = path.join(path.dirname(new URL(import.meta.url).pathname), "sw.js");
const swSource = fs.readFileSync(swPath, "utf8");
const origin = "https://assistant.example";

function cacheUrl(key) {
  const raw = typeof key === "string" ? key : key.url;
  return new URL(raw, origin).href;
}

function loadWorker(source, { fetchImpl, cacheKeys = [] } = {}) {
  const listeners = new Map();
  const puts = [];
  const deleted = [];
  const buckets = new Map();
  for (const key of cacheKeys) buckets.set(key, new Map());

  const caches = {
    open(name) {
      if (!buckets.has(name)) buckets.set(name, new Map());
      const bucket = buckets.get(name);
      return Promise.resolve({
        addAll() {
          return Promise.resolve();
        },
        put(key, response) {
          const url = cacheUrl(key);
          puts.push(url);
          bucket.set(url, response);
          return Promise.resolve();
        },
        match(key) {
          return Promise.resolve(bucket.get(cacheUrl(key)));
        },
      });
    },
    keys() {
      return Promise.resolve([...buckets.keys()]);
    },
    delete(key) {
      deleted.push(key);
      buckets.delete(key);
      return Promise.resolve(true);
    },
  };

  const self = {
    location: { origin },
    addEventListener(type, fn) {
      listeners.set(type, fn);
    },
    skipWaiting() {
      return Promise.resolve();
    },
    clients: {
      claim() {
        return Promise.resolve();
      },
    },
  };

  vm.runInNewContext(
    source,
    {
      self,
      caches,
      fetch: fetchImpl ?? (async (req) => basicResponse(typeof req === "string" ? req : req.url)),
      Request,
      Response,
      URL,
      Promise,
    },
    { filename: "sw.js" }
  );

  return { listeners, puts, deleted, buckets };
}

function basicResponse(url, extra = {}) {
  return {
    ok: true,
    type: "basic",
    redirected: false,
    url,
    status: 200,
    clone() {
      return this;
    },
    ...extra,
  };
}

async function handleFetch(listeners, request, fetchImpl) {
  const waits = [];
  let responded;
  const event = {
    request,
    respondWith(promise) {
      responded = promise;
    },
    waitUntil(promise) {
      waits.push(promise);
    },
  };
  listeners.get("fetch")(event);
  const response = responded ? await responded : undefined;
  await Promise.all(waits);
  return response;
}

test("service worker does not intercept API, websocket, cross-origin, or non-GET requests", async () => {
  const { listeners } = loadWorker(swSource);
  const ignored = [
    { url: "https://assistant.example/api/jobs", method: "GET" },
    { url: "https://assistant.example/api", method: "GET" },
    { url: "https://assistant.example/api/uploads/abc123", method: "GET", mode: "navigate" },
    { url: "https://assistant.example/ws", method: "GET" },
    { url: "https://assistant.example/ws/session", method: "GET" },
    { url: "https://assistant.example/missing.js", method: "GET", mode: "navigate" },
    { url: "https://other.example/app.js", method: "GET" },
    { url: "https://assistant.example/", method: "POST" },
  ];
  for (const spec of ignored) {
    const waits = [];
    let responded = false;
    listeners.get("fetch")({
      request: spec,
      respondWith() {
        responded = true;
      },
      waitUntil(promise) {
        waits.push(promise);
      },
    });
    assert.equal(responded, false, spec.url);
    await Promise.all(waits);
  }
});

test("query-bearing, redirected, and non-canonical shell responses are not cached", async () => {
  const { listeners, puts } = loadWorker(swSource, {
    fetchImpl: async (req) => {
      const url = typeof req === "string" ? req : req.url;
      if (url.includes("redirect")) {
        return basicResponse("https://assistant.example/app.js", { redirected: true });
      }
      if (url.includes("moved")) {
        return basicResponse("https://assistant.example/elsewhere.js");
      }
      return basicResponse(url);
    },
  });

  await handleFetch(listeners, {
    method: "GET",
    url: "https://assistant.example/app.js?token=secret",
    mode: "same-origin",
  });
  await handleFetch(listeners, {
    method: "GET",
    url: "https://assistant.example/app.js?redirect=1",
    mode: "same-origin",
  });
  await handleFetch(listeners, {
    method: "GET",
    url: "https://assistant.example/app.css?moved=1",
    mode: "same-origin",
  });

  assert.deepEqual(puts, []);
});

test("clean shell responses including router.js and terminal assets are stored only at their canonical URL", async () => {
  const { listeners, puts } = loadWorker(swSource);
  const r1 = await handleFetch(listeners, {
    method: "GET",
    url: "https://assistant.example/app.js",
    mode: "same-origin",
  });
  const r2 = await handleFetch(listeners, {
    method: "GET",
    url: "https://assistant.example/router.js",
    mode: "same-origin",
  });
  const r3 = await handleFetch(listeners, {
    method: "GET",
    url: "https://assistant.example/terminal/ghostty-vt.wasm",
    mode: "same-origin",
  });
  assert.equal(r1.ok, true);
  assert.equal(r2.ok, true);
  assert.equal(r3.ok, true);
  assert.deepEqual(puts, [
    "https://assistant.example/app.js",
    "https://assistant.example/router.js",
    "https://assistant.example/terminal/ghostty-vt.wasm",
  ]);
});

test("activate retires previous simplex-shell caches and keeps the current one", async () => {
  const { listeners, deleted, buckets } = loadWorker(swSource, {
    cacheKeys: ["simplex-shell-v7", "simplex-shell-v12", "simplex-shell-v13", "unrelated"],
  });
  let pending;
  listeners.get("activate")({
    waitUntil(promise) {
      pending = promise;
    },
  });
  await pending;
  assert.deepEqual(deleted, ["simplex-shell-v7", "simplex-shell-v12"]);
  assert.equal(buckets.has("simplex-shell-v13"), true);
  assert.equal(buckets.has("unrelated"), true);
});

test("offline navigation serves the cached shell and other misses return 503", async () => {
  const loaded = loadWorker(swSource, {
    fetchImpl: async () => {
      throw new Error("offline");
    },
    cacheKeys: ["simplex-shell-v13"],
  });
  const shell = basicResponse("https://assistant.example/index.html");
  loaded.buckets.get("simplex-shell-v13").set(cacheUrl("/index.html"), shell);

  const deepLink = await handleFetch(loaded.listeners, {
    method: "GET",
    url: "https://assistant.example/work/fix-login--dlg_42/review/code-diff",
    mode: "navigate",
  });
  assert.equal(deepLink, shell);

  const wsLikeSpaRoute = await handleFetch(loaded.listeners, {
    method: "GET",
    url: "https://assistant.example/workspace",
    mode: "navigate",
  });
  assert.equal(wsLikeSpaRoute, shell);

  const asset = await handleFetch(loaded.listeners, {
    method: "GET",
    url: "https://assistant.example/app.js",
    mode: "same-origin",
  });
  assert.equal(asset.status, 503);
  assert.equal(asset.statusText, "Offline");
});

test("service worker shell precache excludes removed intent.js and run_control.js modules", async () => {
  assert.ok(!swSource.includes("/ade/intent.js"), "sw.js must not precache /ade/intent.js");
  assert.ok(
    !swSource.includes("/ade/run_control.js"),
    "sw.js must not precache /ade/run_control.js"
  );
  const { listeners, puts } = loadWorker(swSource);
  for (const removed of ["/ade/intent.js", "/ade/run_control.js"]) {
    let responded = false;
    listeners.get("fetch")({
      request: { url: origin + removed, method: "GET", mode: "same-origin" },
      respondWith() {
        responded = true;
      },
      waitUntil() {},
    });
    assert.equal(responded, false, removed + " must not be intercepted as a shell asset");
  }
  assert.deepEqual(puts, []);
});

test("service worker shell precache excludes removed context.js and diff_checkpoints.js modules", async () => {
  assert.ok(!swSource.includes("/ade/context.js"), "sw.js must not precache /ade/context.js");
  assert.ok(
    !swSource.includes("/ade/diff_checkpoints.js"),
    "sw.js must not precache /ade/diff_checkpoints.js"
  );
  const { listeners, puts } = loadWorker(swSource);
  for (const removed of ["/ade/context.js", "/ade/diff_checkpoints.js"]) {
    let responded = false;
    listeners.get("fetch")({
      request: { url: origin + removed, method: "GET", mode: "same-origin" },
      respondWith() {
        responded = true;
      },
      waitUntil() {},
    });
    assert.equal(responded, false, removed + " must not be intercepted as a shell asset");
  }
  assert.deepEqual(puts, []);
});
