// SimplexOS Microkernel — Real Zig 0.17.1 wasm32-freestanding Kernel
// Plan 9 Virtual Namespace + Capability Security + Distributed Process Scheduler + IPC Ring Bus

pub const CAP_READ: u32 = 1 << 0;
pub const CAP_WRITE: u32 = 1 << 1;
pub const CAP_SPAWN: u32 = 1 << 2;
pub const CAP_NET: u32 = 1 << 3;
pub const CAP_UI_MODIFY: u32 = 1 << 4;
pub const CAP_ALL: u32 = CAP_READ | CAP_WRITE | CAP_SPAWN | CAP_NET | CAP_UI_MODIFY;

pub const ENOENT: i32 = -2;
pub const EACCES: i32 = -13;
pub const EEXIST: i32 = -17;
pub const EINVAL: i32 = -22;
pub const ENOSPC: i32 = -28;

pub const KIND_DIR: u8 = 0;
pub const KIND_FILE: u8 = 1;
pub const KIND_SYNTH: u8 = 2;

pub const PROC_RUNNING: u8 = 0;
pub const PROC_PAUSED: u8 = 1;
pub const PROC_TERMINATED: u8 = 2;

pub const SIG_PAUSE: u32 = 1;
pub const SIG_RESUME: u32 = 2;
pub const SIG_KILL: u32 = 9;

// Compute Lanes
pub const LANE_LOCAL_WASM: u32 = 0;
pub const LANE_HOMELAB_REEF: u32 = 1;
pub const LANE_CLOUD_FRONTIER: u32 = 2;
pub const LANE_ADVIN_MIAMI: u32 = 3;
pub const LANE_STUDIO: u32 = 4;

// IPC Event Kinds
pub const IPC_BOOT: u8 = 0;
pub const IPC_VFS: u8 = 1;
pub const IPC_PROC: u8 = 2;
pub const IPC_CAP: u8 = 3;
pub const IPC_EACCES: u8 = 4;
pub const IPC_BENCH: u8 = 5;
pub const IPC_USER: u8 = 6;

const SCRATCH_IN_CAP: u32 = 16 * 1024;
const SCRATCH_OUT_CAP: u32 = 32 * 1024;
const VFS_ARENA_CAP: u32 = 96 * 1024;
const MAX_VFS_NODES: u32 = 128;
const MAX_PROCS: u32 = 64;
const MAX_CAPS: u32 = 64;
const IPC_RING_CAP: u32 = 128;

const VfsNode = struct {
    in_use: bool,
    kind: u8,
    read_only: bool,
    req_read_cap: u32,
    req_write_cap: u32,
    path_len: u32,
    path: [72]u8,
    content_off: u32,
    content_len: u32,
    content_cap: u32,
    mtime_tick: u32,
    owner_pid: u32,
};

const Proc = struct {
    in_use: bool,
    pid: u32,
    ppid: u32,
    state: u8,
    lane: u32,
    caps: u32,
    token_id: u32,
    mem_bytes: u32,
    syscalls: u32,
    cpu_us: u32,
    created_tick: u32,
    name_len: u32,
    name: [40]u8,
    intent_len: u32,
    intent: [72]u8,
};

const CapToken = struct {
    in_use: bool,
    token_id: u32,
    pid: u32,
    caps: u32,
    revoked: bool,
    label_len: u32,
    label: [36]u8,
};

const IpcEvent = struct {
    seq: u32,
    tick: u32,
    kind: u8,
    src_pid: u32,
    errno: i32,
    msg_len: u32,
    msg: [96]u8,
};

var scratch_in: [SCRATCH_IN_CAP]u8 = undefined;
var scratch_out: [SCRATCH_OUT_CAP]u8 = undefined;
var vfs_arena: [VFS_ARENA_CAP]u8 = undefined;
var vfs_nodes: [MAX_VFS_NODES]VfsNode = undefined;
var procs: [MAX_PROCS]Proc = undefined;
var cap_tokens: [MAX_CAPS]CapToken = undefined;
var ipc_ring: [IPC_RING_CAP]IpcEvent = undefined;

var vfs_arena_head: u32 = 0;
var next_pid: u32 = 1;
var next_token_id: u32 = 1;
var ipc_seq: u32 = 0;
var kernel_ticks: u32 = 0;
var total_syscalls: u32 = 0;
var total_eacces: u32 = 0;
var boot_initialized: bool = false;
var shell_token_id: u32 = 1;

fn copyBytes(dst: []u8, src: []const u8) u32 {
    const n: u32 = @intCast(if (dst.len < src.len) dst.len else src.len);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        dst[i] = src[i];
    }
    return n;
}

fn eqBytes(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var i: usize = 0;
    while (i < a.len) : (i += 1) {
        if (a[i] != b[i]) return false;
    }
    return true;
}

fn startsWith(s: []const u8, prefix: []const u8) bool {
    if (s.len < prefix.len) return false;
    var i: usize = 0;
    while (i < prefix.len) : (i += 1) {
        if (s[i] != prefix[i]) return false;
    }
    return true;
}

fn sanitizePath(raw: []const u8, out: []u8) u32 {
    var len: u32 = 0;
    if (raw.len == 0) {
        out[0] = '/';
        return 1;
    }
    var i: usize = 0;
    if (raw[0] != '/') {
        if (out.len > 0) {
            out[0] = '/';
            len = 1;
        }
    }
    while (i < raw.len and len < out.len) : (i += 1) {
        const c = raw[i];
        if (c == '/' and len > 0 and out[len - 1] == '/') continue;
        out[len] = c;
        len += 1;
    }
    if (len > 1 and out[len - 1] == '/') {
        len -= 1;
    }
    return len;
}

