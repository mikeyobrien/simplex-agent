import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import process from "node:process";

const MODES = {
  "format:check": {
    args: ["format"],
    hint: "Frontend formatting check failed. Run 'npm run format' to fix formatting.",
  },
  lint: {
    args: ["lint", "--error-on-warnings"],
    hint: "Frontend lint check failed. Run 'npm run lint:fix' to apply safe auto-fixes (some issues may require manual fixes).",
  },
  format: {
    args: ["format", "--write"],
    hint: null,
  },
  "lint:fix": {
    args: ["lint", "--write"],
    hint: null,
  },
};

const modeName = process.argv[2];
const mode = MODES[modeName];
if (!mode) {
  console.error(
    "Usage: node scripts/frontend-biome.mjs <format:check|lint|format|lint:fix> [paths...]"
  );
  process.exit(2);
}

const binName = process.platform === "win32" ? "biome.cmd" : "biome";
const biomeBin = path.resolve(process.cwd(), "node_modules", ".bin", binName);
if (!fs.existsSync(biomeBin)) {
  console.error(
    "Local Biome binary not found at " + biomeBin + ". Run 'npm ci' to install frontend tooling."
  );
  process.exit(1);
}

const extraArgs = process.argv.slice(3);
const result = spawnSync(biomeBin, [...mode.args, ...extraArgs], {
  stdio: "inherit",
});

if (result.error) {
  console.error("Failed to run Biome:", result.error.message);
  process.exit(1);
}

const exitCode = result.status ?? 1;
if (exitCode !== 0 && mode.hint) {
  console.error("\n" + mode.hint);
}
process.exit(exitCode);
