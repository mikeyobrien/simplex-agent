const std = @import("std");
const ChatProvider = @import("provider.zig").ChatProvider;

pub fn collectModelIds(
    allocator: std.mem.Allocator,
    root: std.json.Value,
    array_field: []const u8,
    id_fields: []const []const u8,
) ChatProvider.Error![][]u8 {
    if (root != .object) return error.InvalidResponse;
    const models = root.object.get(array_field) orelse return error.InvalidResponse;
    if (models != .array) return error.InvalidResponse;

    var ids: std.ArrayList([]u8) = .empty;
    errdefer {
        for (ids.items) |id| allocator.free(id);
        ids.deinit(allocator);
    }
    for (models.array.items) |item| {
        if (item != .object) continue;
        for (id_fields) |field| {
            const id = item.object.get(field) orelse continue;
            if (id != .string) continue;
            if (id.string.len > 0) {
                const copy = try allocator.dupe(u8, id.string);
                errdefer allocator.free(copy);
                try ids.append(allocator, copy);
            }
            break;
        }
    }
    return ids.toOwnedSlice(allocator);
}
