const std = @import("std");

pub const VERSION = "0.2.0";
pub const MAX_LINE_BYTES: usize = 1024 * 1024;
pub const DEFAULT_READ_DEADLINE_MS: i64 = 2000;

extern "c" fn chmod(path: [*:0]const u8, mode: std.posix.mode_t) c_int;

pub fn getRuntimeDir(allocator: std.mem.Allocator) ![]u8 {
    if (std.posix.getenv("XDG_RUNTIME_DIR")) |dir| {
        if (dir.len > 0) {
            return std.fmt.allocPrint(allocator, "{s}/pocketd", .{dir});
        }
    }
    const uid = std.os.linux.getuid();
    return std.fmt.allocPrint(allocator, "/tmp/pocketd-{d}", .{uid});
}

pub fn getSocketPath(allocator: std.mem.Allocator) ![]u8 {
    const dir = try getRuntimeDir(allocator);
    defer allocator.free(dir);
    return std.fmt.allocPrint(allocator, "{s}/pocketd.sock", .{dir});
}

pub fn getLockPath(allocator: std.mem.Allocator) ![]u8 {
    const dir = try getRuntimeDir(allocator);
    defer allocator.free(dir);
    return std.fmt.allocPrint(allocator, "{s}/pocketd.lock", .{dir});
}

pub fn getStateRevPath(allocator: std.mem.Allocator) ![]u8 {
    const dir = try getRuntimeDir(allocator);
    defer allocator.free(dir);
    return std.fmt.allocPrint(allocator, "{s}/state.rev", .{dir});
}

pub fn getStateDir(allocator: std.mem.Allocator) ![]u8 {
    if (std.posix.getenv("XDG_STATE_HOME")) |state_home| {
        if (state_home.len > 0) {
            return std.fmt.allocPrint(allocator, "{s}/pocketd", .{state_home});
        }
    }
    if (std.posix.getenv("HOME")) |home| {
        if (home.len > 0) {
            return std.fmt.allocPrint(allocator, "{s}/.local/state/pocketd", .{home});
        }
    }
    return getRuntimeDir(allocator);
}

pub fn getLogsDir(allocator: std.mem.Allocator) ![]u8 {
    const dir = try getStateDir(allocator);
    defer allocator.free(dir);
    return std.fmt.allocPrint(allocator, "{s}/logs", .{dir});
}

pub fn getServicesStatePath(allocator: std.mem.Allocator) ![]u8 {
    const dir = try getStateDir(allocator);
    defer allocator.free(dir);
    return std.fmt.allocPrint(allocator, "{s}/services.json", .{dir});
}

/// Ensures an absolute directory path exists (creating intermediate parents if needed)
/// and enforces mode 0700 on the target directory.
pub fn ensureDir0700(allocator: std.mem.Allocator, abs_path: []const u8) !void {
    try makePathAbsolute(abs_path);
    try chmodPath(allocator, abs_path, 0o700);
}

pub fn chmodPath(allocator: std.mem.Allocator, path: []const u8, mode: std.posix.mode_t) !void {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    _ = chmod(path_z.ptr, mode);
}

fn makePathAbsolute(abs_path: []const u8) !void {
    if (abs_path.len == 0 or abs_path[0] != '/') return error.InvalidPath;
    if (std.mem.eql(u8, abs_path, "/")) return;

    var root = try std.fs.openDirAbsolute("/", .{});
    defer root.close();
    const rel = std.mem.trimLeft(u8, abs_path, "/");
    if (rel.len == 0) return;
    try root.makePath(rel);
}

pub const Request = struct {
    cmd: []const u8,
    name: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    argv: ?[]const []const u8 = null,
    env: ?[]const []const u8 = null,
    target: ?[]const u8 = null,
    metrics: ?bool = null,
};

pub const ServiceInfo = struct {
    id: u32,
    name: []const u8,
    custom_name: bool = false,
    cmd: []const u8,
    cwd: []const u8,
    status: []const u8,
    pid: i32,
    exit_code: ?i32 = null,
    started_at: i64,
    stopped_at: ?i64 = null,
    uptime_sec: i64,
    log_path: []const u8,
    cpu_pct: f64,
    ram_mb: f64,
    gpu_pct: u32,
    vram_mb: f64,
    proc_count: u32,
    ports: []const u16 = &[_]u16{},
    last_error: ?[]const u8 = null,
};

pub const ListResponse = struct {
    ok: bool = true,
    version: []const u8 = VERSION,
    gpu_state: []const u8, // "active", "sleeping", "unavailable"
    total_vram_mb: f64 = 0.0,
    running_count: u32,
    crashed_count: u32,
    services: []const ServiceInfo,
};

