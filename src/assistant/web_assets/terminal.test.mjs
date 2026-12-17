import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

import { Ghostty } from "./terminal/ghostty-web.js";
import {
  stripAnsi,
  sanitizeExternalUrl,
  detectLocalPorts,
  Osc8Tracker,
  parseUrls,
  parseFileReferences,
  extractRecentTerminalOutput,
  formatSendToChatSnippet,
  encodeAccessoryKey,
} from "./terminal/terminal-utils.mjs";

const ASSETS_DIR = path.dirname(fileURLToPath(import.meta.url));
const WASM_PATH = path.join(ASSETS_DIR, "terminal", "ghostty-vt.wasm");
const BT = String.fromCharCode(96);

test("Ghostty VT WASM executes TrueColor, wide Unicode/box drawing, OSC-8, alt-screen, resize reflow, and 10k-line burst", async () => {
  const ghostty = await Ghostty.load(WASM_PATH);
  const vt = ghostty.createTerminal(80, 24, { scrollbackLimit: 10000 });
  try {
    vt.write("\x1b[38;2;0;255;136mTRUECOLOR\x1b[0m\r\n");
    vt.write("┌─日本語🚀─┐\r\n");
    vt.write("\x1b]8;;https://ghostty.org\x1b\\Ghostty\x1b]8;;\x1b\\\r\n");
    vt.update();

    const row0 = vt.getLine(0);
    assert.equal(
      row0
        .slice(0, 9)
        .map((c) => String.fromCodePoint(c.codepoint))
        .join(""),
      "TRUECOLOR"
    );
    assert.deepEqual(
      { r: row0[0].fg_r, g: row0[0].fg_g, b: row0[0].fg_b },
      { r: 0, g: 255, b: 136 }
    );

    const row1 = vt.getLine(1);
    assert.equal(String.fromCodePoint(row1[0].codepoint), "┌");
    assert.equal(row1[2].width, 2);

    const row2 = vt.getLine(2);
    assert.ok(row2[0].hyperlink_id > 0, "OSC-8 cell must have non-zero hyperlink_id");

    assert.equal(vt.isAlternateScreen(), false);
    vt.write("\x1b[?1049hVIM_ALT_SCREEN");
    vt.update();
    assert.equal(vt.isAlternateScreen(), true);
    vt.write("\x1b[?1049l");
    vt.update();
    assert.equal(vt.isAlternateScreen(), false);

    vt.resize(44, 18);
    vt.update();
    assert.deepEqual(vt.getDimensions(), { cols: 44, rows: 18 });

    const t0 = performance.now();
    let burst = "";
    for (let i = 0; i < 10000; i++) {
      burst += "line " + i + ": \x1b[38;2;59;184;138mok\x1b[0m\r\n";
    }
    vt.write(burst);
    vt.update();
    const elapsedMs = performance.now() - t0;
    assert.ok(
      elapsedMs < 1500,
      "10k-line burst should finish well under 1.5s, got " + elapsedMs.toFixed(1) + "ms"
    );
    assert.ok(
      vt.getScrollbackLength() > 500,
      "scrollback buffer should retain lines after 10k burst"
    );
  } finally {
    vt.free();
  }
});

test("detectLocalPorts strips ANSI escapes, normalizes local hosts, deduplicates, and rejects invalid ports", () => {
  const sample = [
    "  \x1b[32m➜\x1b[0m  Local:   \x1b[36mhttp://localhost:5173/dashboard\x1b[0m",
    "Listening on 0.0.0.0:8080 and https://127.0.0.1:8443/api.",
    "IPv6 ready at [::1]:3000 and [::]:4000",
    "Ignore bad: localhost:0 localhost:99999 example.com:5173",
  ].join("\n");

  const ports = detectLocalPorts(sample);
  const byPort = new Map(ports.map((p) => [p.port, p]));
  assert.equal(byPort.size, 5);
  assert.equal(byPort.get(5173).url, "http://127.0.0.1:5173/dashboard");
  assert.equal(byPort.get(8080).url, "http://127.0.0.1:8080");
  assert.equal(byPort.get(8443).url, "https://127.0.0.1:8443/api");
  assert.equal(byPort.get(3000).url, "http://127.0.0.1:3000");
  assert.equal(byPort.get(4000).url, "http://127.0.0.1:4000");
});

test("Osc8Tracker handles split chunks, ST and BEL terminators, and rejects unsafe schemes", () => {
  const tracker = new Osc8Tracker();
  tracker.feed("See \x1b]8;;https://ghost");
  tracker.feed("ty.org/docs\x1b\\Ghostty Docs\x1b]8;;\x1b\\ and ");
  tracker.feed("\x1b]8;id=2;http://127.0.0.1:5173\x07Local App\x1b]8;;\x07 ");
  tracker.feed("\x1b]8;;javascript:alert(1)\x1b\\Evil Link\x1b]8;;\x1b\\\n");

  assert.equal(tracker.resolveLabel("Ghostty Docs"), "https://ghostty.org/docs");
  assert.equal(tracker.resolveLabel("Local App"), "http://127.0.0.1:5173/");
  assert.equal(tracker.resolveLabel("Evil Link"), null);

  const matches = tracker.findMatchesInLine("See Ghostty Docs and Local App here");
  assert.equal(matches.length, 2);
  assert.equal(matches[0].text, "Ghostty Docs");
  assert.equal(matches[0].uri, "https://ghostty.org/docs");
  assert.equal(matches[1].text, "Local App");
});