fn parseU32(s: []const u8) i32 {
    if (s.len == 0) return -1;
    var val: u32 = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c < '0' or c > '9') return -1;
        val = val * 10 + @as(u32, c - '0');
    }
    return @intCast(val);
}

const OutWriter = struct {
    pos: u32 = 0,

    fn writeStr(self: *OutWriter, s: []const u8) void {
        var i: usize = 0;
        while (i < s.len and self.pos < SCRATCH_OUT_CAP) : (i += 1) {
            scratch_out[self.pos] = s[i];
            self.pos += 1;
        }
    }

    fn writeByte(self: *OutWriter, c: u8) void {
        if (self.pos < SCRATCH_OUT_CAP) {
            scratch_out[self.pos] = c;
            self.pos += 1;
        }
    }

    fn writeU32(self: *OutWriter, v_in: u32) void {
        var buf: [12]u8 = undefined;
        var v = v_in;
        if (v == 0) {
            self.writeByte('0');
            return;
        }
        var n: u32 = 0;
        while (v > 0 and n < 12) : (n += 1) {
            buf[n] = @intCast('0' + (v % 10));
            v /= 10;
        }
        while (n > 0) {
            n -= 1;
            self.writeByte(buf[n]);
        }
    }

    fn writeI32(self: *OutWriter, v: i32) void {
        if (v < 0) {
            self.writeByte('-');
            const abs_v: u32 = @intCast(-v);
            self.writeU32(abs_v);
        } else {
            self.writeU32(@intCast(v));
        }
    }

    fn writeCapsMask(self: *OutWriter, caps: u32) void {
        var first = true;
        if ((caps & CAP_READ) != 0) {
            self.writeStr("CAP_READ");
            first = false;
        }
        if ((caps & CAP_WRITE) != 0) {
            if (!first) self.writeByte('|');
            self.writeStr("CAP_WRITE");
            first = false;
        }
        if ((caps & CAP_SPAWN) != 0) {
            if (!first) self.writeByte('|');
            self.writeStr("CAP_SPAWN");
            first = false;
        }
        if ((caps & CAP_NET) != 0) {
            if (!first) self.writeByte('|');
            self.writeStr("CAP_NET");
            first = false;
        }
        if ((caps & CAP_UI_MODIFY) != 0) {
            if (!first) self.writeByte('|');
            self.writeStr("CAP_UI_MODIFY");
            first = false;
        }
        if (first) self.writeStr("NONE");
    }
};

fn laneName(lane: u32) []const u8 {
    return switch (lane) {
        LANE_LOCAL_WASM => "local-wasm",
        LANE_HOMELAB_REEF => "homelab-reef",
        LANE_CLOUD_FRONTIER => "cloud-frontier",
        LANE_ADVIN_MIAMI => "advin-miami",
        LANE_STUDIO => "studio",
        else => "local-wasm",
    };
}

fn stateName(st: u8) []const u8 {
    return switch (st) {
        PROC_RUNNING => "running",
        PROC_PAUSED => "paused",
        PROC_TERMINATED => "terminated",
        else => "unknown",
    };
}

fn pushIpcInternal(kind: u8, src_pid: u32, errno: i32, msg: []const u8) void {
    ipc_seq += 1;
    const slot = (ipc_seq - 1) % IPC_RING_CAP;
    ipc_ring[slot].seq = ipc_seq;
    ipc_ring[slot].tick = kernel_ticks;
    ipc_ring[slot].kind = kind;
    ipc_ring[slot].src_pid = src_pid;
    ipc_ring[slot].errno = errno;
    ipc_ring[slot].msg_len = copyBytes(ipc_ring[slot].msg[0..], msg);
}

fn pushIpcDenied(src_pid: u32, op: []const u8) void {
    total_eacces += 1;
    var buf: [96]u8 = undefined;
    var n: u32 = copyBytes(buf[0..], "EACCES(-13) denied: ");
    n += copyBytes(buf[n..], op);
    pushIpcInternal(IPC_EACCES, src_pid, EACCES, buf[0..n]);
}

fn findCapToken(token_id: u32) ?*CapToken {
    var i: u32 = 0;
    while (i < MAX_CAPS) : (i += 1) {
        if (cap_tokens[i].in_use and cap_tokens[i].token_id == token_id) {
            return &cap_tokens[i];
        }
    }
    return null;
}

fn mintCapInternal(pid: u32, caps: u32, label: []const u8) i32 {
    var i: u32 = 0;
    while (i < MAX_CAPS) : (i += 1) {
        if (!cap_tokens[i].in_use) {
            const tid = next_token_id;
            next_token_id += 1;
            cap_tokens[i].in_use = true;
            cap_tokens[i].token_id = tid;
            cap_tokens[i].pid = pid;
            cap_tokens[i].caps = caps & CAP_ALL;
            cap_tokens[i].revoked = false;
            cap_tokens[i].label_len = copyBytes(cap_tokens[i].label[0..], label);
            return @intCast(tid);
        }
    }
    return ENOSPC;
}

fn checkCapInternal(token_id: u32, required: u32, op_name: []const u8) i32 {
    const tok = findCapToken(token_id) orelse {
        pushIpcDenied(0, op_name);
        return EACCES;
    };
    if (tok.revoked or (tok.caps & required) != required) {
        pushIpcDenied(tok.pid, op_name);
        return EACCES;
    }
    return 1;
}