pub const ActionResponse = struct {
    ok: bool,
    id: ?u32 = null,
    name: ?[]const u8 = null,
    pid: ?i32 = null,
    log_path: ?[]const u8 = null,
    message: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
};

/// Reads one newline-terminated message from a stream (max 1 MB, total deadline 2s).
pub fn readLine(allocator: std.mem.Allocator, stream: std.net.Stream) ![]u8 {
    return readLineWithDeadline(allocator, stream, DEFAULT_READ_DEADLINE_MS);
}

/// Reads one newline-terminated message from a stream enforcing both a 1 MB size limit
/// and a total wall-clock deadline (guards against Slowloris drip attacks).
pub fn readLineWithDeadline(allocator: std.mem.Allocator, stream: std.net.Stream, max_duration_ms: i64) ![]u8 {
    var buf = std.ArrayList(u8).init(allocator);
    errdefer buf.deinit();

    const deadline_ms = std.time.milliTimestamp() + max_duration_ms;
    var chunk: [4096]u8 = undefined;
    while (true) {
        const now_ms = std.time.milliTimestamp();
        const remaining_ms = deadline_ms - now_ms;
        if (remaining_ms <= 0) return error.Timeout;

        var pfd = [_]std.posix.pollfd{.{
            .fd = stream.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const timeout_i32: i32 = @intCast(@min(remaining_ms, std.math.maxInt(i32)));
        const ready = std.posix.poll(&pfd, timeout_i32) catch |err| switch (err) {
            error.Unexpected => continue,
            else => return err,
        };
        if (ready == 0) return error.Timeout;

        const n = try stream.read(&chunk);
        if (n == 0) break;
        if (std.mem.indexOfScalar(u8, chunk[0..n], '\n')) |nl| {
            if (buf.items.len + nl > MAX_LINE_BYTES) return error.MessageTooLarge;
            try buf.appendSlice(chunk[0..nl]);
            break;
        }
        if (buf.items.len + n > MAX_LINE_BYTES) return error.MessageTooLarge;
        try buf.appendSlice(chunk[0..n]);
    }
    return buf.toOwnedSlice();
}

pub fn writeJsonLine(stream: std.net.Stream, allocator: std.mem.Allocator, value: anytype) !void {
    var buf = std.ArrayList(u8).init(allocator);
    defer buf.deinit();
    try std.json.stringify(value, .{}, buf.writer());
    try buf.append('\n');
    try stream.writeAll(buf.items);
}

/// Truncates a UTF-8 slice to at most `max_bytes` without splitting a multi-byte codepoint.
pub fn truncateUtf8(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    // Walk back over UTF-8 continuation bytes (10xxxxxx)
    while (end > 0 and (s[end] & 0xC0) == 0x80) {
        end -= 1;
    }
    return s[0..end];
}

test "truncateUtf8 preserves valid UTF-8 boundaries" {
    try std.testing.expectEqualStrings("hello", truncateUtf8("hello", 10));
    try std.testing.expectEqualStrings("hel", truncateUtf8("hello", 3));
    // "你好世界" = 4 chars * 3 bytes = 12 bytes
    try std.testing.expectEqualStrings("你好", truncateUtf8("你好世界", 6));
    try std.testing.expectEqualStrings("你好", truncateUtf8("你好世界", 7));
    try std.testing.expectEqualStrings("你好", truncateUtf8("你好世界", 8));
    try std.testing.expectEqualStrings("你好世", truncateUtf8("你好世界", 9));
    try std.testing.expectEqualStrings("", truncateUtf8("你好", 1));
    try std.testing.expectEqualStrings("", truncateUtf8("你好", 0));
}

test "Request and ListResponse JSON roundtrip with v0.2 fields" {
    const allocator = std.testing.allocator;
    const ports = [_]u16{ 8000, 8080 };
    const svcs = [_]ServiceInfo{.{
        .id = 1,
        .name = "测试服务",
        .custom_name = true,
        .cmd = "python3 -m http.server",
        .cwd = "/tmp",
        .status = "running",
        .pid = 1234,
        .started_at = 1700000000,
        .uptime_sec = 42,
        .log_path = "/tmp/1.log",
        .cpu_pct = 1.5,
        .ram_mb = 32.0,
        .gpu_pct = 0,
        .vram_mb = 0.0,
        .proc_count = 2,
        .ports = &ports,
        .last_error = null,
    }};
    const resp = ListResponse{
        .ok = true,
        .version = VERSION,
        .gpu_state = "unavailable",
        .total_vram_mb = 8192.0,
        .running_count = 1,
        .crashed_count = 0,
        .services = &svcs,
    };

    var buf = std.ArrayList(u8).init(allocator);
    defer buf.deinit();
    try std.json.stringify(resp, .{}, buf.writer());

    const parsed = try std.json.parseFromSlice(ListResponse, allocator, buf.items, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    try std.testing.expectEqualStrings(VERSION, parsed.value.version);
    try std.testing.expectEqual(@as(f64, 8192.0), parsed.value.total_vram_mb);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.services.len);
    try std.testing.expect(parsed.value.services[0].custom_name);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.services[0].ports.len);
    try std.testing.expectEqual(@as(u16, 8000), parsed.value.services[0].ports[0]);
}

test "writeJsonLine and readLine over unix socketpair" {
    const allocator = std.testing.allocator;
    var fds: [2]std.posix.fd_t = undefined;
    const rc = std.os.linux.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds);
    try std.testing.expectEqual(@as(usize, 0), rc);
    defer std.posix.close(fds[0]);
    defer std.posix.close(fds[1]);

    const s0 = std.net.Stream{ .handle = fds[0] };
    const s1 = std.net.Stream{ .handle = fds[1] };

    try writeJsonLine(s0, allocator, ActionResponse{
        .ok = true,
        .id = 42,
        .name = "api",
        .pid = 1234,
        .message = "started",
    });

    const line = try readLine(allocator, s1);
    defer allocator.free(line);

    const parsed = try std.json.parseFromSlice(ActionResponse, allocator, line, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    try std.testing.expect(parsed.value.ok);
    try std.testing.expectEqual(@as(?u32, 42), parsed.value.id);
    try std.testing.expectEqualStrings("api", parsed.value.name.?);
    try std.testing.expectEqual(@as(?i32, 1234), parsed.value.pid);
}

test "readLine rejects messages exceeding 1MB before allocating past limit" {
    const allocator = std.testing.allocator;
    var fds: [2]std.posix.fd_t = undefined;
    const rc = std.os.linux.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds);
    try std.testing.expectEqual(@as(usize, 0), rc);
    defer std.posix.close(fds[0]);
    defer std.posix.close(fds[1]);

    const writer_thread = try std.Thread.spawn(.{}, struct {
        fn run(fd: std.posix.fd_t) void {
            const s = std.net.Stream{ .handle = fd };
            const block = [_]u8{'a'} ** 4096;
            var sent: usize = 0;
            while (sent <= MAX_LINE_BYTES + 4096) : (sent += block.len) {
                s.writeAll(&block) catch break;
            }
            _ = s.write("\n") catch {};
        }
    }.run, .{fds[0]});
    defer writer_thread.join();

    const s1 = std.net.Stream{ .handle = fds[1] };
    const res = readLine(allocator, s1);
    try std.testing.expectError(error.MessageTooLarge, res);
}

