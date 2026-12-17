#!/usr/bin/env node
import fs from "node:fs";
import zlib from "node:zlib";

const PNG_SIGNATURE = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);

function paethPredictor(a, b, c) {
  const p = a + b - c;
  const pa = Math.abs(p - a);
  const pb = Math.abs(p - b);
  const pc = Math.abs(p - c);
  if (pa <= pb && pa <= pc) return a;
  if (pb <= pc) return b;
  return c;
}

export function decodePng(buffer) {
  if (
    !Buffer.isBuffer(buffer) ||
    buffer.length < 24 ||
    !buffer.subarray(0, 8).equals(PNG_SIGNATURE)
  ) {
    throw new Error("Invalid PNG signature");
  }

  let offset = 8;
  let width = 0;
  let height = 0;
  let bitDepth = 0;
  let colorType = 0;
  let interlace = 0;
  let palette = null;
  let trns = null;
  const idatChunks = [];

  while (offset + 12 <= buffer.length) {
    const length = buffer.readUInt32BE(offset);
    const type = buffer.toString("ascii", offset + 4, offset + 8);
    const dataStart = offset + 8;
    const dataEnd = dataStart + length;
    if (dataEnd + 4 > buffer.length) {
      throw new Error(`Truncated PNG chunk ${type}`);
    }
    const data = buffer.subarray(dataStart, dataEnd);
    offset = dataEnd + 4;

    if (type === "IHDR") {
      if (length !== 13) throw new Error("Invalid IHDR chunk length");
      width = data.readUInt32BE(0);
      height = data.readUInt32BE(4);
      bitDepth = data[8];
      colorType = data[9];
      const compression = data[10];
      const filterMethod = data[11];
      interlace = data[12];
      if (compression !== 0 || filterMethod !== 0) {
        throw new Error(`Unsupported PNG compression/filter (${compression}/${filterMethod})`);
      }
      if (interlace !== 0) {
        throw new Error("Interlaced PNG is not supported by deterministic pixel diff");
      }
      if (bitDepth !== 8) {
        throw new Error(`Unsupported PNG bit depth: ${bitDepth}`);
      }
    } else if (type === "PLTE") {
      palette = data;
    } else if (type === "tRNS") {
      trns = data;
    } else if (type === "IDAT") {
      idatChunks.push(data);
    } else if (type === "IEND") {
      break;
    }
  }

  if (width <= 0 || height <= 0 || idatChunks.length === 0) {
    throw new Error("Incomplete PNG image data");
  }

  const channelsByColorType = { 0: 1, 2: 3, 3: 1, 4: 2, 6: 4 };
  const channels = channelsByColorType[colorType];
  if (!channels) {
    throw new Error(`Unsupported PNG color type: ${colorType}`);
  }
  if (colorType === 3 && !palette) {
    throw new Error("Indexed PNG missing PLTE chunk");
  }

  const raw = zlib.inflateSync(Buffer.concat(idatChunks));
  const bpp = channels;
  const stride = width * bpp;
  const expectedLen = height * (stride + 1);
  if (raw.length < expectedLen) {
    throw new Error(`Inflated PNG length ${raw.length} < expected ${expectedLen}`);
  }

  const recon = Buffer.alloc(height * stride);
  for (let y = 0; y < height; y++) {
    const filterType = raw[y * (stride + 1)];
    const srcRow = y * (stride + 1) + 1;
    const dstRow = y * stride;
    const prevRow = (y - 1) * stride;

    for (let x = 0; x < stride; x++) {
      const filt = raw[srcRow + x];
      const a = x >= bpp ? recon[dstRow + x - bpp] : 0;
      const b = y > 0 ? recon[prevRow + x] : 0;
      const c = x >= bpp && y > 0 ? recon[prevRow + x - bpp] : 0;
      let val;
      if (filterType === 0) val = filt;
      else if (filterType === 1) val = (filt + a) & 0xff;
      else if (filterType === 2) val = (filt + b) & 0xff;
      else if (filterType === 3) val = (filt + ((a + b) >> 1)) & 0xff;
      else if (filterType === 4) val = (filt + paethPredictor(a, b, c)) & 0xff;
      else throw new Error(`Unknown PNG scanline filter type: ${filterType}`);
      recon[dstRow + x] = val;
    }
  }

  const rgba = Buffer.alloc(width * height * 4);
  for (let i = 0, p = 0; i < width * height; i++, p += 4) {
    const src = i * bpp;
    if (colorType === 6) {
      rgba[p] = recon[src];
      rgba[p + 1] = recon[src + 1];
      rgba[p + 2] = recon[src + 2];
      rgba[p + 3] = recon[src + 3];
    } else if (colorType === 2) {
      rgba[p] = recon[src];
      rgba[p + 1] = recon[src + 1];
      rgba[p + 2] = recon[src + 2];
      rgba[p + 3] = 255;
    } else if (colorType === 0) {
      const g = recon[src];
      rgba[p] = g;
      rgba[p + 1] = g;
      rgba[p + 2] = g;
      rgba[p + 3] = 255;
    } else if (colorType === 4) {
      const g = recon[src];
      rgba[p] = g;
      rgba[p + 1] = g;
      rgba[p + 2] = g;
      rgba[p + 3] = recon[src + 1];
    } else if (colorType === 3) {
      const idx = recon[src];
      rgba[p] = palette[idx * 3] ?? 0;
      rgba[p + 1] = palette[idx * 3 + 1] ?? 0;
      rgba[p + 2] = palette[idx * 3 + 2] ?? 0;
      rgba[p + 3] = trns && idx < trns.length ? trns[idx] : 255;
    }
  }

  return { width, height, rgba };
}