fn recordProcSyscall(token_id: u32) void {
    total_syscalls += 1;
    if (findCapToken(token_id)) |tok| {
        var i: u32 = 0;
        while (i < MAX_PROCS) : (i += 1) {
            if (procs[i].in_use and procs[i].pid == tok.pid) {
                procs[i].syscalls += 1;
                procs[i].cpu_us += 12;
                return;
            }
        }
    }
}

fn findVfsNode(path: []const u8) ?*VfsNode {
    var i: u32 = 0;
    while (i < MAX_VFS_NODES) : (i += 1) {
        if (vfs_nodes[i].in_use and eqBytes(vfs_nodes[i].path[0..vfs_nodes[i].path_len], path)) {
            return &vfs_nodes[i];
        }
    }
    return null;
}

fn allocArena(size: u32) i32 {
    const cap = if (size < 128) 128 else size;
    if (vfs_arena_head + cap > VFS_ARENA_CAP) return ENOSPC;
    const off = vfs_arena_head;
    vfs_arena_head += cap;
    return @intCast(off);
}

fn createVfsNodeInternal(path: []const u8, kind: u8, read_only: bool, req_r: u32, req_w: u32, content: []const u8, owner_pid: u32) i32 {
    if (findVfsNode(path)) |existing| {
        if (kind == KIND_DIR) return 0;
        if (content.len > existing.content_cap) {
            const new_off = allocArena(@intCast(content.len + 128));
            if (new_off < 0) return new_off;
            existing.content_off = @intCast(new_off);
            existing.content_cap = @intCast(content.len + 128);
        }
        existing.content_len = copyBytes(vfs_arena[existing.content_off .. existing.content_off + existing.content_cap], content);
        existing.mtime_tick = kernel_ticks;
        return @intCast(existing.content_len);
    }

    var i: u32 = 0;
    while (i < MAX_VFS_NODES) : (i += 1) {
        if (!vfs_nodes[i].in_use) {
            vfs_nodes[i].in_use = true;
            vfs_nodes[i].kind = kind;
            vfs_nodes[i].read_only = read_only;
            vfs_nodes[i].req_read_cap = req_r;
            vfs_nodes[i].req_write_cap = req_w;
            vfs_nodes[i].path_len = copyBytes(vfs_nodes[i].path[0..], path);
            vfs_nodes[i].mtime_tick = kernel_ticks;
            vfs_nodes[i].owner_pid = owner_pid;
            if (kind == KIND_FILE) {
                const cap_needed: u32 = @intCast(if (content.len < 256) 256 else content.len + 128);
                const off = allocArena(cap_needed);
                if (off < 0) {
                    vfs_nodes[i].in_use = false;
                    return off;
                }
                vfs_nodes[i].content_off = @intCast(off);
                vfs_nodes[i].content_cap = cap_needed;
                vfs_nodes[i].content_len = copyBytes(vfs_arena[vfs_nodes[i].content_off .. vfs_nodes[i].content_off + cap_needed], content);
            } else {
                vfs_nodes[i].content_off = 0;
                vfs_nodes[i].content_len = 0;
                vfs_nodes[i].content_cap = 0;
            }
            return @intCast(vfs_nodes[i].content_len);
        }
    }
    return ENOSPC;
}

fn appendVfsInternal(path: []const u8, line: []const u8) void {
    const node = findVfsNode(path) orelse return;
    if (node.kind != KIND_FILE) return;
    const needed = node.content_len + @as(u32, @intCast(line.len));
    if (needed > node.content_cap) {
        const new_cap = needed + 512;
        const new_off = allocArena(new_cap);
        if (new_off < 0) return;
        const uoff: u32 = @intCast(new_off);
        _ = copyBytes(vfs_arena[uoff .. uoff + new_cap], vfs_arena[node.content_off .. node.content_off + node.content_len]);
        node.content_off = uoff;
        node.content_cap = new_cap;
    }
    const start = node.content_off + node.content_len;
    const written = copyBytes(vfs_arena[start .. node.content_off + node.content_cap], line);
    node.content_len += written;
    node.mtime_tick = kernel_ticks;
}

fn isDirectChild(dir: []const u8, child: []const u8) bool {
    if (eqBytes(dir, child)) return false;
    if (dir.len == 1 and dir[0] == '/') {
        if (child.len <= 1 or child[0] != '/') return false;
        var i: usize = 1;
        while (i < child.len) : (i += 1) {
            if (child[i] == '/') return false;
        }
        return true;
    }
    if (!startsWith(child, dir)) return false;
    if (child.len <= dir.len + 1 or child[dir.len] != '/') return false;
    var i: usize = dir.len + 1;
    while (i < child.len) : (i += 1) {
        if (child[i] == '/') return false;
    }
    return true;
}

fn baseName(path: []const u8) []const u8 {
    if (path.len <= 1) return "/";
    var i: usize = path.len;
    while (i > 0) {
        i -= 1;
        if (path[i] == '/') return path[i + 1 ..];
    }
    return path;
}

fn findProc(pid: u32) ?*Proc {
    var i: u32 = 0;
    while (i < MAX_PROCS) : (i += 1) {
        if (procs[i].in_use and procs[i].pid == pid) return &procs[i];
    }
    return null;
}