test("parseFileReferences and parseUrls parse Zig/JS stack traces and clean URLs accurately", () => {
  const line =
    "error at src/assistant/web_server.zig:412:15 and ./ui/app.js:88 (see https://simplex.dev/docs(v1).)";
  const refs = parseFileReferences(line);
  assert.equal(refs.length, 2);
  assert.deepEqual(
    refs.map((r) => ({ path: r.path, line: r.line, col: r.col })),
    [
      { path: "src/assistant/web_server.zig", line: 412, col: 15 },
      { path: "./ui/app.js", line: 88, col: null },
    ]
  );

  const urls = parseUrls(line);
  assert.equal(urls.length, 1);
  assert.equal(urls[0].url, "https://simplex.dev/docs(v1)");
  assert.equal(sanitizeExternalUrl("javascript:alert(1)"), null);
});

test("formatSendToChatSnippet strips ANSI, includes title+cwd, switches fence on backticks, and truncates safely", () => {
  const raw =
    "\n\x1b[38;2;0;255;136mGHOSTTY_LIVE_OK\x1b[0m\r\nListening on http://127.0.0.1:5173\n\n";
  const formatted = formatSendToChatSnippet({
    text: raw,
    cwd: "/home/agent/simplex-agent",
    sessionTitle: "bash",
  });
  assert.ok(
    formatted.includes(
      "Terminal (" + BT + "bash" + BT + " · " + BT + "/home/agent/simplex-agent" + BT + "):"
    )
  );
  assert.ok(formatted.includes("GHOSTTY_LIVE_OK"));
  assert.ok(!formatted.includes("\x1b["), "ANSI sequences must be stripped");

  const withFence = formatSendToChatSnippet({
    text: "example:\n" + BT + BT + BT + "zig\nconst x = 1;\n" + BT + BT + BT,
    sessionTitle: "zsh",
  });
  assert.ok(
    withFence.includes("~~~~"),
    "must upgrade outer fence when content contains triple backticks"
  );

  const recent = extractRecentTerminalOutput(["", "first", "second", "third", ""], 2);
  assert.equal(recent, "second\nthird");
});

test("encodeAccessoryKey encodes mobile touch bar keys and sticky Ctrl/Alt modifiers", () => {
  assert.equal(encodeAccessoryKey("esc"), "\x1b");
  assert.equal(encodeAccessoryKey("tab"), "\t");
  assert.equal(encodeAccessoryKey("up"), "\x1b[A");
  assert.equal(encodeAccessoryKey("down"), "\x1b[B");
  assert.equal(encodeAccessoryKey("left"), "\x1b[D");
  assert.equal(encodeAccessoryKey("right"), "\x1b[C");
  assert.equal(encodeAccessoryKey("pipe"), "|");
  assert.equal(encodeAccessoryKey("c", { ctrl: true }), "\x03");
  assert.equal(encodeAccessoryKey("d", { ctrl: true }), "\x04");
  assert.equal(encodeAccessoryKey("b", { alt: true }), "\x1bb");
  assert.equal(stripAnsi("\x1b[31mred\x1b[0m"), "red");
});

test("Right-Dock HTML, CSS, and vendored Ghostty assets uphold CSP and touch target invariants", () => {
  const html = fs.readFileSync(path.join(ASSETS_DIR, "index.html"), "utf8");
  const css = fs.readFileSync(path.join(ASSETS_DIR, "app.css"), "utf8");
  const license = fs.readFileSync(path.join(ASSETS_DIR, "terminal", "LICENSE.ghostty-web"), "utf8");

  const appJs = fs.readFileSync(path.join(ASSETS_DIR, "app.js"), "utf8");
  assert.ok(html.includes('id="rightDock"'));
  assert.ok(html.includes('id="dockLensSwitcher"'));
  assert.ok(html.includes('id="dockTerminalPane"'));
  assert.ok(html.includes('id="termCanvasHost"'));
  assert.ok(html.includes('id="termTouchBar"'));
  assert.ok(
    appJs.includes('id: "terminal"') &&
      appJs.includes('id: "split"') &&
      appJs.includes('id: "browser"') &&
      appJs.includes('id: "files"')
  );
  assert.ok(html.includes('src="/terminal/terminal-panel.js"'));
  assert.ok(!/<script(?![^>]*\bsrc=)/i.test(html), "zero inline <script> tags allowed");
  assert.ok(!/\sstyle="/i.test(html), "zero inline style attributes allowed");
  assert.ok(
    css.includes("min-height: 44px;"),
    "mobile touch accessory keys must meet >=44px target"
  );
  assert.ok(
    license.includes("MIT License"),
    "MIT license attribution for ghostty-web must be vendored"
  );
});
