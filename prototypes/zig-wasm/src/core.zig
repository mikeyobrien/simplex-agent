// Simplex Universal Lab — Prototype A: Zig 0.17.1 wasm32-freestanding Core
// Implements:
//  1. Incremental block/transcript ring buffer in WASM linear memory (16,384 items + 12MB UTF-8 arena)
//  2. Fast case-insensitive fuzzy search with subsequence/boundary/exact scoring across 10,000+ items
//  3. O(log N) virtualized viewport slice calculator with responsive wrap-height layout

const MAX_ITEMS: u32 = 16384;
const ARENA_CAP: u32 = 6 * 1024 * 1024; // 6 MiB contiguous UTF-8 text arena
const SCRATCH_CAP: u32 = 64 * 1024; // 64 KiB host <-> wasm exchange buffer
const MAX_RESULTS: u32 = 200;

pub const FLAG_COLLAPSED: u8 = 1 << 0;
pub const FLAG_STREAMING: u8 = 1 << 1;

pub const KIND_TEXT: u8 = 0;
pub const KIND_CODE: u8 = 1;
pub const KIND_TOOL: u8 = 2;

pub const Item = extern struct {
    id: u32,
    role: u8, // 0 = user, 1 = assistant, 2 = tool
    kind: u8, // 0 = text, 1 = code, 2 = tool
    flags: u8, // bit0 = collapsed, bit1 = streaming
    status: u8, // 0 = ok, 1 = running, 2 = warn
    title_off: u32,
    title_len: u32,
    body_off: u32,
    body_len: u32,
    meta_off: u32,
    meta_len: u32,
    height_px: u32,
    y_offset: u32,
    timestamp_s: u32,
    duration_ms: u32,
};

pub const SearchResult = extern struct {
    idx: u32,
    score: i32,
};

var items: [MAX_ITEMS]Item = undefined;
var arena: [ARENA_CAP]u8 = undefined;
var scratch: [SCRATCH_CAP]u8 = undefined;
var search_results: [MAX_RESULTS]SearchResult = undefined;

var item_count: u32 = 0;
var next_id: u32 = 1;
var arena_head: u32 = 0;
var total_height: u32 = 0;
var viewport_width: u32 = 960;

var slice_start: u32 = 0;
var slice_end: u32 = 0;

var last_search_count: u32 = 0;
var last_search_total_matches: u32 = 0;

const ITEM_GAP_PX: u32 = 10;

export fn init() void {
    item_count = 0;
    next_id = 1;
    arena_head = 0;
    total_height = 0;
    slice_start = 0;
    slice_end = 0;
    last_search_count = 0;
    last_search_total_matches = 0;
}

export fn get_scratch_ptr() [*]u8 {
    return &scratch;
}

export fn get_scratch_cap() u32 {
    return SCRATCH_CAP;
}

export fn get_arena_ptr() [*]const u8 {
    return &arena;
}

export fn get_arena_used() u32 {
    return arena_head;
}

export fn get_items_ptr() [*]const Item {
    return &items;
}

export fn get_item_count() u32 {
    return item_count;
}

export fn get_item_stride() u32 {
    return @sizeOf(Item);
}

export fn get_slice_start() u32 {
    return slice_start;
}

export fn get_slice_end() u32 {
    return slice_end;
}

export fn get_total_height() u32 {
    return total_height;
}

export fn get_item_y(idx: u32) u32 {
    if (idx >= item_count) return 0;
    return items[idx].y_offset;
}

export fn get_item_height(idx: u32) u32 {
    if (idx >= item_count) return 0;
    return items[idx].height_px;
}

export fn get_item_flags(idx: u32) u8 {
    if (idx >= item_count) return 0;
    return items[idx].flags;
}

export fn get_search_total_matches() u32 {
    return last_search_total_matches;
}

export fn get_search_result_idx(k: u32) u32 {
    if (k >= last_search_count) return 0;
    return search_results[k].idx;
}

export fn get_search_result_score(k: u32) i32 {
    if (k >= last_search_count) return 0;
    return search_results[k].score;
}

export fn get_memory_stats_bytes() u32 {
    return item_count * @sizeOf(Item) + arena_head;
}