fn spawnProcInternal(ppid: u32, lane: u32, caps: u32, name: []const u8, intent: []const u8) i32 {
    var i: u32 = 0;
    while (i < MAX_PROCS) : (i += 1) {
        if (!procs[i].in_use) {
            const pid = next_pid;
            next_pid += 1;
            const tid = mintCapInternal(pid, caps, name);
            if (tid < 0) return tid;

            procs[i].in_use = true;
            procs[i].pid = pid;
            procs[i].ppid = ppid;
            procs[i].state = PROC_RUNNING;
            procs[i].lane = if (lane <= LANE_STUDIO) lane else LANE_LOCAL_WASM;
            procs[i].caps = caps & CAP_ALL;
            procs[i].token_id = @intCast(tid);
            procs[i].mem_bytes = 24 * 1024 + (pid * 4096);
            procs[i].syscalls = 1;
            procs[i].cpu_us = 180 + (pid * 37);
            procs[i].created_tick = kernel_ticks;
            procs[i].name_len = copyBytes(procs[i].name[0..], name);
            procs[i].intent_len = copyBytes(procs[i].intent[0..], intent);

            if (boot_initialized) {
                var log_line: [160]u8 = undefined;
                var n: u32 = 0;
                n += copyBytes(log_line[n..], "[pid ");
                var tmp_w = OutWriter{ .pos = 0 };
                tmp_w.writeU32(pid);
                n += copyBytes(log_line[n..], scratch_out[0..tmp_w.pos]);
                n += copyBytes(log_line[n..], "] ");
                n += copyBytes(log_line[n..], name);
                n += copyBytes(log_line[n..], " @ ");
                n += copyBytes(log_line[n..], laneName(procs[i].lane));
                n += copyBytes(log_line[n..], " :: ");
                n += copyBytes(log_line[n..], intent);
                n += copyBytes(log_line[n..], "\n");
                appendVfsInternal("/intent/active.log", log_line[0..n]);

                var msg_buf: [96]u8 = undefined;
                var mn: u32 = copyBytes(msg_buf[0..], "spawn ");
                mn += copyBytes(msg_buf[mn..], name);
                mn += copyBytes(msg_buf[mn..], " -> ");
                mn += copyBytes(msg_buf[mn..], laneName(procs[i].lane));
                pushIpcInternal(IPC_PROC, pid, 0, msg_buf[0..mn]);
            }
            return @intCast(pid);
        }
    }
    return ENOSPC;
}

fn renderSysCaps(w: *OutWriter) void {
    w.writeStr("# SimplexOS Capability Token Table (/sys/caps)\n");
    w.writeStr("# TOKEN  PID  STATUS   LABEL               CAPABILITIES\n");
    var i: u32 = 0;
    while (i < MAX_CAPS) : (i += 1) {
        if (!cap_tokens[i].in_use) continue;
        const t = &cap_tokens[i];
        w.writeStr("tok#");
        w.writeU32(t.token_id);
        w.writeStr("  pid=");
        w.writeU32(t.pid);
        w.writeStr(if (t.revoked) "  REVOKED  " else "  ACTIVE   ");
        w.writeStr(t.label[0..t.label_len]);
        w.writeStr("  [");
        w.writeCapsMask(t.caps);
        w.writeStr("]\n");
    }
}

fn renderSysKernel(w: *OutWriter) void {
    var active_procs: u32 = 0;
    var i: u32 = 0;
    while (i < MAX_PROCS) : (i += 1) {
        if (procs[i].in_use and procs[i].state != PROC_TERMINATED) active_procs += 1;
    }
    var active_nodes: u32 = 0;
    i = 0;
    while (i < MAX_VFS_NODES) : (i += 1) {
        if (vfs_nodes[i].in_use) active_nodes += 1;
    }
    w.writeStr("kernel=SimplexOS-0.1.0\n");
    w.writeStr("arch=wasm32-freestanding\n");
    w.writeStr("compiler=zig-0.17.1\n");
    w.writeStr("ticks=");
    w.writeU32(kernel_ticks);
    w.writeStr("\nsyscalls=");
    w.writeU32(total_syscalls);
    w.writeStr("\neacces_denials=");
    w.writeU32(total_eacces);
    w.writeStr("\nactive_procs=");
    w.writeU32(active_procs);
    w.writeStr("\nvfs_nodes=");
    w.writeU32(active_nodes);
    w.writeStr("\nvfs_arena_used=");
    w.writeU32(vfs_arena_head);
    w.writeStr("\nvfs_arena_cap=");
    w.writeU32(VFS_ARENA_CAP);
    w.writeStr("\nipc_seq=");
    w.writeU32(ipc_seq);
    w.writeByte('\n');
}

fn renderProcFile(w: *OutWriter, pid: u32) i32 {
    const p = findProc(pid) orelse return ENOENT;
    w.writeStr("pid=");
    w.writeU32(p.pid);
    w.writeStr("\nppid=");
    w.writeU32(p.ppid);
    w.writeStr("\nname=");
    w.writeStr(p.name[0..p.name_len]);
    w.writeStr("\nstate=");
    w.writeStr(stateName(p.state));
    w.writeStr("\nlane=");
    w.writeStr(laneName(p.lane));
    w.writeStr("\ntoken_id=");
    w.writeU32(p.token_id);
    w.writeStr("\ncaps=");
    w.writeCapsMask(p.caps);
    w.writeStr("\nmem_bytes=");
    w.writeU32(p.mem_bytes);
    w.writeStr("\nsyscalls=");
    w.writeU32(p.syscalls);
    w.writeStr("\ncpu_us=");
    w.writeU32(p.cpu_us);
    w.writeStr("\nintent=");
    w.writeStr(p.intent[0..p.intent_len]);
    w.writeByte('\n');
    return @intCast(w.pos);
}

// =========================================================================
// EXPORTED WASM MICROKERNEL SYSCALL ABI
// =========================================================================

