(function () {
  "use strict";

  const VALID_DELEGATION_ID_RE = /^[a-zA-Z0-9_-]{1,64}$/;
  const CANONICAL_JOB_ID_RE = /^(?:dlg|wake|job)_[a-zA-Z0-9_-]{1,60}$/i;
  const NUMERIC_HANDLE_RE = /^#?([0-9]{1,12})$/;
  const RESERVED_WORK_SEGMENTS = new Set([
    "now",
    "recent",
    "review",
    "spaces",
    "assistant",
    "index.html",
  ]);
  const MAX_TITLE_SLUG_LEN = 56;

  function safeDecodeURIComponent(raw) {
    if (typeof raw !== "string") return { ok: false, value: "" };
    try {
      return { ok: true, value: decodeURIComponent(raw) };
    } catch (_) {
      return { ok: false, value: "" };
    }
  }

  function slugifyTitle(text, maxLen) {
    const limit = typeof maxLen === "number" && maxLen > 0 ? maxLen : MAX_TITLE_SLUG_LEN;
    const raw = String(text == null ? "" : text).trim();
    if (!raw) return "";

    let normalized = raw;
    if (typeof normalized.normalize === "function") {
      normalized = normalized.normalize("NFKD").replace(/[\u0300-\u036f]/g, "");
    }

    const slug = normalized
      .toLowerCase()
      .replace(/[^a-z0-9]+/g, "-")
      .replace(/^-+|-+$/g, "");

    if (!slug) return "";
    if (slug.length <= limit) return slug;

    const cut = slug.slice(0, limit);
    const lastDash = cut.lastIndexOf("-");
    if (lastDash >= Math.floor(limit * 0.35)) {
      return cut.slice(0, lastDash).replace(/-+$/g, "");
    }
    return cut.replace(/-+$/g, "");
  }

  function buildDelegationSlug(jobOrId, titleOpt) {
    let id = "";
    let title = "";
    if (jobOrId && typeof jobOrId === "object") {
      id = String(jobOrId.id || "").trim();
      title = typeof jobOrId.title === "string" ? jobOrId.title : "";
    } else {
      id = String(jobOrId == null ? "" : jobOrId).trim();
      title = typeof titleOpt === "string" ? titleOpt : "";
    }
    if (!id) return "";

    const encodedId = encodeURIComponent(id);
    const titleSlug = slugifyTitle(title);
    const idSlug = slugifyTitle(id);

    if (!titleSlug || titleSlug === idSlug) {
      if (RESERVED_WORK_SEGMENTS.has(id.toLowerCase())) {
        return "item--" + encodedId;
      }
      return encodedId;
    }
    return titleSlug + "--" + encodedId;
  }

  function findJobByDirectId(jobs, candidate) {
    if (!candidate || !Array.isArray(jobs)) return null;
    const raw = String(candidate).trim();
    if (!raw) return null;
    const numericMatch = raw.match(NUMERIC_HANDLE_RE);
    const hashHandle = numericMatch ? "#" + numericMatch[1] : "";
    const numericVal = numericMatch ? Number(numericMatch[1]) : null;
    for (let i = 0; i < jobs.length; i++) {
      const j = jobs[i];
      if (!j || typeof j !== "object") continue;
      if (j.id === raw || (j.handle && j.handle === raw)) return j;
      if (
        hashHandle &&
        (j.handle === hashHandle || (j.numeric_id != null && Number(j.numeric_id) === numericVal))
      ) {
        return j;
      }
    }
    return null;
  }

  function parseDelegationSegment(rawSegment, knownJobs) {
    const dec = safeDecodeURIComponent(String(rawSegment == null ? "" : rawSegment));
    if (!dec.ok || !dec.value || !dec.value.trim()) {
      return {
        raw: String(rawSegment || ""),
        decoded: "",
        id: "",
        titleSlug: "",
        bareSlug: "",
        invalid: true,
      };
    }
    const decoded = dec.value.trim();

    if (Array.isArray(knownJobs) && knownJobs.length > 0) {
      const exact = findJobByDirectId(knownJobs, decoded);
      if (exact) {
        return {
          raw: String(rawSegment),
          decoded: decoded,
          id: exact.id,
          titleSlug: "",
          bareSlug: "",
          invalid: false,
        };
      }
    }

    if (decoded.indexOf("--") !== -1) {
      if (Array.isArray(knownJobs) && knownJobs.length > 0) {
        let searchFrom = 0;
        while (true) {
          const idx = decoded.indexOf("--", searchFrom);
          if (idx === -1) break;
          const candidateId = decoded.slice(idx + 2);
          const matched = findJobByDirectId(knownJobs, candidateId);
          if (matched) {
            return {
              raw: String(rawSegment),
              decoded: decoded,
              id: matched.id,
              titleSlug: decoded.slice(0, idx),
              bareSlug: "",
              invalid: false,
            };
          }
          searchFrom = idx + 2;
        }
      }

      const lastSep = decoded.lastIndexOf("--");
      const left = decoded.slice(0, lastSep);
      const right = decoded.slice(lastSep + 2);
      if (left.length > 0 && right.length > 0) {
        if (NUMERIC_HANDLE_RE.test(right)) {
          const m = right.match(NUMERIC_HANDLE_RE);
          return {
            raw: String(rawSegment),
            decoded: decoded,
            id: "#" + m[1],
            titleSlug: left,
            bareSlug: "",
            invalid: false,
          };
        }
        if (VALID_DELEGATION_ID_RE.test(right)) {
          return {
            raw: String(rawSegment),
            decoded: decoded,
            id: right,
            titleSlug: left,
            bareSlug: "",
            invalid: false,
          };
        }
      }
    }

    if (CANONICAL_JOB_ID_RE.test(decoded)) {
      return {
        raw: String(rawSegment),
        decoded: decoded,
        id: decoded,
        titleSlug: "",
        bareSlug: "",
        invalid: false,
      };
    }
    if (NUMERIC_HANDLE_RE.test(decoded)) {
      const m = decoded.match(NUMERIC_HANDLE_RE);
      return {
        raw: String(rawSegment),
        decoded: decoded,
        id: "#" + m[1],
        titleSlug: "",
        bareSlug: "",
        invalid: false,
      };
    }

    return {
      raw: String(rawSegment),
      decoded: decoded,
      id: "",
      titleSlug: "",
      bareSlug: slugifyTitle(decoded) || decoded.toLowerCase(),
      invalid: false,
    };
  }

  function buildReviewTabSlug(tab) {
    if (!tab || typeof tab !== "object") return "";
    const id = String(tab.id || "").trim();
    if (id === "tab_diff") return "code-diff";
    if (id === "tab_output") {
      const titleLower = String(tab.title || "")
        .trim()
        .toLowerCase();
      return titleLower === "summary" ? "summary" : "outcome";
    }
    if (id === "tab_transcript") return "transcript";
    if (id === "tab_goal") return "details";
    if (id === "tab_latest") return "latest";

    const base = slugifyTitle(tab.title || tab.name || "");
    const idSlug = slugifyTitle(id);
    if (!base || base === idSlug) {
      return encodeURIComponent(id || "artifact");
    }
    return base + "--" + encodeURIComponent(id);
  }

  const BUILTIN_REVIEW_TAB_ALIASES = {
    "code-diff": "tab_diff",
    diff: "tab_diff",
    tab_diff: "tab_diff",
    outcome: "tab_output",
    summary: "tab_output",
    output: "tab_output",
    tab_output: "tab_output",
    transcript: "tab_transcript",
    tab_transcript: "tab_transcript",
    details: "tab_goal",
    goal: "tab_goal",
    tab_goal: "tab_goal",
    latest: "tab_latest",
    tab_latest: "tab_latest",
  };

  function resolveReviewTab(rawTabSlug, tabs) {
    const list = Array.isArray(tabs) ? tabs : [];
    if (list.length === 0) {
      return { tab: null, slug: "", matched: false, defaultTab: false, fallbackUsed: false };
    }
    const raw = String(rawTabSlug || "").trim();
    if (!raw) {
      return {
        tab: list[0],
        slug: buildReviewTabSlug(list[0]),
        matched: true,
        defaultTab: true,
        fallbackUsed: false,
      };
    }

    const lower = raw.toLowerCase();

    for (let i = 0; i < list.length; i++) {
      if (String(list[i].id || "") === raw) {
        return {
          tab: list[i],
          slug: buildReviewTabSlug(list[i]),
          matched: true,
          defaultTab: false,
          fallbackUsed: false,
        };
      }
    }

    const builtinId = BUILTIN_REVIEW_TAB_ALIASES[lower];
    if (builtinId) {
      const hit = list.find(function (t) {
        return t.id === builtinId;
      });
      if (hit) {
        return {
          tab: hit,
          slug: buildReviewTabSlug(hit),
          matched: true,
          defaultTab: false,
          fallbackUsed: false,
        };
      }
    }

    for (let i = 0; i < list.length; i++) {
      if (buildReviewTabSlug(list[i]).toLowerCase() === lower) {
        return {
          tab: list[i],
          slug: buildReviewTabSlug(list[i]),
          matched: true,
          defaultTab: false,
          fallbackUsed: false,
        };
      }
    }

    const sep = raw.lastIndexOf("--");
    if (sep !== -1) {
      const embeddedId = raw.slice(sep + 2);
      const hit = list.find(function (t) {
        return String(t.id || "") === embeddedId;
      });
      if (hit) {
        return {
          tab: hit,
          slug: buildReviewTabSlug(hit),
          matched: true,
          defaultTab: false,
          fallbackUsed: false,
        };
      }
    }

    const bareMatches = list.filter(function (t) {
      return slugifyTitle(t.title || t.name || "") === lower;
    });
    if (bareMatches.length === 1) {
      return {
        tab: bareMatches[0],
        slug: buildReviewTabSlug(bareMatches[0]),
        matched: true,
        defaultTab: false,
        fallbackUsed: false,
      };
    }

    return {
      tab: list[0],
      slug: buildReviewTabSlug(list[0]),
      matched: false,
      defaultTab: false,
      fallbackUsed: true,
    };
  }

  function normalizePathnameAndSearch(input) {
    if (input && typeof input === "object" && typeof input.pathname === "string") {
      return {
        pathname: input.pathname || "/",
        search: input.search || "",
      };
    }
    const raw = String(input == null ? "/" : input).trim();
    if (!raw) return { pathname: "/", search: "" };
    if (/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(raw)) {
      try {
        const u = new URL(raw);
        return { pathname: u.pathname || "/", search: u.search || "" };
      } catch (_) {
        return { pathname: "/", search: "", invalid: true };
      }
    }
    const hashIdx = raw.indexOf("#");
    const withoutHash = hashIdx === -1 ? raw : raw.slice(0, hashIdx);
    const qIdx = withoutHash.indexOf("?");
    if (qIdx === -1) {
      return {
        pathname: withoutHash.startsWith("/") ? withoutHash : "/" + withoutHash,
        search: "",
      };
    }
    const p = withoutHash.slice(0, qIdx);
    return {
      pathname: p.startsWith("/") ? p : "/" + p,
      search: withoutHash.slice(qIdx),
    };
  }

  function parseWorkQueryParams(search, overrides) {
    const params = new URLSearchParams(search || "");
    const rawQ = params.get("q");
    const query = rawQ ? rawQ.trim() : "";
    const rawSelected = params.get("selected");
    let selectedRef = null;
    if (rawSelected && rawSelected.trim()) {
      const parsedSel = parseDelegationSegment(encodeURIComponent(rawSelected.trim()));
      if (!parsedSel.invalid) selectedRef = parsedSel;
    }
    const rawSpace = params.get("space");
    const spaceFromQuery = rawSpace ? rawSpace.trim() : "";
    const rawTab = params.get("tab");
    const tabFromQuery = rawTab ? rawTab.trim().toLowerCase() : "";

    let tab = overrides && overrides.tab ? overrides.tab : "now";
    if (!overrides || !overrides.tabExplicit) {
      if (tabFromQuery === "recent") tab = "recent";
      else if (tabFromQuery === "now") tab = "now";
    }
    const spaceSlug = overrides && overrides.spaceSlug ? overrides.spaceSlug : spaceFromQuery;

    return {
      tab: tab,
      spaceSlug: spaceSlug,
      query: query,
      selectedRef: selectedRef,
    };
  }

  function parseUrl(input) {
    const parts = normalizePathnameAndSearch(input);
    const rawPath = parts.pathname || "/";
    const search = parts.search || "";

    if (parts.invalid || rawPath.indexOf("\\") !== -1 || rawPath.startsWith("//")) {
      return { kind: "not_found", path: rawPath + search, reason: "invalid_url" };
    }

    const rawSegments = rawPath.split("/").filter(function (s) {
      return s.length > 0;
    });
    const segments = [];
    for (let i = 0; i < rawSegments.length; i++) {
      const dec = safeDecodeURIComponent(rawSegments[i]);
      if (!dec.ok || dec.value === "." || dec.value === "..") {
        return { kind: "not_found", path: rawPath + search, reason: "invalid_url" };
      }
      segments.push({ raw: rawSegments[i], decoded: dec.value });
    }

    if (segments.length === 0) {
      return { kind: "assistant", review: null };
    }

    const first = segments[0].decoded.toLowerCase();

    if (first === "index.html" && segments.length === 1) {
      return { kind: "assistant", review: null };
    }

    if (first === "assistant") {
      if (segments.length === 1) {
        return { kind: "assistant", review: null };
      }
      if (segments[1].decoded.toLowerCase() === "review" && segments.length <= 3) {
        const rawTab = segments.length === 3 ? segments[2].decoded : "";
        return { kind: "assistant", review: { rawTab: rawTab, tabId: "", tabSlug: rawTab } };
      }
      return { kind: "not_found", path: rawPath + search, reason: "unknown_route" };
    }

    if (first === "review") {
      if (segments.length <= 2) {
        const rawTab = segments.length === 2 ? segments[1].decoded : "";
        return { kind: "assistant", review: { rawTab: rawTab, tabId: "", tabSlug: rawTab } };
      }
      return { kind: "not_found", path: rawPath + search, reason: "unknown_route" };
    }

    if (first === "spaces") {
      if (segments.length < 2 || segments.length > 3) {
        return { kind: "not_found", path: rawPath + search, reason: "unknown_route" };
      }
      const spaceSlug = segments[1].decoded.trim();
      if (!spaceSlug) {
        return { kind: "not_found", path: rawPath + search, reason: "unknown_route" };
      }
      let tab = "now";
      let tabExplicit = false;
      if (segments.length === 3) {
        const sub = segments[2].decoded.toLowerCase();
        if (sub === "recent") {
          tab = "recent";
          tabExplicit = true;
        } else if (sub === "now") {
          tab = "now";
          tabExplicit = true;
        } else {
          return { kind: "not_found", path: rawPath + search, reason: "unknown_route" };
        }
      }
      const q = parseWorkQueryParams(search, {
        tab: tab,
        tabExplicit: tabExplicit,
        spaceSlug: spaceSlug,
      });
      return {
        kind: "work",
        tab: q.tab,
        spaceSlug: q.spaceSlug,
        query: q.query,
        selectedRef: q.selectedRef,
        selectedId: q.selectedRef ? q.selectedRef.id : "",
      };
    }

    if (first === "work") {
      if (segments.length === 1) {
        const q = parseWorkQueryParams(search, { tab: "now", tabExplicit: false, spaceSlug: "" });
        return {
          kind: "work",
          tab: q.tab,
          spaceSlug: q.spaceSlug,
          query: q.query,
          selectedRef: q.selectedRef,
          selectedId: q.selectedRef ? q.selectedRef.id : "",
        };
      }
      const secondLower = segments[1].decoded.toLowerCase();
      if ((secondLower === "now" || secondLower === "recent") && segments.length === 2) {
        const q = parseWorkQueryParams(search, {
          tab: secondLower,
          tabExplicit: true,
          spaceSlug: "",
        });
        return {
          kind: "work",
          tab: q.tab,
          spaceSlug: q.spaceSlug,
          query: q.query,
          selectedRef: q.selectedRef,
          selectedId: q.selectedRef ? q.selectedRef.id : "",
        };
      }
      if (
        segments.length === 2 ||
        (segments.length >= 3 &&
          segments.length <= 4 &&
          segments[2].decoded.toLowerCase() === "review")
      ) {
        const ref = parseDelegationSegment(segments[1].raw);
        if (ref.invalid) {
          return { kind: "not_found", path: rawPath + search, reason: "invalid_url" };
        }
        const review =
          segments.length >= 3
            ? { rawTab: segments.length === 4 ? segments[3].decoded : "", tabId: "", tabSlug: "" }
            : null;
        return {
          kind: "delegation",
          ref: ref,
          delegationId: ref.id || "",
          resolution: "pending",
          ambiguousMatches: [],
          review: review,
        };
      }
      return { kind: "not_found", path: rawPath + search, reason: "unknown_route" };
    }

    if (first === "delegations" || first === "jobs") {
      if (
        segments.length === 2 ||
        (segments.length >= 3 &&
          segments.length <= 4 &&
          segments[2].decoded.toLowerCase() === "review")
      ) {
        const ref = parseDelegationSegment(segments[1].raw);
        if (ref.invalid) {
          return { kind: "not_found", path: rawPath + search, reason: "invalid_url" };
        }
        const review =
          segments.length >= 3
            ? { rawTab: segments.length === 4 ? segments[3].decoded : "", tabId: "", tabSlug: "" }
            : null;
        return {
          kind: "delegation",
          ref: ref,
          delegationId: ref.id || "",
          resolution: "pending",
          ambiguousMatches: [],
          review: review,
        };
      }
      return { kind: "not_found", path: rawPath + search, reason: "unknown_route" };
    }

    return { kind: "not_found", path: rawPath + search, reason: "unknown_route" };
  }

  function resolveJobSpaceSlugHelper(job) {
    if (!job || typeof job !== "object") return "assistant";
    if (typeof job.space_slug === "string" && job.space_slug.trim()) return job.space_slug.trim();
    if (typeof job.space === "string" && job.space.trim()) return job.space.trim();
    if (typeof job.place === "string" && job.place.trim()) return job.place.trim();
    return "assistant";
  }

  function resolveDelegationRef(ref, ctx) {
    const jobs = Array.isArray(ctx && ctx.jobs) ? ctx.jobs : [];
    const detailsMap = ctx && ctx.detailsMap instanceof Map ? ctx.detailsMap : null;
    const errorsMap = ctx && ctx.errorsMap instanceof Map ? ctx.errorsMap : null;
    const receivedSnapshot = Boolean(ctx && ctx.receivedSnapshot);

    const reparsed = ref && ref.raw ? parseDelegationSegment(ref.raw, jobs) : ref;
    if (!reparsed || reparsed.invalid) {
      return {
        resolution: "not_found",
        delegationId: "",
        job: null,
        detail: null,
        ambiguousMatches: [],
      };
    }

    if (reparsed.id) {
      const matchedJob = findJobByDirectId(jobs, reparsed.id);
      const effectiveId = matchedJob ? matchedJob.id : reparsed.id;
      const detail = detailsMap
        ? detailsMap.get(effectiveId) || detailsMap.get(reparsed.id) || null
        : null;
      const err = errorsMap
        ? errorsMap.get(effectiveId) || errorsMap.get(reparsed.id) || null
        : null;

      if (matchedJob || detail) {
        const canonicalId = (detail && detail.id) || (matchedJob && matchedJob.id) || effectiveId;
        return {
          resolution: "resolved",
          delegationId: canonicalId,
          job: matchedJob || null,
          detail: detail || null,
          ambiguousMatches: [],
        };
      }

      if (err && err.status === 404) {
        return {
          resolution: "not_found",
          delegationId: effectiveId,
          job: null,
          detail: null,
          error: err,
          ambiguousMatches: [],
        };
      }

      if (err) {
        return {
          resolution: "error",
          delegationId: effectiveId,
          job: null,
          detail: null,
          error: err,
          ambiguousMatches: [],
        };
      }

      return {
        resolution: "pending",
        delegationId: effectiveId,
        job: null,
        detail: null,
        error: null,
        ambiguousMatches: [],
      };
    }

    const directJob = findJobByDirectId(jobs, reparsed.decoded);
    if (directJob) {
      const detail = detailsMap ? detailsMap.get(directJob.id) || null : null;
      return {
        resolution: "resolved",
        delegationId: directJob.id,
        job: directJob,
        detail: detail,
        ambiguousMatches: [],
      };
    }

    const bareSlug = reparsed.bareSlug || slugifyTitle(reparsed.decoded);
    if (bareSlug) {
      const matches = jobs.filter(function (j) {
        return j && slugifyTitle(j.title || "") === bareSlug;
      });
      if (matches.length === 1) {
        const hit = matches[0];
        const detail = detailsMap ? detailsMap.get(hit.id) || null : null;
        return {
          resolution: "resolved",
          delegationId: hit.id,
          job: hit,
          detail: detail,
          ambiguousMatches: [],
        };
      }
      if (matches.length > 1) {
        return {
          resolution: "ambiguous",
          delegationId: "",
          job: null,
          detail: null,
          ambiguousMatches: matches.slice(),
        };
      }
    }

    const detailByRaw = detailsMap ? detailsMap.get(reparsed.decoded) || null : null;
    if (detailByRaw) {
      return {
        resolution: "resolved",
        delegationId: detailByRaw.id || reparsed.decoded,
        job: null,
        detail: detailByRaw,
        ambiguousMatches: [],
      };
    }

    const errByRaw = errorsMap ? errorsMap.get(reparsed.decoded) || null : null;
    if (errByRaw && errByRaw.status === 404) {
      return {
        resolution: "not_found",
        delegationId: "",
        job: null,
        detail: null,
        error: errByRaw,
        ambiguousMatches: [],
      };
    }
    if (errByRaw) {
      return {
        resolution: "error",
        delegationId: "",
        job: null,
        detail: null,
        error: errByRaw,
        ambiguousMatches: [],
      };
    }

    if (receivedSnapshot) {
      return {
        resolution: "not_found",
        delegationId: "",
        job: null,
        detail: null,
        ambiguousMatches: [],
      };
    }

    return {
      resolution: "pending",
      delegationId: "",
      job: null,
      detail: null,
      ambiguousMatches: [],
    };
  }

  function resolveKnownSpaces(ctx) {
    const spaces = Array.isArray(ctx && ctx.spaces) ? ctx.spaces : [];
    const jobs = Array.isArray(ctx && ctx.jobs) ? ctx.jobs : [];
    const map = new Map();
    for (let i = 0; i < spaces.length; i++) {
      const sp = spaces[i];
      if (!sp || !sp.slug) continue;
      map.set(String(sp.slug).toLowerCase(), {
        slug: String(sp.slug),
        label: String(sp.label || sp.slug),
      });
    }
    for (let i = 0; i < jobs.length; i++) {
      const slug = resolveJobSpaceSlugHelper(jobs[i]);
      const low = slug.toLowerCase();
      if (!map.has(low)) {
        map.set(low, { slug: slug, label: slug === "assistant" ? "Assistant" : slug });
      }
    }
    return map;
  }

  function formatRouteUrl(route, ctx) {
    if (!route || typeof route !== "object") return "/";

    if (route.kind === "assistant") {
      if (route.review) {
        const slug = route.review.tabSlug || route.review.rawTab || "";
        return slug ? "/review/" + encodeURIComponent(slug) : "/review";
      }
      return "/";
    }

    if (route.kind === "work") {
      let base = "/work";
      if (route.spaceSlug) {
        base = "/spaces/" + encodeURIComponent(route.spaceSlug);
      }
      if (route.tab === "recent") {
        base += "/recent";
      }
      const params = new URLSearchParams();
      if (route.query && route.query.trim()) {
        params.set("q", route.query.trim());
      }
      if (route.selectedId) {
        const jobs = Array.isArray(ctx && ctx.jobs) ? ctx.jobs : [];
        const detailsMap = ctx && ctx.detailsMap instanceof Map ? ctx.detailsMap : null;
        const job = findJobByDirectId(jobs, route.selectedId);
        const detail = detailsMap ? detailsMap.get(route.selectedId) : null;
        if (job || detail) {
          const canonicalId = (detail && detail.id) || (job && job.id) || route.selectedId;
          const title = (detail && detail.title) || (job && job.title) || "";
          params.set("selected", buildDelegationSlug(canonicalId, title));
        } else if (route.selectedRef && route.selectedRef.raw) {
          params.set("selected", route.selectedRef.decoded || route.selectedRef.raw);
        } else {
          params.set("selected", buildDelegationSlug(route.selectedId, ""));
        }
      } else if (route.selectedRef && route.selectedRef.raw && !route.dropMissingSelected) {
        params.set("selected", route.selectedRef.decoded || route.selectedRef.raw);
      }
      const qs = params.toString();
      return qs ? base + "?" + qs : base;
    }

    if (route.kind === "delegation") {
      if (route.resolution === "resolved" && route.delegationId) {
        const title = (route.detail && route.detail.title) || (route.job && route.job.title) || "";
        const seg = buildDelegationSlug(route.delegationId, title);
        let url = "/work/" + seg;
        if (route.review) {
          const tabSlug = route.review.tabSlug || route.review.rawTab || "";
          url += tabSlug ? "/review/" + encodeURIComponent(tabSlug) : "/review";
        }
        return url;
      }
      return null;
    }

    return null;
  }

  function resolveRoute(parsedRoute, ctx) {
    const context = ctx && typeof ctx === "object" ? ctx : {};
    const route = parsedRoute || { kind: "assistant", review: null };

    if (route.kind === "not_found") {
      return {
        kind: "not_found",
        path: route.path || "/",
        reason: route.reason || "unknown_route",
        canonicalUrl: null,
        documentTitle: "Not Found · Simplex",
      };
    }

    if (route.kind === "assistant") {
      let review = null;
      if (route.review) {
        const tabs = [{ id: "tab_latest", title: "Latest Output", kind: "doc" }];
        const tabRes = resolveReviewTab(route.review.rawTab, tabs);
        review = {
          rawTab: route.review.rawTab || "",
          tabId: tabRes.tab ? tabRes.tab.id : "tab_latest",
          tabSlug: tabRes.slug || "latest",
          fallbackUsed: Boolean(tabRes.fallbackUsed),
        };
      }
      const resolved = {
        kind: "assistant",
        review: review,
        canonicalUrl: null,
        documentTitle: review ? "Review · Assistant · Simplex" : "Simplex",
      };
      resolved.canonicalUrl = formatRouteUrl(resolved, context);
      return resolved;
    }

    if (route.kind === "work") {
      const knownSpaces = resolveKnownSpaces(context);
      const receivedSnapshot = Boolean(context.receivedSnapshot);
      let spaceSlug = route.spaceSlug || "";
      let spaceLabel = "";
      let spaceNotFound = false;

      if (spaceSlug) {
        const hit = knownSpaces.get(spaceSlug.toLowerCase());
        if (hit) {
          spaceSlug = hit.slug;
          spaceLabel = hit.label;
        } else if (receivedSnapshot) {
          spaceNotFound = true;
        }
      }

      if (spaceNotFound) {
        return {
          kind: "not_found",
          path: formatRouteUrl(route, context) || "/spaces/" + encodeURIComponent(spaceSlug),
          reason: "unknown_space",
          missingSpace: spaceSlug,
          canonicalUrl: null,
          documentTitle: "Space Not Found · Simplex",
        };
      }

      let selectedId = "";
      let dropMissingSelected = false;
      if (route.selectedRef) {
        const selRes = resolveDelegationRef(route.selectedRef, context);
        if (selRes.resolution === "resolved") {
          selectedId = selRes.delegationId;
        } else if (receivedSnapshot) {
          dropMissingSelected = true;
        } else if (selRes.resolution === "pending" && selRes.delegationId) {
          selectedId = selRes.delegationId;
        }
      }

      const resolved = {
        kind: "work",
        tab: route.tab === "recent" ? "recent" : "now",
        spaceSlug: spaceSlug,
        spaceLabel: spaceLabel,
        query: route.query || "",
        selectedRef: dropMissingSelected ? null : route.selectedRef,
        selectedId: selectedId,
        dropMissingSelected: dropMissingSelected,
        canonicalUrl: null,
        documentTitle: "",
      };
      resolved.canonicalUrl = formatRouteUrl(resolved, context);
      if (spaceLabel) {
        resolved.documentTitle =
          (resolved.tab === "recent" ? "Recent · " : "") + spaceLabel + " · Work · Simplex";
      } else {
        resolved.documentTitle =
          resolved.tab === "recent" ? "Recent Work · Simplex" : "Work · Simplex";
      }
      return resolved;
    }

    if (route.kind === "delegation") {
      const res = resolveDelegationRef(route.ref, context);
      const mergedItem =
        res.job && res.detail
          ? Object.assign({}, res.job, res.detail)
          : res.detail || res.job || null;

      let review = null;
      if (route.review) {
        const loadingSet = context.loadingSet instanceof Set ? context.loadingSet : null;
        const errorsMap = context.errorsMap instanceof Map ? context.errorsMap : null;
        const isLoading = Boolean(
          res.delegationId && !res.detail && loadingSet && loadingSet.has(res.delegationId)
        );
        const hasDetailError = Boolean(
          res.delegationId && errorsMap && errorsMap.has(res.delegationId)
        );
        const detailReady = Boolean(res.detail || hasDetailError);
        let tabId = "";
        let tabSlug = route.review.rawTab || "";
        let fallbackUsed = false;

        if (
          !isLoading &&
          res.resolution === "resolved" &&
          typeof context.buildReviewTabs === "function"
        ) {
          const tabs = context.buildReviewTabs(mergedItem || res.detail, res.job);
          const tabRes = resolveReviewTab(route.review.rawTab, tabs);
          if (tabRes.tab) {
            if (!detailReady && !route.review.rawTab) {
              tabId = tabRes.tab.id;
              tabSlug = "";
              fallbackUsed = false;
            } else if (tabRes.fallbackUsed && !detailReady) {
              tabId = "";
              tabSlug = route.review.rawTab || "";
              fallbackUsed = false;
            } else {
              tabId = tabRes.tab.id;
              tabSlug = tabRes.slug;
              fallbackUsed = Boolean(tabRes.fallbackUsed);
            }
          }
        }
        review = {
          rawTab: route.review.rawTab || "",
          tabId: tabId,
          tabSlug: tabSlug,
          loading: isLoading,
          fallbackUsed: fallbackUsed,
        };
      }

      const resolved = {
        kind: "delegation",
        ref: route.ref,
        delegationId: res.delegationId,
        resolution: res.resolution,
        job: res.job,
        detail: res.detail,
        error: res.error || null,
        ambiguousMatches: res.ambiguousMatches,
        review: review,
        canonicalUrl: null,
        documentTitle: "",
      };

      if (res.resolution === "resolved") {
        resolved.canonicalUrl = formatRouteUrl(resolved, context);
        const title = (mergedItem && mergedItem.title) || res.delegationId || "Delegation";
        resolved.documentTitle =
          review && review.tabSlug ? "Review · " + title + " · Simplex" : title + " · Simplex";
      } else if (res.resolution === "ambiguous") {
        resolved.documentTitle = "Choose Work Item · Simplex";
      } else if (res.resolution === "not_found") {
        resolved.documentTitle = "Not Found · Simplex";
      } else if (res.resolution === "error") {
        resolved.documentTitle = "Error Loading Work Item · Simplex";
      } else {
        resolved.documentTitle = (res.delegationId || "Loading") + " · Simplex";
      }
      return resolved;
    }

    return {
      kind: "not_found",
      path: "/",
      reason: "unknown_route",
      canonicalUrl: null,
      documentTitle: "Not Found · Simplex",
    };
  }

  function isSpaNavigableUrl(href, origin) {
    if (typeof href !== "string" || !href.trim()) return false;
    let u;
    try {
      u = new URL(href, origin || "https://simplex.local");
    } catch (_) {
      return false;
    }
    if (u.protocol !== "http:" && u.protocol !== "https:") return false;
    if (origin && u.origin !== origin) return false;
    const p = u.pathname || "/";
    if (
      p === "/api" ||
      p.startsWith("/api/") ||
      p === "/ws" ||
      p.startsWith("/ws/") ||
      p === "/prototypes" ||
      p.startsWith("/prototypes/") ||
      p === "/__arena" ||
      p.startsWith("/__arena/")
    )
      return false;
    const lastSeg = p.split("/").filter(Boolean).pop() || "";
    if (lastSeg && lastSeg.indexOf(".") !== -1 && lastSeg.toLowerCase() !== "index.html") {
      return false;
    }
    return true;
  }

  function readWindowUrl(win) {
    if (!win || !win.location) return "/";
    const p = win.location.pathname || "/";
    const s = win.location.search || "";
    return p + s;
  }

  function createRouter(win, opts) {
    const options = opts && typeof opts === "object" ? opts : {};
    let currentUrl = readWindowUrl(win);
    let parsedRoute = parseUrl(currentUrl);
    let routeSeq = 1;
    let started = false;
    const listeners = new Set();

    function notify(event) {
      listeners.forEach(function (fn) {
        try {
          fn(event);
        } catch (err) {
          if (typeof options.onError === "function") options.onError(err);
        }
      });
    }

    function applyHistory(url, replace, state) {
      if (!win || !win.history) return;
      if (replace) {
        if (typeof win.history.replaceState === "function") {
          win.history.replaceState(state != null ? state : null, "", url);
        }
      } else if (typeof win.history.pushState === "function") {
        win.history.pushState(state != null ? state : null, "", url);
      } else if (typeof win.history.replaceState === "function") {
        win.history.replaceState(state != null ? state : null, "", url);
      }
    }

    function navigate(targetUrl, navOpts) {
      const nOpts = navOpts && typeof navOpts === "object" ? navOpts : {};
      const parts = normalizePathnameAndSearch(targetUrl);
      const safePath = parts.pathname.startsWith("//")
        ? "/" + parts.pathname.replace(/^\/+/, "")
        : parts.pathname;
      let nextUrl = safePath + parts.search;
      let nextParsed = parseUrl(nextUrl);
      if (typeof options.resolveCanonicalUrl === "function" && !nOpts.skipCanonicalize) {
        const canonicalCandidate = options.resolveCanonicalUrl(nextParsed, nextUrl);
        if (canonicalCandidate && typeof canonicalCandidate === "string") {
          const cParts = normalizePathnameAndSearch(canonicalCandidate);
          if (!cParts.pathname.startsWith("//")) {
            nextUrl = cParts.pathname + cParts.search;
            nextParsed = parseUrl(nextUrl);
          }
        }
      }
      const replace = Boolean(nOpts.replace);
      if (nextUrl === currentUrl && !nOpts.force) {
        return { changed: false, seq: routeSeq, url: currentUrl, route: parsedRoute };
      }
      routeSeq += 1;
      currentUrl = nextUrl;
      parsedRoute = nextParsed;
      applyHistory(nextUrl, replace, nOpts.state);
      const ev = {
        reason: replace ? "replace" : "push",
        seq: routeSeq,
        url: currentUrl,
        route: parsedRoute,
        meta: nOpts.meta || null,
      };
      notify(ev);
      return { changed: true, seq: routeSeq, url: currentUrl, route: parsedRoute };
    }

    function canonicalize(canonicalUrl) {
      if (!canonicalUrl || typeof canonicalUrl !== "string") return false;
      const parts = normalizePathnameAndSearch(canonicalUrl);
      if (parts.pathname.startsWith("//")) return false;
      const nextUrl = parts.pathname + parts.search;
      if (nextUrl === currentUrl) return false;
      routeSeq += 1;
      currentUrl = nextUrl;
      parsedRoute = parseUrl(nextUrl);
      const existingState = win && win.history && "state" in win.history ? win.history.state : null;
      applyHistory(nextUrl, true, existingState);
      return true;
    }

    function onPopState() {
      const nextUrl = readWindowUrl(win);
      if (nextUrl === currentUrl) return;
      routeSeq += 1;
      currentUrl = nextUrl;
      parsedRoute = parseUrl(nextUrl);
      notify({
        reason: "popstate",
        seq: routeSeq,
        url: currentUrl,
        route: parsedRoute,
        meta: null,
      });
    }

    function start() {
      if (started) return;
      started = true;
      currentUrl = readWindowUrl(win);
      parsedRoute = parseUrl(currentUrl);
      if (win && typeof win.addEventListener === "function") {
        win.addEventListener("popstate", onPopState);
      }
    }

    function stop() {
      if (!started) return;
      started = false;
      if (win && typeof win.removeEventListener === "function") {
        win.removeEventListener("popstate", onPopState);
      }
    }

    function subscribe(fn) {
      if (typeof fn === "function") listeners.add(fn);
      return function () {
        listeners.delete(fn);
      };
    }

    return {
      start: start,
      stop: stop,
      subscribe: subscribe,
      navigate: navigate,
      canonicalize: canonicalize,
      getUrl: function () {
        return currentUrl;
      },
      getParsedRoute: function () {
        return parsedRoute;
      },
      getSeq: function () {
        return routeSeq;
      },
    };
  }

  const api = {
    VALID_DELEGATION_ID_RE: VALID_DELEGATION_ID_RE,
    RESERVED_WORK_SEGMENTS: RESERVED_WORK_SEGMENTS,
    MAX_TITLE_SLUG_LEN: MAX_TITLE_SLUG_LEN,
    slugifyTitle: slugifyTitle,
    buildDelegationSlug: buildDelegationSlug,
    parseDelegationSegment: parseDelegationSegment,
    buildReviewTabSlug: buildReviewTabSlug,
    resolveReviewTab: resolveReviewTab,
    parseUrl: parseUrl,
    resolveRoute: resolveRoute,
    formatRouteUrl: formatRouteUrl,
    isSpaNavigableUrl: isSpaNavigableUrl,
    createRouter: createRouter,
  };

  if (typeof module !== "undefined" && module.exports) {
    module.exports = api;
  }
  if (typeof globalThis !== "undefined") {
    globalThis.SimplexRouter = api;
  } else if (typeof window !== "undefined") {
    window.SimplexRouter = api;
  }
})();