test "ensureDir0700 creates nested path with 0700 permissions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const allocator = std.testing.allocator;
    const base = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(base);

    const target = try std.fmt.allocPrint(allocator, "{s}/nested/pocketd/logs", .{base});
    defer allocator.free(target);

    try ensureDir0700(allocator, target);
    var d = try std.fs.openDirAbsolute(target, .{});
    defer d.close();
    const st = try d.stat();
    try std.testing.expectEqual(@as(std.fs.File.Mode, 0o700), st.mode & 0o777);
}

test "readLineWithDeadline times out against slowloris drip sender" {
    const allocator = std.testing.allocator;
    var fds: [2]std.posix.fd_t = undefined;
    const rc = std.os.linux.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds);
    try std.testing.expectEqual(@as(usize, 0), rc);
    defer std.posix.close(fds[0]);
    defer std.posix.close(fds[1]);

    const writer_thread = try std.Thread.spawn(.{}, struct {
        fn run(fd: std.posix.fd_t) void {
            const s = std.net.Stream{ .handle = fd };
            var i: usize = 0;
            while (i < 10) : (i += 1) {
                _ = s.write("a") catch break;
                std.time.sleep(40 * std.time.ns_per_ms);
            }
        }
    }.run, .{fds[0]});
    defer writer_thread.join();

    const s1 = std.net.Stream{ .handle = fds[1] };
    const res = readLineWithDeadline(allocator, s1, 120);
    try std.testing.expectError(error.Timeout, res);
}