export fn get_scratch_in_ptr() usize {
    return @intFromPtr(&scratch_in);
}

export fn get_scratch_in_cap() u32 {
    return SCRATCH_IN_CAP;
}

export fn get_scratch_out_ptr() usize {
    return @intFromPtr(&scratch_out);
}

export fn get_scratch_out_cap() u32 {
    return SCRATCH_OUT_CAP;
}

export fn get_heap_used() u32 {
    var active_procs: u32 = 0;
    var i: u32 = 0;
    while (i < MAX_PROCS) : (i += 1) {
        if (procs[i].in_use) active_procs += 1;
    }
    var active_nodes: u32 = 0;
    i = 0;
    while (i < MAX_VFS_NODES) : (i += 1) {
        if (vfs_nodes[i].in_use) active_nodes += 1;
    }
    return vfs_arena_head + (active_nodes * @sizeOf(VfsNode)) + (active_procs * @sizeOf(Proc)) + (IPC_RING_CAP * 112);
}

export fn get_total_syscalls() u32 {
    return total_syscalls;
}

export fn get_eacces_count() u32 {
    return total_eacces;
}

export fn get_tick() u32 {
    return kernel_ticks;
}

export fn get_shell_token_id() u32 {
    return shell_token_id;
}

export fn kernel_tick(dt_ms: u32) u32 {
    kernel_ticks += if (dt_ms == 0) 1 else dt_ms;
    var i: u32 = 0;
    while (i < MAX_PROCS) : (i += 1) {
        if (procs[i].in_use and procs[i].state == PROC_RUNNING) {
            procs[i].cpu_us += (dt_ms % 19) + 3;
        }
    }
    return kernel_ticks;
}

export fn kernel_init() i32 {
    var i: u32 = 0;
    while (i < MAX_VFS_NODES) : (i += 1) vfs_nodes[i].in_use = false;
    i = 0;
    while (i < MAX_PROCS) : (i += 1) procs[i].in_use = false;
    i = 0;
    while (i < MAX_CAPS) : (i += 1) cap_tokens[i].in_use = false;
    i = 0;
    while (i < IPC_RING_CAP) : (i += 1) ipc_ring[i].seq = 0;

    vfs_arena_head = 0;
    next_pid = 1;
    next_token_id = 1;
    ipc_seq = 0;
    kernel_ticks = 1;
    total_syscalls = 0;
    total_eacces = 0;
    boot_initialized = false;

    _ = spawnProcInternal(0, LANE_LOCAL_WASM, CAP_ALL, "init", "microkernel boot & capability supervisor");
    shell_token_id = 1;
    _ = spawnProcInternal(1, LANE_LOCAL_WASM, CAP_READ | CAP_WRITE | CAP_UI_MODIFY, "compositor", "adaptive spatial window compositor");
    _ = spawnProcInternal(1, LANE_ADVIN_MIAMI, CAP_READ | CAP_NET, "vfs-bridge", "gateway & /api/artifacts namespace bridge");
    _ = spawnProcInternal(1, LANE_HOMELAB_REEF, CAP_READ | CAP_NET, "reef-infer", "homelab gpu compute lane daemon");
    _ = spawnProcInternal(1, LANE_CLOUD_FRONTIER, CAP_READ | CAP_NET | CAP_SPAWN, "frontier-router", "burst frontier reasoning & synthesis");

    _ = createVfsNodeInternal("/", KIND_DIR, true, CAP_READ, CAP_WRITE, "", 1);
    _ = createVfsNodeInternal("/sys", KIND_DIR, true, CAP_READ, CAP_WRITE, "", 1);
    _ = createVfsNodeInternal("/proc", KIND_DIR, true, CAP_READ, CAP_WRITE, "", 1);
    _ = createVfsNodeInternal("/fs", KIND_DIR, false, CAP_READ, CAP_WRITE, "", 1);
    _ = createVfsNodeInternal("/intent", KIND_DIR, false, CAP_READ, CAP_WRITE, "", 1);
    _ = createVfsNodeInternal("/apps", KIND_DIR, false, CAP_READ, CAP_WRITE, "", 1);
    _ = createVfsNodeInternal("/artifacts", KIND_DIR, true, CAP_READ, CAP_WRITE, "", 3);

    _ = createVfsNodeInternal("/sys/version", KIND_FILE, true, CAP_READ, CAP_WRITE, "SimplexOS Microkernel 0.1.0\nzig 0.17.1 (wasm32-freestanding, ReleaseSmall)\nPlan 9 capability-secured namespace + spatial compositor\n", 1);
    _ = createVfsNodeInternal("/sys/estate", KIND_FILE, true, CAP_READ, CAP_WRITE, "local-wasm     | browser sandbox   | active  | 0.04ms RTT\nadvin-miami    | edge gateway      | online  | 14ms RTT\nreef           | homelab gpu node  | online  | 22ms RTT\nstudio         | apple silicon     | standby | 28ms RTT\ncloud-frontier | frontier burst    | ready   | 95ms RTT\n", 1);
    _ = createVfsNodeInternal("/sys/caps", KIND_SYNTH, true, CAP_READ, CAP_WRITE, "", 1);
    _ = createVfsNodeInternal("/sys/kernel", KIND_SYNTH, true, CAP_READ, CAP_WRITE, "", 1);

    _ = createVfsNodeInternal("/fs/readme.txt", KIND_FILE, false, CAP_READ, CAP_WRITE, "Welcome to SimplexOS (Boot-from-URL Microkernel Prototype).\n\nEverything is a capability-checked file:\n  /sys       Kernel telemetry, compute estate, capability table\n  /proc      Live distributed processes across local-wasm & homelab\n  /fs        Writable local-first workspace persisted to browser storage\n  /intent    Synthesized ephemeral app intents & audit trail\n  /apps      Ephemeral micro-app templates\n  /artifacts Live Simplex artifacts mounted from /api/artifacts\n\nTry in shell: ls /proc | cat /sys/caps | revoke write | write /fs/test.txt hi | grant write | bench\n", 1);
    _ = createVfsNodeInternal("/fs/notes.md", KIND_FILE, false, CAP_READ, CAP_WRITE, "# SimplexOS Scratch Notes\n\n- Microkernel compiled with Zig 0.17.1 to wasm32-freestanding.\n- Every VFS & process syscall enforces capability masks (EACCES = -13).\n- Edit this note and reload the page to verify local-first persistence.\n", 1);

    _ = createVfsNodeInternal("/intent/active.log", KIND_FILE, false, CAP_READ, CAP_WRITE, "[boot] SimplexOS microkernel initialized on local-wasm\n", 1);
    _ = createVfsNodeInternal("/apps/registry", KIND_FILE, false, CAP_READ, CAP_WRITE, "compute-telemetry     | Real-time WASM + estate compute monitor\nartifact-diff         | Live artifact reader & diff workbench\ncapability-inspector  | Interactive capability token & EACCES lab\nscratchpad            | Local-first VFS markdown pad\ncustom-synth          | On-the-fly intent micro-app synthesizer\n", 1);

    boot_initialized = true;
    pushIpcInternal(IPC_BOOT, 1, 0, "SimplexOS kernel.wasm booted (Plan 9 VFS + Caps + Scheduler)");
    return 0;
}

