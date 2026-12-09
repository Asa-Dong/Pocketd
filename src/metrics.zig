const std = @import("std");
const gpu = @import("gpu.zig");

extern "c" fn sysconf(name: c_int) c_long;

const _SC_PAGESIZE: c_int = 30;

var cached_page_size = std.atomic.Value(u64).init(0);

pub fn getPageSize() u64 {
    const cached = cached_page_size.load(.acquire);
    if (cached > 0) return cached;

    const ps = sysconf(_SC_PAGESIZE);
    const val: u64 = if (ps > 0) @intCast(ps) else 4096;
    cached_page_size.store(val, .release);
    return val;
}

pub const ProcEntry = struct {
    pid: i32,
    ppid: i32,
    pgrp: i32,
    cpu_ticks: u64,
    rss_bytes: u64,
};

pub const ProcTable = struct {
    entries: std.ArrayList(ProcEntry),

    pub fn init(allocator: std.mem.Allocator) ProcTable {
        return .{ .entries = std.ArrayList(ProcEntry).init(allocator) };
    }

    pub fn deinit(self: *ProcTable) void {
        self.entries.deinit();
    }
};

pub const TreeMetrics = struct {
    cpu_ticks: u64 = 0,
    ram_bytes: u64 = 0,
    vram_bytes: u64 = 0,
    gpu_pct: u32 = 0,
    proc_count: u32 = 0,
};

/// Scans /proc once to snapshot all running non-zombie processes.
pub fn scanProcTable(allocator: std.mem.Allocator) ProcTable {
    var table = ProcTable.init(allocator);
    var dir = std.fs.openDirAbsolute("/proc", .{ .iterate = true }) catch return table;
    defer dir.close();

    var it = dir.iterate();
    while (it.next() catch null) |entry| {
        if (entry.kind != .directory) continue;
        const pid = std.fmt.parseInt(i32, entry.name, 10) catch continue;
        if (pid <= 0) continue;

        if (readProcStat(pid)) |pe| {
            table.entries.append(pe) catch continue;
        }
    }
    return table;
}

pub fn isPidAliveNonZombie(pid: i32) bool {
    if (pid <= 0) return false;
    return readProcStat(pid) != null;
}

fn readProcStat(pid: i32) ?ProcEntry {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/stat", .{pid}) catch return null;
    const file = std.fs.openFileAbsolute(path, .{}) catch return null;
    defer file.close();

    var buf: [2048]u8 = undefined;
    const n = file.readAll(&buf) catch return null;
    return parseProcStat(pid, buf[0..n]);
}

pub fn parseProcStat(pid: i32, content: []const u8) ?ProcEntry {
    // comm is wrapped in (...) and may itself contain spaces or ')'
    const rparen = std.mem.lastIndexOfScalar(u8, content, ')') orelse return null;
    if (rparen + 2 >= content.len) return null;
    const rest = content[rparen + 2 ..];

    var iter = std.mem.tokenizeScalar(u8, rest, ' ');
    var idx: usize = 0;

    var ppid: i32 = 0;
    var pgrp: i32 = 0;
    var utime: u64 = 0;
    var stime: u64 = 0;
    var cutime: i64 = 0;
    var cstime: i64 = 0;
    var rss_pages: i64 = 0;
    var saw_state = false;

    while (iter.next()) |tok| : (idx += 1) {
        switch (idx) {
            0 => {
                saw_state = true;
                if (tok.len > 0 and tok[0] == 'Z') return null; // Skip zombie processes
            },
            1 => ppid = std.fmt.parseInt(i32, tok, 10) catch 0,
            2 => pgrp = std.fmt.parseInt(i32, tok, 10) catch 0,
            11 => utime = std.fmt.parseInt(u64, tok, 10) catch 0,
            12 => stime = std.fmt.parseInt(u64, tok, 10) catch 0,
            13 => cutime = std.fmt.parseInt(i64, tok, 10) catch 0,
            14 => cstime = std.fmt.parseInt(i64, tok, 10) catch 0,
            21 => {
                rss_pages = std.fmt.parseInt(i64, tok, 10) catch 0;
                break;
            },
            else => {},
        }
    }

    if (!saw_state) return null;

    const child_ticks: u64 =
        (if (cutime > 0) @as(u64, @intCast(cutime)) else 0) +
        (if (cstime > 0) @as(u64, @intCast(cstime)) else 0);
    const rss_bytes: u64 = if (rss_pages > 0) @as(u64, @intCast(rss_pages)) * getPageSize() else 0;
    return ProcEntry{
        .pid = pid,
        .ppid = ppid,
        .pgrp = pgrp,
        .cpu_ticks = utime + stime + child_ticks,
        .rss_bytes = rss_bytes,
    };
}