fn countWrappedLines(off: u32, len: u32, chars_per_line: u32) u32 {
    if (len == 0) return 1;
    const cpl: u32 = if (chars_per_line < 18) 18 else chars_per_line;
    var lines: u32 = 1;
    var col: u32 = 0;
    var i: u32 = 0;
    while (i < len) : (i += 1) {
        const ch = arena[off + i];
        if (ch == '\n') {
            lines += 1;
            col = 0;
        } else {
            col += 1;
            if (col >= cpl) {
                lines += 1;
                col = 0;
            }
        }
    }
    return lines;
}

fn computeItemHeight(item: *const Item) u32 {
    const content_w: u32 = if (viewport_width > 72) viewport_width - 56 else 260;
    if (item.kind == KIND_TOOL) {
        if ((item.flags & FLAG_COLLAPSED) != 0) {
            return 52;
        }
        const cpl = content_w / 7;
        const body_lines = countWrappedLines(item.body_off, item.body_len, cpl);
        const clamped_lines = if (body_lines > 18) 18 else body_lines;
        return 66 + clamped_lines * 18;
    }
    if (item.kind == KIND_CODE) {
        const cpl = content_w / 7;
        const body_lines = countWrappedLines(item.body_off, item.body_len, cpl);
        const clamped_lines = if (body_lines > 22) 22 else body_lines;
        return 74 + clamped_lines * 19;
    }
    const cpl = content_w / 8;
    const body_lines = countWrappedLines(item.body_off, item.body_len, cpl);
    const clamped_lines = if (body_lines > 24) 24 else body_lines;
    return 56 + clamped_lines * 21;
}

fn recomputeOffsetsFrom(start_idx: u32) void {
    var y: u32 = if (start_idx == 0) 12 else items[start_idx - 1].y_offset + items[start_idx - 1].height_px + ITEM_GAP_PX;
    var i: u32 = start_idx;
    while (i < item_count) : (i += 1) {
        items[i].y_offset = y;
        y += items[i].height_px + ITEM_GAP_PX;
    }
    total_height = y + 24;
}

export fn set_viewport_width(width_px: u32) u32 {
    const clamped = if (width_px < 280) 280 else width_px;
    viewport_width = clamped;
    var i: u32 = 0;
    var y: u32 = 12;
    while (i < item_count) : (i += 1) {
        const h = computeItemHeight(&items[i]);
        items[i].height_px = h;
        items[i].y_offset = y;
        y += h + ITEM_GAP_PX;
    }
    total_height = y + 24;
    return total_height;
}

fn arenaAllocCopy(src_off: u32, len: u32) u32 {
    if (len == 0) return arena_head;
    if (arena_head + len > ARENA_CAP) {
        // Ring-buffer wrap when arena reaches capacity
        arena_head = 0;
    }
    const dst_off = arena_head;
    var i: u32 = 0;
    while (i < len) : (i += 1) {
        arena[dst_off + i] = scratch[src_off + i];
    }
    arena_head += len;
    return dst_off;
}

export fn push_item(
    role: u8,
    kind: u8,
    flags: u8,
    status: u8,
    timestamp_s: u32,
    duration_ms: u32,
    title_len: u32,
    body_len: u32,
    meta_len: u32,
) u32 {
    if (title_len + body_len + meta_len > SCRATCH_CAP) return 0xFFFFFFFF;

    // Ring eviction if at MAX_ITEMS: shift oldest 256 items out to keep room
    if (item_count >= MAX_ITEMS) {
        const drop: u32 = 256;
        var i: u32 = 0;
        while (i + drop < item_count) : (i += 1) {
            items[i] = items[i + drop];
        }
        item_count -= drop;
        recomputeOffsetsFrom(0);
    }

    const title_off = arenaAllocCopy(0, title_len);
    const body_off = arenaAllocCopy(title_len, body_len);
    const meta_off = arenaAllocCopy(title_len + body_len, meta_len);

    const idx = item_count;
    const prev_y: u32 = if (idx == 0) 12 else items[idx - 1].y_offset + items[idx - 1].height_px + ITEM_GAP_PX;

    items[idx] = Item{
        .id = next_id,
        .role = role,
        .kind = kind,
        .flags = flags,
        .status = status,
        .title_off = title_off,
        .title_len = title_len,
        .body_off = body_off,
        .body_len = body_len,
        .meta_off = meta_off,
        .meta_len = meta_len,
        .height_px = 64,
        .y_offset = prev_y,
        .timestamp_s = timestamp_s,
        .duration_ms = duration_ms,
    };

    const h = computeItemHeight(&items[idx]);
    items[idx].height_px = h;
    total_height = prev_y + h + ITEM_GAP_PX + 24;

    item_count += 1;
    next_id += 1;
    return idx;
}