export fn kernel_reset() i32 {
    return kernel_init();
}

export fn cap_mint(pid: u32, caps: u32, label_len: u32) i32 {
    total_syscalls += 1;
    const len = if (label_len > 36) 36 else label_len;
    const tid = mintCapInternal(pid, caps, scratch_in[0..len]);
    if (tid >= 0) {
        pushIpcInternal(IPC_CAP, pid, 0, "minted scoped capability token");
    }
    return tid;
}

export fn cap_get(token_id: u32) i32 {
    total_syscalls += 1;
    const tok = findCapToken(token_id) orelse return ENOENT;
    if (tok.revoked) return 0;
    return @intCast(tok.caps);
}

export fn cap_grant(token_id: u32, mask: u32) i32 {
    total_syscalls += 1;
    const tok = findCapToken(token_id) orelse return ENOENT;
    tok.revoked = false;
    tok.caps = (tok.caps | (mask & CAP_ALL)) & CAP_ALL;
    if (findProc(tok.pid)) |p| {
        p.caps = tok.caps;
    }
    pushIpcInternal(IPC_CAP, tok.pid, 0, "capability mask granted");
    return @intCast(tok.caps);
}

export fn cap_revoke(token_id: u32, mask: u32) i32 {
    total_syscalls += 1;
    const tok = findCapToken(token_id) orelse return ENOENT;
    tok.caps = tok.caps & (~(mask & CAP_ALL));
    if (findProc(tok.pid)) |p| {
        p.caps = tok.caps;
    }
    pushIpcInternal(IPC_CAP, tok.pid, 0, "capability mask revoked");
    return @intCast(tok.caps);
}

export fn cap_check(token_id: u32, required: u32) i32 {
    total_syscalls += 1;
    return checkCapInternal(token_id, required, "cap_check");
}

export fn cap_list() i32 {
    total_syscalls += 1;
    var w = OutWriter{ .pos = 0 };
    var i: u32 = 0;
    while (i < MAX_CAPS) : (i += 1) {
        if (!cap_tokens[i].in_use) continue;
        const t = &cap_tokens[i];
        w.writeU32(t.token_id);
        w.writeByte('\t');
        w.writeU32(t.pid);
        w.writeByte('\t');
        w.writeU32(t.caps);
        w.writeByte('\t');
        w.writeByte(if (t.revoked) '1' else '0');
        w.writeByte('\t');
        w.writeStr(t.label[0..t.label_len]);
        w.writeByte('\n');
    }
    return @intCast(w.pos);
}

export fn vfs_list(token_id: u32, path_len: u32) i32 {
    recordProcSyscall(token_id);
    if (checkCapInternal(token_id, CAP_READ, "vfs_list") < 0) return EACCES;

    const raw_len = if (path_len > 72) 72 else path_len;
    var pbuf: [72]u8 = undefined;
    const plen = sanitizePath(scratch_in[0..raw_len], pbuf[0..]);
    const dir = pbuf[0..plen];

    const dir_node = findVfsNode(dir) orelse return ENOENT;
    if (dir_node.kind != KIND_DIR) return EINVAL;

    var w = OutWriter{ .pos = 0 };
    if (eqBytes(dir, "/proc")) {
        var i: u32 = 0;
        while (i < MAX_PROCS) : (i += 1) {
            if (!procs[i].in_use or procs[i].state == PROC_TERMINATED) continue;
            w.writeStr("synth\t");
            w.writeU32(procs[i].pid);
            w.writeStr("\t/proc/");
            w.writeU32(procs[i].pid);
            w.writeByte('\t');
            w.writeU32(procs[i].mem_bytes);
            w.writeByte('\t');
            w.writeU32(procs[i].caps);
            w.writeByte('\t');
            w.writeStr(procs[i].name[0..procs[i].name_len]);
            w.writeByte('\n');
        }
        return @intCast(w.pos);
    }

    var i: u32 = 0;
    while (i < MAX_VFS_NODES) : (i += 1) {
        if (!vfs_nodes[i].in_use) continue;
        const n = &vfs_nodes[i];
        const np = n.path[0..n.path_len];
        if (!isDirectChild(dir, np)) continue;
        if (n.kind == KIND_DIR) {
            w.writeStr("dir\t");
        } else if (n.kind == KIND_SYNTH) {
            w.writeStr("synth\t");
        } else {
            w.writeStr("file\t");
        }
        w.writeStr(baseName(np));
        w.writeByte('\t');
        w.writeStr(np);
        w.writeByte('\t');
        w.writeU32(n.content_len);
        w.writeByte('\t');
        w.writeU32(n.req_read_cap | (if (n.read_only) @as(u32, 0) else n.req_write_cap));
        w.writeByte('\t');
        w.writeStr(if (n.read_only) "ro" else "rw");
        w.writeByte('\n');
    }
    return @intCast(w.pos);
}

