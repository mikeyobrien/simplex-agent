const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Target = struct {
    repo: []const u8,
    subdir: []const u8 = "",
    baseCommit: ?[]const u8 = null,

    pub fn fromPaths(root: []const u8, cwd: []const u8) !Target {
        if (std.mem.eql(u8, root, cwd)) return .{ .repo = root };
        if (!std.mem.startsWith(u8, cwd, root)) return error.InvalidDelegationTarget;
        const rest = cwd[root.len..];
        if (std.mem.endsWith(u8, root, std.fs.path.sep_str)) return .{ .repo = root, .subdir = rest };
        if (rest[0] != std.fs.path.sep) return error.InvalidDelegationTarget;
        return .{ .repo = root, .subdir = rest[1..] };
    }

    pub fn valid(self: Target) bool {
        if (!std.fs.path.isAbsolute(self.repo) or std.mem.indexOfScalar(u8, self.repo, 0) != null) return false;
        if (self.baseCommit) |commit| if (!isCommit(commit)) return false;
        if (self.subdir.len == 0) return true;
        if (std.fs.path.isAbsolute(self.subdir) or std.mem.indexOfScalar(u8, self.subdir, 0) != null) return false;
        var components = std.mem.splitScalar(u8, self.subdir, std.fs.path.sep);
        while (components.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        }
        return true;
    }

    pub fn workingDir(self: Target, allocator: Allocator) Allocator.Error![]u8 {
        if (self.subdir.len == 0) return allocator.dupe(u8, self.repo);
        return std.fs.path.join(allocator, &.{ self.repo, self.subdir });
    }

    pub fn clone(self: Target, allocator: Allocator) Allocator.Error!Target {
        const repo = try allocator.dupe(u8, self.repo);
        errdefer allocator.free(repo);
        const subdir = try allocator.dupe(u8, self.subdir);
        errdefer allocator.free(subdir);
        return .{ .repo = repo, .subdir = subdir, .baseCommit = try dupeOptional(allocator, self.baseCommit) };
    }

    pub fn deinit(self: Target, allocator: Allocator) void {
        allocator.free(self.repo);
        allocator.free(self.subdir);
        if (self.baseCommit) |commit| allocator.free(commit);
    }
};