// In-place incremental token append to the tail item (zero JS reallocation!)
export fn append_stream_delta(delta_len: u32) u32 {
    if (item_count == 0 or delta_len == 0 or delta_len > SCRATCH_CAP) return 0;
    const idx = item_count - 1;
    var item = &items[idx];

    // If tail body sits right at arena_head, append directly in place!
    if (item.body_off + item.body_len == arena_head and arena_head + delta_len <= ARENA_CAP) {
        var i: u32 = 0;
        while (i < delta_len) : (i += 1) {
            arena[arena_head + i] = scratch[i];
        }
        arena_head += delta_len;
        item.body_len += delta_len;
    } else {
        // Relocate tail body contiguously in arena
        const new_len = item.body_len + delta_len;
        if (arena_head + new_len > ARENA_CAP) {
            arena_head = 0;
        }
        const new_off = arena_head;
        var i: u32 = 0;
        while (i < item.body_len) : (i += 1) {
            arena[new_off + i] = arena[item.body_off + i];
        }
        var j: u32 = 0;
        while (j < delta_len) : (j += 1) {
            arena[new_off + item.body_len + j] = scratch[j];
        }
        item.body_off = new_off;
        item.body_len = new_len;
        arena_head += new_len;
    }

    item.flags |= FLAG_STREAMING;
    const new_h = computeItemHeight(item);
    if (new_h != item.height_px) {
        item.height_px = new_h;
        total_height = item.y_offset + new_h + ITEM_GAP_PX + 24;
    }
    return item.body_len;
}

export fn finish_stream_tail() void {
    if (item_count == 0) return;
    items[item_count - 1].flags &= ~FLAG_STREAMING;
}

export fn toggle_collapse(idx: u32) u32 {
    if (idx >= item_count) return 0;
    items[idx].flags ^= FLAG_COLLAPSED;
    items[idx].height_px = computeItemHeight(&items[idx]);
    recomputeOffsetsFrom(idx);
    return if ((items[idx].flags & FLAG_COLLAPSED) != 0) 1 else 0;
}

export fn set_item_collapsed(idx: u32, collapsed: u8) void {
    if (idx >= item_count) return;
    const cur = (items[idx].flags & FLAG_COLLAPSED) != 0;
    const want = collapsed != 0;
    if (cur == want) return;
    if (want) {
        items[idx].flags |= FLAG_COLLAPSED;
    } else {
        items[idx].flags &= ~FLAG_COLLAPSED;
    }
    items[idx].height_px = computeItemHeight(&items[idx]);
    recomputeOffsetsFrom(idx);
}

export fn set_all_tools_collapsed(collapsed: u8) u32 {
    var i: u32 = 0;
    var y: u32 = 12;
    while (i < item_count) : (i += 1) {
        if (items[i].kind == KIND_TOOL) {
            if (collapsed != 0) {
                items[i].flags |= FLAG_COLLAPSED;
            } else {
                items[i].flags &= ~FLAG_COLLAPSED;
            }
            items[i].height_px = computeItemHeight(&items[i]);
        }
        items[i].y_offset = y;
        y += items[i].height_px + ITEM_GAP_PX;
    }
    total_height = y + 24;
    return total_height;
}

// O(log N) binary search virtualized viewport slice calculator
export fn compute_viewport_slice(scroll_top: u32, viewport_h: u32, overscan: u32) u32 {
    if (item_count == 0) {
        slice_start = 0;
        slice_end = 0;
        return 0;
    }

    // Find first item whose bottom (y_offset + height_px) >= scroll_top
    var lo: u32 = 0;
    var hi: u32 = item_count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid].y_offset + items[mid].height_px < scroll_top) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }

    const start_idx: u32 = if (lo > overscan) lo - overscan else 0;
    const view_bottom: u32 = scroll_top + viewport_h;

    var end_idx: u32 = lo;
    while (end_idx < item_count and items[end_idx].y_offset <= view_bottom) : (end_idx += 1) {}

    end_idx += overscan;
    if (end_idx > item_count) end_idx = item_count;

    slice_start = start_idx;
    slice_end = end_idx;
    return end_idx - start_idx;
}