/// Collects all alive PIDs in root_pid's process tree (root + same process group + recursive descendants)
/// using an O(N) ppid -> children adjacency list BFS.
pub fn collectTreePids(
    allocator: std.mem.Allocator,
    table: *const ProcTable,
    root_pid: i32,
) ![]i32 {
    if (root_pid <= 0) return allocator.alloc(i32, 0);

    var children = std.AutoHashMap(i32, std.ArrayListUnmanaged(i32)).init(allocator);
    defer {
        var it = children.valueIterator();
        while (it.next()) |list| {
            list.deinit(allocator);
        }
        children.deinit();
    }

    var alive = std.AutoHashMap(i32, void).init(allocator);
    defer alive.deinit();

    var visited = std.AutoHashMap(i32, void).init(allocator);
    defer visited.deinit();

    var queue = std.ArrayList(i32).init(allocator);
    defer queue.deinit();

    for (table.entries.items) |pe| {
        try alive.put(pe.pid, {});
        const gop = try children.getOrPut(pe.ppid);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{};
        }
        try gop.value_ptr.append(allocator, pe.pid);

        if (pe.pgrp == root_pid) {
            const vgop = try visited.getOrPut(pe.pid);
            if (!vgop.found_existing) {
                try queue.append(pe.pid);
            }
        }
    }

    // Always seed root_pid so its direct children are discovered even if root_pid already exited
    const rgop = try visited.getOrPut(root_pid);
    if (!rgop.found_existing) {
        try queue.append(root_pid);
    }

    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const cur = queue.items[head];
        if (children.get(cur)) |kids| {
            for (kids.items) |kid| {
                const vgop = try visited.getOrPut(kid);
                if (!vgop.found_existing) {
                    try queue.append(kid);
                }
            }
        }
    }

    var result = std.ArrayList(i32).init(allocator);
    errdefer result.deinit();
    for (queue.items) |pid| {
        if (alive.contains(pid)) {
            try result.append(pid);
        }
    }
    return result.toOwnedSlice();
}

/// Aggregates CPU ticks, RAM, GPU%, and VRAM for a pre-collected PID slice.
pub fn aggregateTreeForPids(
    allocator: std.mem.Allocator,
    table: *const ProcTable,
    gpu_snap: *const gpu.GpuSnapshot,
    pids: []const i32,
) TreeMetrics {
    var result = TreeMetrics{};
    if (pids.len == 0) return result;

    var pid_set = std.AutoHashMap(i32, void).init(allocator);
    defer pid_set.deinit();
    for (pids) |pid| {
        pid_set.put(pid, {}) catch {};
    }

    for (table.entries.items) |pe| {
        if (!pid_set.contains(pe.pid)) continue;
        result.proc_count += 1;
        result.cpu_ticks += pe.cpu_ticks;
        result.ram_bytes += pe.rss_bytes;

        if (pe.pid > 0) {
            if (gpu_snap.by_pid.get(@intCast(pe.pid))) |g| {
                result.vram_bytes += g.vram_bytes;
                result.gpu_pct = @min(100, result.gpu_pct + g.sm_util);
            }
        }
    }

    return result;
}

/// Aggregates CPU ticks, RAM, GPU%, and VRAM for root_pid + all descendants + same process group in O(N).
pub fn aggregateTree(
    allocator: std.mem.Allocator,
    table: *const ProcTable,
    gpu_snap: *const gpu.GpuSnapshot,
    root_pid: i32,
) TreeMetrics {
    const pids = collectTreePids(allocator, table, root_pid) catch return TreeMetrics{};
    defer allocator.free(pids);
    return aggregateTreeForPids(allocator, table, gpu_snap, pids);
}

/// Parses /proc/net/tcp or /proc/net/tcp6 content, recording inode -> listening TCP port
/// for entries in state 0A (TCP_LISTEN).
pub fn parseProcNetTcp(content: []const u8, map: *std.AutoHashMap(u64, u16)) void {
    var lines = std.mem.splitScalar(u8, content, '\n');
    // Skip header line
    _ = lines.next();

    while (lines.next()) |line| {
        var toks = std.mem.tokenizeAny(u8, line, " \t\r");
        _ = toks.next() orelse continue; // 0: sl
        const local_addr = toks.next() orelse continue; // 1: local_address
        _ = toks.next() orelse continue; // 2: rem_address
        const state = toks.next() orelse continue; // 3: st

        if (!std.mem.eql(u8, state, "0A")) continue;

        const colon = std.mem.lastIndexOfScalar(u8, local_addr, ':') orelse continue;
        if (colon + 1 >= local_addr.len) continue;
        const port = std.fmt.parseInt(u16, local_addr[colon + 1 ..], 16) catch continue;
        if (port == 0) continue;

        // Skip fields 4..8: tx_queue:rx_queue, tr:tm->when, retrnsmt, uid, timeout
        var skip: usize = 0;
        var ok = true;
        while (skip < 5) : (skip += 1) {
            if (toks.next() == null) {
                ok = false;
                break;
            }
        }
        if (!ok) continue;

        const inode_tok = toks.next() orelse continue; // 9: inode
        const inode = std.fmt.parseInt(u64, inode_tok, 10) catch continue;
        if (inode == 0) continue;

        map.put(inode, port) catch {};
    }
}