pub const Boundary = struct {
    kind: Kind,
    profile: ?[]const u8,
    generation: u64 = 0,
    status: Status = .unprepared,
    runtime: ?Runtime = null,

    pub const Kind = enum {
        shared,
        readonly,
        worktree,
        container,
        remote,

        pub fn name(self: Kind) []const u8 {
            return if (self == .readonly) "read-only" else @tagName(self);
        }

        pub fn parse(raw: []const u8) ?Kind {
            if (std.ascii.eqlIgnoreCase(raw, "shared")) return .shared;
            if (std.ascii.eqlIgnoreCase(raw, "read-only") or std.ascii.eqlIgnoreCase(raw, "readonly") or std.ascii.eqlIgnoreCase(raw, "read_only")) return .readonly;
            if (std.ascii.eqlIgnoreCase(raw, "worktree")) return .worktree;
            return null;
        }
    };

    pub const Spec = struct {
        kind: Kind,
        profile: ?[]const u8 = null,

        pub fn valid(self: Spec) bool {
            return switch (self.kind) {
                .container, .remote => if (self.profile) |profile| isProfileId(profile) else false,
                .shared, .readonly, .worktree => self.profile == null,
            };
        }
    };

    pub const Status = enum { unprepared, preparing, prepared, released };
    pub const Enforcement = enum { none, advisory, checkout_only, enforced };
    pub const Capabilities = struct {
        exec: bool = false,
        read_files: bool = false,
        write_files: bool = false,
        reattach: bool = false,
    };

    pub const Handle = union(enum) {
        worktree: struct { path: []const u8, branch: []const u8 },
        container: []const u8,
        remote: []const u8,

        pub fn validFor(self: Handle, kind: Kind) bool {
            return switch (self) {
                .worktree => |wt| kind == .worktree and std.fs.path.isAbsolute(wt.path) and wt.branch.len != 0,
                .container => |id| kind == .container and isOpaqueId(id),
                .remote => |id| kind == .remote and isOpaqueId(id),
            };
        }

        fn clone(self: Handle, allocator: Allocator) Allocator.Error!Handle {
            return switch (self) {
                .worktree => |wt| blk: {
                    const path = try allocator.dupe(u8, wt.path);
                    errdefer allocator.free(path);
                    break :blk .{ .worktree = .{ .path = path, .branch = try allocator.dupe(u8, wt.branch) } };
                },
                .container => |id| .{ .container = try allocator.dupe(u8, id) },
                .remote => |id| .{ .remote = try allocator.dupe(u8, id) },
            };
        }

        fn deinit(self: Handle, allocator: Allocator) void {
            switch (self) {
                .worktree => |wt| {
                    allocator.free(wt.path);
                    allocator.free(wt.branch);
                },
                .container, .remote => |id| allocator.free(id),
            }
        }
    };

    pub const Runtime = struct {
        handle: Handle,
        capabilities: Capabilities,
        enforcement: Enforcement,

        pub fn clone(self: Runtime, allocator: Allocator) Allocator.Error!Runtime {
            var copy = self;
            copy.handle = try self.handle.clone(allocator);
            return copy;
        }

        pub fn deinit(self: Runtime, allocator: Allocator) void {
            self.handle.deinit(allocator);
        }
    };

    pub fn init(specification: Spec, allocator: Allocator) Allocator.Error!Boundary {
        return .{ .kind = specification.kind, .profile = try dupeOptional(allocator, specification.profile) };
    }

    pub fn spec(self: Boundary) Spec {
        return .{ .kind = self.kind, .profile = self.profile };
    }

    pub fn canFinish(self: Boundary) bool {
        return switch (self.kind) {
            .shared, .readonly => true,
            .worktree, .container, .remote => self.status == .prepared,
        };
    }

    pub fn enforcement(self: Boundary) Enforcement {
        if (self.kind == .readonly) return .enforced;
        if (self.runtime) |runtime| return runtime.enforcement;
        return .none;
    }

    pub fn capabilities(self: Boundary) Capabilities {
        if (self.runtime) |runtime| return runtime.capabilities;
        return switch (self.kind) {
            .shared => .{ .exec = true, .read_files = true, .write_files = true },
            .readonly => .{ .exec = false, .read_files = true, .write_files = false },
            else => .{},
        };
    }

    pub fn worktreePath(self: Boundary) []const u8 {
        if (self.runtime) |runtime| if (runtime.handle == .worktree) return runtime.handle.worktree.path;
        return "";
    }

    pub fn branchName(self: Boundary) []const u8 {
        if (self.runtime) |runtime| if (runtime.handle == .worktree) return runtime.handle.worktree.branch;
        return "";
    }

    pub fn remoteId(self: Boundary) []const u8 {
        if (self.runtime) |runtime| if (runtime.handle == .remote) return runtime.handle.remote;
        return "";
    }

    pub fn clone(self: Boundary, allocator: Allocator) Allocator.Error!Boundary {
        var copy = self;
        copy.profile = try dupeOptional(allocator, self.profile);
        errdefer if (copy.profile) |profile| allocator.free(profile);
        copy.runtime = if (self.runtime) |runtime| try runtime.clone(allocator) else null;
        return copy;
    }

    pub fn deinit(self: Boundary, allocator: Allocator) void {
        if (self.profile) |profile| allocator.free(profile);
        if (self.runtime) |runtime| runtime.deinit(allocator);
    }
};

pub const Evidence = union(enum) {
    git_commit: []const u8,
    patch: struct { baseCommit: []const u8, digest: []const u8 },
    artifact: []const u8,

    pub fn valid(self: Evidence) bool {
        return switch (self) {
            .git_commit => |commit| isCommit(commit),
            .patch => |patch| isCommit(patch.baseCommit) and isOpaqueId(patch.digest),
            .artifact => |id| isOpaqueId(id),
        };
    }

    fn clone(self: Evidence, allocator: Allocator) Allocator.Error!Evidence {
        return switch (self) {
            .git_commit => |commit| .{ .git_commit = try allocator.dupe(u8, commit) },
            .patch => |patch| blk: {
                const base = try allocator.dupe(u8, patch.baseCommit);
                errdefer allocator.free(base);
                break :blk .{ .patch = .{ .baseCommit = base, .digest = try allocator.dupe(u8, patch.digest) } };
            },
            .artifact => |id| .{ .artifact = try allocator.dupe(u8, id) },
        };
    }

    fn deinit(self: Evidence, allocator: Allocator) void {
        switch (self) {
            .git_commit, .artifact => |value| allocator.free(value),
            .patch => |patch| {
                allocator.free(patch.baseCommit);
                allocator.free(patch.digest);
            },
        }
    }
};