export fn vfs_read(token_id: u32, path_len: u32) i32 {
    recordProcSyscall(token_id);
    if (checkCapInternal(token_id, CAP_READ, "vfs_read") < 0) return EACCES;

    const raw_len = if (path_len > 72) 72 else path_len;
    var pbuf: [72]u8 = undefined;
    const plen = sanitizePath(scratch_in[0..raw_len], pbuf[0..]);
    const path = pbuf[0..plen];

    var w = OutWriter{ .pos = 0 };
    if (eqBytes(path, "/sys/caps")) {
        renderSysCaps(&w);
        return @intCast(w.pos);
    }
    if (eqBytes(path, "/sys/kernel")) {
        renderSysKernel(&w);
        return @intCast(w.pos);
    }
    if (startsWith(path, "/proc/")) {
        const pid_i = parseU32(path[6..]);
        if (pid_i <= 0) return ENOENT;
        return renderProcFile(&w, @intCast(pid_i));
    }

    const node = findVfsNode(path) orelse return ENOENT;
    if (node.kind == KIND_DIR) return EINVAL;
    if (checkCapInternal(token_id, node.req_read_cap, "vfs_read:node") < 0) return EACCES;

    const slice = vfs_arena[node.content_off .. node.content_off + node.content_len];
    w.writeStr(slice);
    return @intCast(w.pos);
}

export fn vfs_write(token_id: u32, path_len: u32, data_off: u32, data_len: u32) i32 {
    recordProcSyscall(token_id);
    if (checkCapInternal(token_id, CAP_WRITE, "vfs_write") < 0) return EACCES;

    if (path_len == 0 or path_len > 72) return EINVAL;
    if (data_off + data_len > SCRATCH_IN_CAP) return EINVAL;

    var pbuf: [72]u8 = undefined;
    const plen = sanitizePath(scratch_in[0..path_len], pbuf[0..]);
    const path = pbuf[0..plen];

    if (startsWith(path, "/sys") or startsWith(path, "/proc") or startsWith(path, "/artifacts")) {
        pushIpcDenied(1, "vfs_write:readonly_ns");
        return EACCES;
    }

    if (findVfsNode(path)) |existing| {
        if (existing.read_only or existing.kind != KIND_FILE) {
            pushIpcDenied(1, "vfs_write:readonly_node");
            return EACCES;
        }
    }

    const data = scratch_in[data_off .. data_off + data_len];
    const tok_pid: u32 = if (findCapToken(token_id)) |t| t.pid else 1;
    const res = createVfsNodeInternal(path, KIND_FILE, false, CAP_READ, CAP_WRITE, data, tok_pid);
    if (res >= 0) {
        var msg_buf: [96]u8 = undefined;
        var mn: u32 = copyBytes(msg_buf[0..], "vfs_write ");
        mn += copyBytes(msg_buf[mn..], path);
        pushIpcInternal(IPC_VFS, tok_pid, 0, msg_buf[0..mn]);
    }
    return res;
}

export fn proc_spawn(token_id: u32, lane: u32, caps: u32, name_len: u32, intent_off: u32, intent_len: u32) i32 {
    recordProcSyscall(token_id);
    if (checkCapInternal(token_id, CAP_SPAWN, "proc_spawn") < 0) return EACCES;

    if (name_len == 0 or name_len > 40) return EINVAL;
    if (intent_off + intent_len > SCRATCH_IN_CAP) return EINVAL;
    const ilen = if (intent_len > 72) 72 else intent_len;

    const tok = findCapToken(token_id) orelse return EACCES;
    const granted_caps = if (caps == 0) (CAP_READ | CAP_UI_MODIFY) else (caps & CAP_ALL);

    var nbuf: [40]u8 = undefined;
    var ibuf: [72]u8 = undefined;
    const nl = copyBytes(nbuf[0..], scratch_in[0..name_len]);
    const il = copyBytes(ibuf[0..], scratch_in[intent_off .. intent_off + ilen]);

    return spawnProcInternal(tok.pid, lane, granted_caps, nbuf[0..nl], ibuf[0..il]);
}