/// Scans /proc/net/tcp and /proc/net/tcp6 once to map listening socket inodes to TCP ports.
pub fn scanListeningSockets(allocator: std.mem.Allocator) std.AutoHashMap(u64, u16) {
    var map = std.AutoHashMap(u64, u16).init(allocator);
    const paths = [_][]const u8{ "/proc/net/tcp", "/proc/net/tcp6" };
    for (paths) |p| {
        const file = std.fs.openFileAbsolute(p, .{}) catch continue;
        defer file.close();
        const data = file.readToEndAlloc(allocator, 4 * 1024 * 1024) catch continue;
        defer allocator.free(data);
        parseProcNetTcp(data, &map);
    }
    return map;
}

/// Inspects /proc/<pid>/fd for each PID in `pids`, matching socket:[inode] against `inode_to_port`.
/// Returns deduplicated, sorted listening TCP ports (capped at `max_ports`).
pub fn collectListeningPorts(
    allocator: std.mem.Allocator,
    pids: []const i32,
    inode_to_port: *const std.AutoHashMap(u64, u16),
    max_ports: usize,
) ![]u16 {
    if (pids.len == 0 or inode_to_port.count() == 0 or max_ports == 0) {
        return allocator.alloc(u16, 0);
    }

    var seen = std.AutoHashMap(u16, void).init(allocator);
    defer seen.deinit();

    var ports = std.ArrayList(u16).init(allocator);
    errdefer ports.deinit();

    for (pids) |pid| {
        if (pid <= 0) continue;
        var dir_path_buf: [64]u8 = undefined;
        const dir_path = std.fmt.bufPrint(&dir_path_buf, "/proc/{d}/fd", .{pid}) catch continue;
        var dir = std.fs.openDirAbsolute(dir_path, .{ .iterate = true }) catch continue;
        defer dir.close();

        var it = dir.iterate();
        while (it.next() catch null) |entry| {
            var link_buf: [128]u8 = undefined;
            const target = dir.readLink(entry.name, &link_buf) catch continue;
            if (!std.mem.startsWith(u8, target, "socket:[") or target[target.len - 1] != ']') continue;
            const inode_str = target["socket:[".len .. target.len - 1];
            const inode = std.fmt.parseInt(u64, inode_str, 10) catch continue;
            if (inode_to_port.get(inode)) |port| {
                const gop = seen.getOrPut(port) catch continue;
                if (!gop.found_existing) {
                    try ports.append(port);
                }
            }
        }
    }

    std.mem.sort(u16, ports.items, {}, std.sort.asc(u16));
    if (ports.items.len > max_ports) {
        ports.shrinkRetainingCapacity(max_ports);
    }
    return ports.toOwnedSlice();
}

test "parseProcStat handles standard comm, parens, cutime/cstime, and skips zombies" {
    // Field layout after ") ":
    // 0:state 1:ppid 2:pgrp 3:session 4:tty 5:tpgid 6:flags 7:minflt 8:cminflt 9:majflt 10:cmajflt
    // 11:utime 12:stime 13:cutime 14:cstime 15:priority 16:nice 17:num_threads 18:itrealvalue
    // 19:starttime 20:vsize 21:rss
    const stat_line = "1234 (my (weird) proc) S 100 100 100 0 -1 4194304 1 0 0 0 250 50 40 10 20 0 1 0 99999 10000000 512 18446744073709551615\n";
    const pe = parseProcStat(1234, stat_line) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i32, 1234), pe.pid);
    try std.testing.expectEqual(@as(i32, 100), pe.ppid);
    try std.testing.expectEqual(@as(i32, 100), pe.pgrp);
    // 250 + 50 + 40 + 10 = 350
    try std.testing.expectEqual(@as(u64, 350), pe.cpu_ticks);
    try std.testing.expectEqual(@as(u64, 512) * getPageSize(), pe.rss_bytes);

    // Zombie process 'Z' must be skipped
    const zombie_line = "5678 (dead) Z 100 100 100 0 -1 4194304 0 0 0 0 10 5 0 0 20 0 1 0 99999 0 0 0\n";
    try std.testing.expect(parseProcStat(5678, zombie_line) == null);
}