pub const DeliveryRequirement = enum { push, pr };
pub const DeliveryStatus = enum { verified, push_unverified, pr_unverified };

pub const Result = struct {
    rev: u64,
    generation: u64,
    summary: []const u8,
    evidence: []const Evidence,
    delivery_status: ?DeliveryStatus = null,

    pub fn clone(self: Result, allocator: Allocator) Allocator.Error!Result {
        const summary = try allocator.dupe(u8, self.summary);
        errdefer allocator.free(summary);
        const evidence = try allocator.alloc(Evidence, self.evidence.len);
        var copied: usize = 0;
        errdefer {
            for (evidence[0..copied]) |item| item.deinit(allocator);
            allocator.free(evidence);
        }
        for (self.evidence, evidence) |item, *slot| {
            slot.* = try item.clone(allocator);
            copied += 1;
        }
        return .{ .rev = self.rev, .generation = self.generation, .summary = summary, .evidence = evidence, .delivery_status = self.delivery_status };
    }

    pub fn deinit(self: Result, allocator: Allocator) void {
        allocator.free(self.summary);
        for (self.evidence) |item| item.deinit(allocator);
        allocator.free(self.evidence);
    }
};

fn dupeOptional(allocator: Allocator, value: ?[]const u8) Allocator.Error!?[]const u8 {
    return if (value) |text| try allocator.dupe(u8, text) else null;
}

pub fn isCommit(value: []const u8) bool {
    if (value.len != 40 and value.len != 64) return false;
    for (value) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn isOpaqueId(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

fn isProfileId(value: []const u8) bool {
    if (value.len == 0 or value[0] == '.' or value[0] == '-') return false;
    return isOpaqueId(value);
}

test "readonly boundary reports enforced read-only capabilities" {
    const boundary = try Boundary.init(.{ .kind = .readonly }, std.testing.allocator);
    defer boundary.deinit(std.testing.allocator);
    try std.testing.expectEqual(.enforced, boundary.enforcement());
    try std.testing.expect(boundary.capabilities().read_files);
    try std.testing.expect(!boundary.capabilities().write_files);
    try std.testing.expect(!boundary.capabilities().exec);
}

test "typed targets cannot address a sibling directory through their subdir" {
    try std.testing.expectError(error.InvalidDelegationTarget, Target.fromPaths("/repos/app", "/repos/app2/src"));
    try std.testing.expect(!(Target{ .repo = "/repos/app", .subdir = "../app2" }).valid());
    const target = try Target.fromPaths("/repos/app", "/repos/app/src");
    try std.testing.expectEqualStrings("src", target.subdir);
}

test "runtime handles and artifact references do not accept bearer URLs" {
    try std.testing.expect(!(Boundary.Handle{ .remote = "https://example.invalid/?token=secret" }).validFor(.remote));
    try std.testing.expect(!(Evidence{ .artifact = "https://example.invalid/?token=secret" }).valid());
    try std.testing.expect(!(Boundary.Spec{ .kind = .remote, .profile = "-oProxyCommand=evil" }).valid());
    try std.testing.expect(!(Boundary.Spec{ .kind = .remote, .profile = "../evil" }).valid());
    try std.testing.expect((Boundary.Spec{ .kind = .remote, .profile = "reef" }).valid());
}

pub fn isManagedWorktreeBranch(id: []const u8, branch: []const u8) bool {
    const digits = std.mem.cutPrefix(u8, id, "dlg_") orelse return false;
    if (digits.len == 0) return false;
    for (digits) |c| if (!std.ascii.isDigit(c)) return false;
    const name = std.mem.cutPrefix(u8, branch, "simplex/") orelse return false;
    const suffix = std.mem.cutPrefix(u8, name, id) orelse return false;
    if (suffix.len == 0) return true;
    if (suffix.len < 2 or suffix[0] != '-') return false;
    for (suffix[1..]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}