export fn proc_list(token_id: u32) i32 {
    recordProcSyscall(token_id);
    if (checkCapInternal(token_id, CAP_READ, "proc_list") < 0) return EACCES;

    var w = OutWriter{ .pos = 0 };
    var i: u32 = 0;
    while (i < MAX_PROCS) : (i += 1) {
        if (!procs[i].in_use) continue;
        const p = &procs[i];
        w.writeU32(p.pid);
        w.writeByte('\t');
        w.writeStr(stateName(p.state));
        w.writeByte('\t');
        w.writeStr(laneName(p.lane));
        w.writeByte('\t');
        w.writeU32(p.caps);
        w.writeByte('\t');
        w.writeU32(p.mem_bytes);
        w.writeByte('\t');
        w.writeU32(p.syscalls);
        w.writeByte('\t');
        w.writeU32(p.cpu_us);
        w.writeByte('\t');
        w.writeU32(p.token_id);
        w.writeByte('\t');
        w.writeStr(p.name[0..p.name_len]);
        w.writeByte('\t');
        w.writeStr(p.intent[0..p.intent_len]);
        w.writeByte('\n');
    }
    return @intCast(w.pos);
}

export fn proc_signal(token_id: u32, pid: u32, sig: u32) i32 {
    recordProcSyscall(token_id);
    if (checkCapInternal(token_id, CAP_SPAWN, "proc_signal") < 0) return EACCES;

    const p = findProc(pid) orelse return ENOENT;
    if (pid == 1 and sig == SIG_KILL) {
        pushIpcDenied(1, "proc_signal:kill_init");
        return EACCES;
    }

    if (sig == SIG_PAUSE) {
        if (p.state == PROC_TERMINATED) return EINVAL;
        p.state = PROC_PAUSED;
        pushIpcInternal(IPC_PROC, pid, 0, "SIGSTOP paused process");
        return 0;
    } else if (sig == SIG_RESUME) {
        if (p.state == PROC_TERMINATED) return EINVAL;
        p.state = PROC_RUNNING;
        pushIpcInternal(IPC_PROC, pid, 0, "SIGCONT resumed process");
        return 0;
    } else if (sig == SIG_KILL) {
        p.state = PROC_TERMINATED;
        if (findCapToken(p.token_id)) |tok| {
            tok.revoked = true;
        }
        pushIpcInternal(IPC_PROC, pid, 0, "SIGKILL terminated process & revoked token");
        return 0;
    }
    return EINVAL;
}

export fn proc_route(token_id: u32, pid: u32, lane: u32) i32 {
    recordProcSyscall(token_id);
    if (lane > LANE_STUDIO) return EINVAL;
    const req = if (lane == LANE_LOCAL_WASM) CAP_WRITE else CAP_NET;
    if (checkCapInternal(token_id, req, "proc_route") < 0) return EACCES;

    const p = findProc(pid) orelse return ENOENT;
    if (p.state == PROC_TERMINATED) return EINVAL;
    p.lane = lane;

    var msg_buf: [96]u8 = undefined;
    var mn: u32 = copyBytes(msg_buf[0..], "routed ");
    mn += copyBytes(msg_buf[mn..], p.name[0..p.name_len]);
    mn += copyBytes(msg_buf[mn..], " -> ");
    mn += copyBytes(msg_buf[mn..], laneName(lane));
    pushIpcInternal(IPC_PROC, pid, 0, msg_buf[0..mn]);
    return 0;
}

export fn ipc_push(token_id: u32, kind: u32, msg_len: u32) i32 {
    recordProcSyscall(token_id);
    if (checkCapInternal(token_id, CAP_WRITE, "ipc_push") < 0) return EACCES;
    const tok = findCapToken(token_id) orelse return EACCES;
    const len = if (msg_len > 96) 96 else msg_len;
    pushIpcInternal(@intCast(kind & 0xFF), tok.pid, 0, scratch_in[0..len]);
    return @intCast(ipc_seq);
}

export fn ipc_poll(since_seq: u32) i32 {
    var w = OutWriter{ .pos = 0 };
    if (ipc_seq <= since_seq) return 0;

    const earliest = if (ipc_seq > IPC_RING_CAP) ipc_seq - IPC_RING_CAP + 1 else 1;
    var s: u32 = if (since_seq + 1 > earliest) since_seq + 1 else earliest;
    while (s <= ipc_seq) : (s += 1) {
        const slot = (s - 1) % IPC_RING_CAP;
        const ev = &ipc_ring[slot];
        if (ev.seq != s) continue;
        w.writeU32(ev.seq);
        w.writeByte('\t');
        w.writeU32(ev.tick);
        w.writeByte('\t');
        w.writeU32(ev.kind);
        w.writeByte('\t');
        w.writeU32(ev.src_pid);
        w.writeByte('\t');
        w.writeI32(ev.errno);
        w.writeByte('\t');
        w.writeStr(ev.msg[0..ev.msg_len]);
        w.writeByte('\n');
    }
    return @intCast(w.pos);
}

export fn bench_syscalls(token_id: u32, iterations: u32) i32 {
    if (checkCapInternal(token_id, CAP_READ, "bench_syscalls") < 0) return EACCES;
    const tok = findCapToken(token_id) orelse return EACCES;
    const target_path = "/sys/version";

    var acc: u32 = 0;
    var i: u32 = 0;
    while (i < iterations) : (i += 1) {
        if (tok.revoked or (tok.caps & CAP_READ) == 0) return EACCES;
        const node = findVfsNode(target_path) orelse return ENOENT;
        const idx = i % (if (node.content_len > 0) node.content_len else 1);
        acc = (acc +% @as(u32, vfs_arena[node.content_off + idx]) +% (i & 7)) & 0x3FFFFFFF;
    }
    total_syscalls += iterations;
    if (findProc(tok.pid)) |p| {
        p.syscalls += iterations;
        p.cpu_us += (iterations / 100);
    }
    pushIpcInternal(IPC_BENCH, tok.pid, 0, "bench_syscalls completed (cap+vfs path)");
    return @intCast(acc);
}