export function diffPngFiles(baselinePath, candidatePath, opts = {}) {
  const channelThreshold = typeof opts.channelThreshold === "number" ? opts.channelThreshold : 10;
  const maxDiffRatio = typeof opts.maxDiffRatio === "number" ? opts.maxDiffRatio : 0.02;

  const base = decodePng(fs.readFileSync(baselinePath));
  const cand = decodePng(fs.readFileSync(candidatePath));

  if (base.width !== cand.width || base.height !== cand.height) {
    return {
      baselinePath,
      candidatePath,
      dimensionsMatch: false,
      baselineSize: { width: base.width, height: base.height },
      candidateSize: { width: cand.width, height: cand.height },
      totalPixels: Math.max(base.width * base.height, cand.width * cand.height),
      changedPixels: Math.max(base.width * base.height, cand.width * cand.height),
      diffRatio: 1,
      maxChannelDelta: 255,
      maxDiffRatio,
      passed: false,
      reason: `Dimension mismatch: baseline ${base.width}x${base.height} vs candidate ${cand.width}x${cand.height}`,
    };
  }

  const totalPixels = base.width * base.height;
  let changedPixels = 0;
  let maxChannelDelta = 0;

  for (let i = 0; i < totalPixels * 4; i += 4) {
    const dr = Math.abs(base.rgba[i] - cand.rgba[i]);
    const dg = Math.abs(base.rgba[i + 1] - cand.rgba[i + 1]);
    const db = Math.abs(base.rgba[i + 2] - cand.rgba[i + 2]);
    const da = Math.abs(base.rgba[i + 3] - cand.rgba[i + 3]);
    const delta = Math.max(dr, dg, db, da);
    if (delta > maxChannelDelta) maxChannelDelta = delta;
    if (delta > channelThreshold) changedPixels++;
  }

  const diffRatio = totalPixels > 0 ? Number((changedPixels / totalPixels).toFixed(6)) : 0;
  const passed = diffRatio <= maxDiffRatio;
  return {
    baselinePath,
    candidatePath,
    dimensionsMatch: true,
    width: base.width,
    height: base.height,
    totalPixels,
    changedPixels,
    diffRatio,
    maxChannelDelta,
    maxDiffRatio,
    passed,
    reason: passed
      ? null
      : `Pixel diff ratio ${(diffRatio * 100).toFixed(3)}% exceeds max ${(maxDiffRatio * 100).toFixed(3)}%`,
  };
}

export function diffLayoutBounds(baselineBounds, candidateBounds, maxShiftPx = 8) {
  const diffs = [];
  let maxShiftObserved = 0;

  for (const [viewportKey, baseElements] of Object.entries(baselineBounds || {})) {
    const candElements = (candidateBounds || {})[viewportKey] || {};
    for (const [elKey, baseRect] of Object.entries(baseElements || {})) {
      const candRect = candElements[elKey];
      if (!candRect) {
        diffs.push({
          viewport: viewportKey,
          element: elKey,
          issue: "missing_in_candidate",
          baseline: baseRect,
          candidate: null,
          shiftPx: Infinity,
        });
        maxShiftObserved = Infinity;
        continue;
      }
      const dx = Math.abs((candRect.left ?? 0) - (baseRect.left ?? 0));
      const dy = Math.abs((candRect.top ?? 0) - (baseRect.top ?? 0));
      const dw = Math.abs((candRect.width ?? 0) - (baseRect.width ?? 0));
      const dh = Math.abs((candRect.height ?? 0) - (baseRect.height ?? 0));
      const shiftPx = Number(Math.max(dx, dy, dw, dh).toFixed(2));
      if (shiftPx > maxShiftObserved) maxShiftObserved = shiftPx;
      if (shiftPx > maxShiftPx) {
        diffs.push({
          viewport: viewportKey,
          element: elKey,
          issue: "layout_shift_exceeded",
          shiftPx,
          maxShiftPx,
          baseline: baseRect,
          candidate: candRect,
        });
      }
    }
  }

  return {
    maxShiftPx,
    maxShiftObserved: Number.isFinite(maxShiftObserved) ? maxShiftObserved : -1,
    regressions: diffs,
    passed: diffs.length === 0,
  };
}
