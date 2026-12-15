const std = @import("std");

const Sha256 = std.crypto.hash.sha2.Sha256;
pub const Digest = [Sha256.digest_length]u8;

pub const Identity = struct {
    key: Digest,
    request: Digest,

    pub fn check(self: Identity, other: Digest) error{IdempotencyConflict}!void {
        if (!std.mem.eql(u8, &self.request, &other)) return error.IdempotencyConflict;
    }
};

pub const SubmitReceipt = struct {
    accepted: bool,
    seq: u64,
    draft_rev: u64,
    entry_id: u64,
};

pub fn fingerprint(allocator: std.mem.Allocator, value: anytype) std.mem.Allocator.Error!Digest {
    const json = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(json);
    var digest: Digest = undefined;
    Sha256.hash(json, &digest, .{});
    return digest;
}