test "parseProcStat rejects malformed input" {
    try std.testing.expect(parseProcStat(1, "no closing paren") == null);
    try std.testing.expect(parseProcStat(1, "1 (a)") == null);
}

test "aggregateTree and collectTreePids handle O(N) BFS with GPU metrics" {
    const allocator = std.testing.allocator;
    var table = ProcTable.init(allocator);
    defer table.deinit();

    // Root process 100
    try table.entries.append(.{ .pid = 100, .ppid = 1, .pgrp = 100, .cpu_ticks = 10, .rss_bytes = 1000 });
    // Direct child 101 (same pgrp)
    try table.entries.append(.{ .pid = 101, .ppid = 100, .pgrp = 100, .cpu_ticks = 20, .rss_bytes = 2000 });
    // Grandchild 102 (changed pgrp, still descendant via ppid=101)
    try table.entries.append(.{ .pid = 102, .ppid = 101, .pgrp = 999, .cpu_ticks = 30, .rss_bytes = 3000 });
    // Detached sibling 103 (reparented to PID 1, still in pgrp=100)
    try table.entries.append(.{ .pid = 103, .ppid = 1, .pgrp = 100, .cpu_ticks = 40, .rss_bytes = 4000 });
    // Unrelated process 200
    try table.entries.append(.{ .pid = 200, .ppid = 1, .pgrp = 200, .cpu_ticks = 999, .rss_bytes = 99999 });

    var gpu_snap = gpu.GpuSnapshot.init(allocator, .active);
    defer gpu_snap.deinit();
    try gpu_snap.by_pid.put(101, .{ .vram_bytes = 100 * 1024 * 1024, .sm_util = 45 });
    try gpu_snap.by_pid.put(102, .{ .vram_bytes = 200 * 1024 * 1024, .sm_util = 70 });
    try gpu_snap.by_pid.put(200, .{ .vram_bytes = 500 * 1024 * 1024, .sm_util = 90 });

    const pids = try collectTreePids(allocator, &table, 100);
    defer allocator.free(pids);
    try std.testing.expectEqual(@as(usize, 4), pids.len);

    const tm = aggregateTree(allocator, &table, &gpu_snap, 100);
    try std.testing.expectEqual(@as(u32, 4), tm.proc_count);
    try std.testing.expectEqual(@as(u64, 100), tm.cpu_ticks);
    try std.testing.expectEqual(@as(u64, 10000), tm.ram_bytes);
    try std.testing.expectEqual(@as(u64, 300 * 1024 * 1024), tm.vram_bytes);
    try std.testing.expectEqual(@as(u32, 100), tm.gpu_pct);
}

test "parseProcNetTcp parses IPv4 and IPv6 TCP_LISTEN entries only" {
    const allocator = std.testing.allocator;
    var map = std.AutoHashMap(u64, u16).init(allocator);
    defer map.deinit();

    const tcp4 =
        \\  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
        \\   0: 0100007F:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 123456 1 00000000 100 0 0 10 0
        \\   1: 0100007F:1F90 0100007F:A1B2 01 00000000:00000000 00:00000000 00000000  1000        0 123457 1 00000000 100 0 0 10 0
        \\   2: 00000000:0050 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 0 1 00000000 100 0 0 10 0
    ;
    const tcp6 =
        \\  sl  local_address                         remote_address                        st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
        \\   0: 00000000000000000000000000000000:0BB8 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 654321 1 00000000 100 0 0 10 0
    ;

    parseProcNetTcp(tcp4, &map);
    parseProcNetTcp(tcp6, &map);

    try std.testing.expectEqual(@as(usize, 2), map.count());
    try std.testing.expectEqual(@as(?u16, 8080), map.get(123456));
    try std.testing.expectEqual(@as(?u16, null), map.get(123457)); // state 01 ignored
    try std.testing.expectEqual(@as(?u16, null), map.get(0)); // inode 0 ignored
    try std.testing.expectEqual(@as(?u16, 3000), map.get(654321));
}

test "scanProcTable finds current process" {
    const allocator = std.testing.allocator;
    var table = scanProcTable(allocator);
    defer table.deinit();

    const self_pid = std.os.linux.getpid();
    var found = false;
    for (table.entries.items) |pe| {
        if (pe.pid == self_pid) {
            found = true;
            try std.testing.expect(pe.rss_bytes > 0);
            break;
        }
    }
    try std.testing.expect(found);
}