inline fn toLowerAscii(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

inline fn isBoundary(c: u8) bool {
    return c == ' ' or c == '_' or c == '-' or c == '/' or c == '.' or c == ':' or c == '(' or c == '\n';
}

// Fast fuzzy scorer over a slice of arena bytes (case-insensitive)
fn scoreField(q_buf: [*]const u8, q_len: u32, off: u32, len: u32) i32 {
    if (q_len == 0 or len == 0) return -1;
    var qi: u32 = 0;
    var score: i32 = 0;
    var streak: i32 = 0;
    var prev_boundary: bool = true;
    var first_match: i32 = -1;

    if (len < q_len) return -1;
    var i: u32 = 0;
    while (i < len) : (i += 1) {
        if (len - i < q_len - qi) return -1;
        const ch = toLowerAscii(arena[off + i]);
        if (ch == q_buf[qi]) {
            if (first_match < 0) first_match = @intCast(i);
            streak += 1;
            score += 10 + streak * 6;
            if (prev_boundary) score += 14;
            qi += 1;
            if (qi == q_len) {
                // Early-position bonus & density bonus
                const pos_penalty: i32 = if (first_match > 60) 60 else first_match;
                return score + 40 - pos_penalty;
            }
        } else {
            streak = 0;
        }
        prev_boundary = isBoundary(ch);
    }
    return -1;
}

export fn fuzzy_search(query_len: u32, max_results_in: u32) u32 {
    const limit = if (max_results_in == 0 or max_results_in > MAX_RESULTS) MAX_RESULTS else max_results_in;
    last_search_count = 0;
    last_search_total_matches = 0;

    if (query_len == 0 or query_len > 128) {
        // Return newest items when query is empty
        var k: u32 = 0;
        while (k < limit and k < item_count) : (k += 1) {
            search_results[k] = SearchResult{
                .idx = item_count - 1 - k,
                .score = @intCast(1000 - k),
            };
        }
        last_search_count = k;
        last_search_total_matches = item_count;
        return k;
    }

    var q_lower: [128]u8 = undefined;
    var ql: u32 = 0;
    var qi: u32 = 0;
    while (qi < query_len) : (qi += 1) {
        const c = toLowerAscii(scratch[qi]);
        if (c != ' ' or (ql > 0 and q_lower[ql - 1] != ' ')) {
            q_lower[ql] = c;
            ql += 1;
        }
    }
    while (ql > 0 and q_lower[ql - 1] == ' ') : (ql -= 1) {}
    if (ql == 0) return 0;

    var res_count: u32 = 0;
    var min_top_score: i32 = -2147483648;
    var matches: u32 = 0;

    var i: u32 = 0;
    while (i < item_count) : (i += 1) {
        const it = &items[i];
        const s_title = scoreField(&q_lower, ql, it.title_off, it.title_len);
        const s_meta = scoreField(&q_lower, ql, it.meta_off, it.meta_len);
        const s_body = scoreField(&q_lower, ql, it.body_off, it.body_len);

        var best: i32 = -1;
        if (s_title >= 0) best = s_title + 45;
        if (s_meta >= 0 and s_meta + 25 > best) best = s_meta + 25;
        if (s_body >= 0 and s_body > best) best = s_body;

        if (best >= 0) {
            matches += 1;
            if (res_count < limit or best > min_top_score) {
                // Insertion sort into top-K array
                var pos: u32 = if (res_count < limit) res_count else limit - 1;
                if (res_count < limit) res_count += 1;
                while (pos > 0 and search_results[pos - 1].score < best) : (pos -= 1) {
                    search_results[pos] = search_results[pos - 1];
                }
                search_results[pos] = SearchResult{ .idx = i, .score = best };
                min_top_score = search_results[res_count - 1].score;
            }
        }
    }

    last_search_count = res_count;
    last_search_total_matches = matches;
    return res_count;
}
