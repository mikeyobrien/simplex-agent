const std = @import("std");
const provider_mod = @import("provider.zig");
const ChatProvider = provider_mod.ChatProvider;
const ModelInfo = provider_mod.ModelInfo;

fn positiveUsizeField(obj: std.json.ObjectMap, field: []const u8) ?usize {
    const val = obj.get(field) orelse return null;
    if (val != .integer or val.integer <= 0) return null;
    return std.math.cast(usize, val.integer);
}

fn minOptional(a: ?usize, b: ?usize) ?usize {
    if (a) |av| {
        if (b) |bv| return @min(av, bv);
        return av;
    }
    return b;
}

pub fn extractContextWindowTokens(obj: std.json.ObjectMap) ?usize {
    var runtime_min: ?usize = null;
    runtime_min = minOptional(runtime_min, positiveUsizeField(obj, "max_model_len"));
    runtime_min = minOptional(runtime_min, positiveUsizeField(obj, "n_ctx"));
    runtime_min = minOptional(runtime_min, positiveUsizeField(obj, "context_length"));
    runtime_min = minOptional(runtime_min, positiveUsizeField(obj, "context_window"));
    runtime_min = minOptional(runtime_min, positiveUsizeField(obj, "max_context_length"));

    if (obj.get("meta")) |meta_val| {
        if (meta_val == .object) {
            runtime_min = minOptional(runtime_min, positiveUsizeField(meta_val.object, "n_ctx"));
        }
    }
    if (obj.get("top_provider")) |tp_val| {
        if (tp_val == .object) {
            runtime_min = minOptional(runtime_min, positiveUsizeField(tp_val.object, "context_length"));
            runtime_min = minOptional(runtime_min, positiveUsizeField(tp_val.object, "context_window"));
        }
    }

    if (runtime_min) |limit| return limit;

    var train_min: ?usize = null;
    train_min = minOptional(train_min, positiveUsizeField(obj, "n_ctx_train"));
    if (obj.get("meta")) |meta_val| {
        if (meta_val == .object) {
            train_min = minOptional(train_min, positiveUsizeField(meta_val.object, "n_ctx_train"));
        }
    }
    return train_min;
}

pub fn collectModelInfos(
    allocator: std.mem.Allocator,
    root: std.json.Value,
    array_field: []const u8,
    id_fields: []const []const u8,
) ChatProvider.Error![]ModelInfo {
    if (root != .object) return error.InvalidResponse;
    const models = root.object.get(array_field) orelse return error.InvalidResponse;
    if (models != .array) return error.InvalidResponse;

    var infos: std.ArrayList(ModelInfo) = .empty;
    errdefer {
        for (infos.items) |info| info.deinit(allocator);
        infos.deinit(allocator);
    }
    for (models.array.items) |item| {
        if (item != .object) continue;
        for (id_fields) |field| {
            const id = item.object.get(field) orelse continue;
            if (id != .string) continue;
            if (id.string.len > 0) {
                const copy = try allocator.dupe(u8, id.string);
                errdefer allocator.free(copy);
                try infos.append(allocator, .{
                    .id = copy,
                    .context_window_tokens = extractContextWindowTokens(item.object),
                });
            }
            break;
        }
    }
    return infos.toOwnedSlice(allocator);
}

pub fn collectModelIds(
    allocator: std.mem.Allocator,
    root: std.json.Value,
    array_field: []const u8,
    id_fields: []const []const u8,
) ChatProvider.Error![][]u8 {
    const infos = try collectModelInfos(allocator, root, array_field, id_fields);
    var moved: usize = 0;
    errdefer {
        for (infos[moved..]) |info| info.deinit(allocator);
        allocator.free(infos);
    }
    const ids = try allocator.alloc([]u8, infos.len);
    for (infos, 0..) |info, idx| {
        ids[idx] = info.id;
        moved += 1;
    }
    allocator.free(infos);
    return ids;
}
