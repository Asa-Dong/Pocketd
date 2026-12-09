const std = @import("std");
const protocol = @import("protocol.zig");
const daemon = @import("daemon.zig");

extern "c" fn setsid() std.c.pid_t;
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

pub fn run(allocator: std.mem.Allocator) !void {
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    if (args.len < 2) {
        printUsage();
        return;
    }

    const first = args[1];

    // Handle `pk -- <cmd...>` BEFORE subcommand dispatch so commands named `ls`/`stop`/etc. can be hosted
    if (std.mem.eql(u8, first, "--")) {
        if (args.len < 3) {
            printUsage();
            return;
        }
        try cmdRun(allocator, null, args[2..]);
        return;
    }

    if (std.mem.eql(u8, first, "-v") or std.mem.eql(u8, first, "--version")) {
        const stdout = std.io.getStdOut().writer();
        try stdout.print("pk {s}\n", .{protocol.VERSION});
        return;
    }

    if (std.mem.eql(u8, first, "-h") or std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "help")) {
        printUsage();
        return;
    }

    if (std.mem.eql(u8, first, "daemon")) {
        var d = try daemon.Daemon.init(allocator);
        defer d.deinit();
        d.run() catch |err| switch (err) {
            error.DaemonAlreadyRunning => return failMsg("Pocketd 守护进程已在运行中"),
            else => return err,
        };
        return;
    }

    if (std.mem.eql(u8, first, "ls") or std.mem.eql(u8, first, "list")) {
        var raw_json = false;
        for (args[2..]) |arg| {
            if (std.mem.eql(u8, arg, "--json")) {
                raw_json = true;
            } else {
                return failMsg("未知参数，用法: pk ls [--json]");
            }
        }
        try cmdList(allocator, raw_json);
        return;
    }

    if (std.mem.eql(u8, first, "stop-all")) {
        try cmdStopAll(allocator);
        return;
    }

    if (std.mem.eql(u8, first, "clean")) {
        try cmdClean(allocator);
        return;
    }

    if (std.mem.eql(u8, first, "stop")) {
        if (args.len < 3) return failMsg("用法: pk stop <id|名称...> | pk stop --all");
        if (args.len == 3 and (std.mem.eql(u8, args[2], "--all") or std.mem.eql(u8, args[2], "-a"))) {
            try cmdStopAll(allocator);
            return;
        }
        try cmdMultiTargetAction(allocator, "stop", args[2..]);
        return;
    }

    if (std.mem.eql(u8, first, "restart")) {
        if (args.len < 3) return failMsg("用法: pk restart <id|名称...>");
        try cmdMultiTargetAction(allocator, "restart", args[2..]);
        return;
    }

    if (std.mem.eql(u8, first, "start")) {
        if (args.len < 3) return failMsg("用法: pk start <id|名称...>");
        try cmdMultiTargetAction(allocator, "resume", args[2..]);
        return;
    }

    if (std.mem.eql(u8, first, "rm") or std.mem.eql(u8, first, "remove")) {
        if (args.len < 3) return failMsg("用法: pk rm <id|名称...>");
        try cmdMultiTargetAction(allocator, "remove", args[2..]);
        return;
    }

    if (std.mem.eql(u8, first, "logs") or std.mem.eql(u8, first, "log")) {
        if (args.len < 3) return failMsg("用法: pk logs [-n 行数] [--no-follow] [--path] <id|名称>");
        try cmdLogs(allocator, args[2..]);
        return;
    }

    // Otherwise: run a command in background (`pk [-n name] [--] <cmd> [args...]`)
    var custom_name: ?[]const u8 = null;
    var cmd_idx: usize = 1;

    while (cmd_idx < args.len) {
        const arg = args[cmd_idx];
        if (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--name")) {
            if (cmd_idx + 1 >= args.len) return failMsg("缺少 -n 参数值");
            custom_name = args[cmd_idx + 1];
            cmd_idx += 2;
        } else if (std.mem.eql(u8, arg, "--")) {
            cmd_idx += 1;
            break;
        } else {
            break;
        }
    }

    if (cmd_idx >= args.len) {
        return failMsg("缺少要运行的命令，用法: pk [-n \"名称\"] [--] <命令...>");
    }

    try cmdRun(allocator, custom_name, args[cmd_idx..]);
}

fn ensureDaemon(allocator: std.mem.Allocator) ![]u8 {
    const sock_path = try protocol.getSocketPath(allocator);
    errdefer allocator.free(sock_path);

    if (std.net.connectUnixSocket(sock_path)) |s| {
        s.close();
        return sock_path;
    } else |_| {}

    // Spawn self as `pk daemon` detached in background
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_path = try std.fs.selfExePath(&exe_buf);
    const exe_z = try allocator.dupeZ(u8, exe_path);
    defer allocator.free(exe_z);

    const pid = try std.posix.fork();
    if (pid == 0) {
        _ = setsid();
        const devnull = std.posix.openZ("/dev/null", .{ .ACCMODE = .RDWR }, 0) catch -1;
        if (devnull >= 0) {
            std.posix.dup2(devnull, 0) catch {};
            std.posix.dup2(devnull, 1) catch {};
            std.posix.dup2(devnull, 2) catch {};
            if (devnull > 2) std.posix.close(devnull);
        }
        const argv = [_:null]?[*:0]const u8{ exe_z.ptr, "daemon", null };
        const envp = std.c.environ;
        _ = std.c.execve(exe_z.ptr, &argv, envp);
        std.posix.exit(127);
    }

    // Wait up to 2.5s for winning daemon's socket to appear (handles concurrent flock races)
    var child_reaped = false;
    var tries: usize = 0;
    while (tries < 50) : (tries += 1) {
        std.time.sleep(50 * std.time.ns_per_ms);
        if (!child_reaped) {
            var st: c_int = 0;
            const wp = std.c.waitpid(pid, &st, std.posix.W.NOHANG);
            if (wp == pid or wp < 0) {
                child_reaped = true;
            }
        }
        if (std.net.connectUnixSocket(sock_path)) |s| {
            s.close();
            return sock_path;
        } else |_| {}
    }

    return error.DaemonStartFailed;
}

fn sendRequest(allocator: std.mem.Allocator, sock_path: []const u8, req: protocol.Request) ![]u8 {
    const stream = try std.net.connectUnixSocket(sock_path);
    defer stream.close();
    try protocol.writeJsonLine(stream, allocator, req);
    return protocol.readLineWithDeadline(allocator, stream, 10_000);
}

fn cmdRun(allocator: std.mem.Allocator, custom_name: ?[]const u8, cmd_args: []const []const u8) !void {
    const sock_path = try ensureDaemon(allocator);
    defer allocator.free(sock_path);

    const cwd = try std.process.getCwdAlloc(allocator);
    defer allocator.free(cwd);

    // Capture full current environment (PATH, conda/venv, nvm, etc.)
    var env_list = std.ArrayList([]const u8).init(allocator);
    defer env_list.deinit();
    var env_ptr = std.c.environ;
    while (env_ptr[0]) |entry| : (env_ptr += 1) {
        try env_list.append(std.mem.span(entry));
    }

    const resp_line = try sendRequest(allocator, sock_path, .{
        .cmd = "start",
        .name = custom_name,
        .cwd = cwd,
        .argv = cmd_args,
        .env = env_list.items,
    });
    defer allocator.free(resp_line);

    const parsed = try std.json.parseFromSlice(protocol.ActionResponse, allocator, resp_line, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    const stdout = std.io.getStdOut().writer();
    if (parsed.value.ok) {
        try stdout.print("\x1b[32m✓\x1b[0m 已收进 Pocketd: \x1b[1m#{d} {s}\x1b[0m (PID {d})\n", .{
            parsed.value.id orelse 0,
            parsed.value.name orelse "",
            parsed.value.pid orelse 0,
        });
        try stdout.print("  日志: pk logs {d}  |  重启: pk restart {d}  |  关闭: pk stop {d}\n", .{
            parsed.value.id orelse 0,
            parsed.value.id orelse 0,
            parsed.value.id orelse 0,
        });
    } else {
        try failMsg(parsed.value.@"error" orelse "启动失败");
    }
}

fn cmdStopAll(allocator: std.mem.Allocator) !void {
    const sock_path = try protocol.getSocketPath(allocator);
    defer allocator.free(sock_path);

    const resp_line = sendRequest(allocator, sock_path, .{
        .cmd = "stop_all",
    }) catch return failMsg("无法连接 Pocketd 守护进程（尚未运行）");
    defer allocator.free(resp_line);

    const parsed = try std.json.parseFromSlice(protocol.ActionResponse, allocator, resp_line, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    const stdout = std.io.getStdOut().writer();
    if (parsed.value.ok) {
        try stdout.print("\x1b[32m✓\x1b[0m 已停止所有运行中的服务\n", .{});
    } else {
        try failMsg(parsed.value.@"error" orelse "停止失败");
    }
}

fn cmdClean(allocator: std.mem.Allocator) !void {
    const sock_path = try protocol.getSocketPath(allocator);
    defer allocator.free(sock_path);

    const resp_line = sendRequest(allocator, sock_path, .{
        .cmd = "clean",
    }) catch return failMsg("无法连接 Pocketd 守护进程（尚未运行）");
    defer allocator.free(resp_line);

    const parsed = try std.json.parseFromSlice(protocol.ActionResponse, allocator, resp_line, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    const stdout = std.io.getStdOut().writer();
    if (parsed.value.ok) {
        try stdout.print("\x1b[32m✓\x1b[0m 清理完成: {s}\n", .{parsed.value.message orelse "cleaned"});
    } else {
        try failMsg(parsed.value.@"error" orelse "清理失败");
    }
}

fn cmdMultiTargetAction(allocator: std.mem.Allocator, action: []const u8, targets: []const []const u8) !void {
    const sock_path = try protocol.getSocketPath(allocator);
    defer allocator.free(sock_path);

    const stdout = std.io.getStdOut().writer();
    const stderr = std.io.getStdErr().writer();
    var any_failed = false;

    for (targets) |target| {
        const resp_line = sendRequest(allocator, sock_path, .{
            .cmd = action,
            .target = target,
        }) catch {
            try stderr.print("\x1b[31m✖\x1b[0m 无法连接 Pocketd 守护进程（尚未运行）\n", .{});
            std.process.exit(1);
        };
        defer allocator.free(resp_line);

        const parsed = try std.json.parseFromSlice(protocol.ActionResponse, allocator, resp_line, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();

        if (parsed.value.ok) {
            try stdout.print("\x1b[32m✓\x1b[0m #{d} {s}: {s}\n", .{
                parsed.value.id orelse 0,
                parsed.value.name orelse target,
                parsed.value.message orelse action,
            });
        } else {
            try stderr.print("\x1b[31m✖\x1b[0m {s}: {s}\n", .{
                target,
                parsed.value.@"error" orelse "操作失败",
            });
            any_failed = true;
        }
    }

    if (any_failed) {
        std.process.exit(1);
    }
}

fn cmdList(allocator: std.mem.Allocator, raw_json: bool) !void {
    const sock_path = try protocol.getSocketPath(allocator);
    defer allocator.free(sock_path);

    const resp_line = sendRequest(allocator, sock_path, .{
        .cmd = "list",
        .metrics = true,
    }) catch {
        const stdout = std.io.getStdOut().writer();
        if (raw_json) {
            try stdout.print("{{\"ok\":true,\"version\":\"{s}\",\"gpu_state\":\"unavailable\",\"total_vram_mb\":0.0,\"running_count\":0,\"crashed_count\":0,\"services\":[]}}\n", .{protocol.VERSION});
        } else {
            try stdout.writeAll("Pocketd 尚未运行或暂无托管服务。用 `pk <命令>` 启动一个服务。\n");
        }
        return;
    };
    defer allocator.free(resp_line);

    const stdout = std.io.getStdOut().writer();
    if (raw_json) {
        try stdout.print("{s}\n", .{resp_line});
        return;
    }

    const parsed = try std.json.parseFromSlice(protocol.ListResponse, allocator, resp_line, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    const res = parsed.value;

    if (res.services.len == 0) {
        try stdout.writeAll("暂无托管服务。用 `pk <命令>` 启动。\n");
        return;
    }

    const show_gpu = !std.mem.eql(u8, res.gpu_state, "unavailable");
    const gpu_label = if (std.mem.eql(u8, res.gpu_state, "sleeping"))
        "休眠中 (未唤醒)"
    else if (std.mem.eql(u8, res.gpu_state, "active"))
        "活跃"
    else
        "无";

    try stdout.print("Pocketd 服务列表 (运行: {d}, 异常: {d}, GPU: {s})\n", .{
        res.running_count,
        res.crashed_count,
        gpu_label,
    });

    // Header aligned by terminal display width (handles CJK double-width characters)
    try writePaddedLeft(stdout, "ID", 4);
    try stdout.writeByte(' ');
    try writePaddedLeft(stdout, "名称", 24);
    try stdout.writeByte(' ');
    try writePaddedLeft(stdout, "状态", 14);
    try stdout.writeByte(' ');
    try writePaddedLeft(stdout, "端口", 12);
    try stdout.writeByte(' ');
    try writePaddedRight(stdout, "CPU", 7);
    try stdout.writeByte(' ');
    try writePaddedRight(stdout, "内存", 9);
    if (show_gpu) {
        try stdout.writeByte(' ');
        try writePaddedRight(stdout, "GPU", 6);
        try stdout.writeByte(' ');
        try writePaddedRight(stdout, "显存", 9);
    }
    try stdout.writeByte('\n');

    for (res.services) |s| {
        var id_buf: [16]u8 = undefined;
        const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{s.id}) catch "";

        var status_buf: [32]u8 = undefined;
        const status_str = if (std.mem.eql(u8, s.status, "running"))
            "● 运行中"
        else if (std.mem.eql(u8, s.status, "crashed")) blk: {
            if (s.exit_code) |code| {
                break :blk std.fmt.bufPrint(&status_buf, "✖ 异常({d})", .{code}) catch "✖ 异常";
            }
            break :blk "✖ 异常";
        } else if (std.mem.eql(u8, s.status, "exited"))
            "✓ 已完成"
        else
            "○ 已停止";

        var ports_buf: [64]u8 = undefined;
        const ports_str = formatPortsSummary(s.ports, &ports_buf);

        var cpu_buf: [16]u8 = undefined;
        const cpu_str = std.fmt.bufPrint(&cpu_buf, "{d:.1}%", .{s.cpu_pct}) catch "0.0%";

        var ram_buf: [24]u8 = undefined;
        const ram_str = std.fmt.bufPrint(&ram_buf, "{d:.1}MB", .{s.ram_mb}) catch "0.0MB";

        const clean_name = try sanitizeTableCell(allocator, s.name);
        defer allocator.free(clean_name);

        try writePaddedLeft(stdout, id_str, 4);
        try stdout.writeByte(' ');
        try writePaddedLeft(stdout, truncateDisplayWidth(clean_name, 24), 24);
        try stdout.writeByte(' ');
        try writePaddedLeft(stdout, truncateDisplayWidth(status_str, 14), 14);
        try stdout.writeByte(' ');
        try writePaddedLeft(stdout, truncateDisplayWidth(ports_str, 12), 12);
        try stdout.writeByte(' ');
        try writePaddedRight(stdout, cpu_str, 7);
        try stdout.writeByte(' ');
        try writePaddedRight(stdout, ram_str, 9);

        if (show_gpu) {
            try stdout.writeByte(' ');
            if (std.mem.eql(u8, res.gpu_state, "sleeping")) {
                try writePaddedRight(stdout, "sleep", 6);
                try stdout.writeByte(' ');
                try writePaddedRight(stdout, "-", 9);
            } else {
                var gpu_buf: [16]u8 = undefined;
                const gpu_str = std.fmt.bufPrint(&gpu_buf, "{d}%", .{s.gpu_pct}) catch "0%";
                var vram_buf: [24]u8 = undefined;
                const vram_str = std.fmt.bufPrint(&vram_buf, "{d:.1}MB", .{s.vram_mb}) catch "0.0MB";
                try writePaddedRight(stdout, gpu_str, 6);
                try stdout.writeByte(' ');
                try writePaddedRight(stdout, vram_str, 9);
            }
        }
        try stdout.writeByte('\n');

        if (std.mem.eql(u8, s.status, "crashed")) {
            if (s.last_error) |err_line| {
                if (err_line.len > 0) {
                    try stdout.print("     \x1b[31m└─ {s}\x1b[0m\n", .{err_line});
                }
            }
        }
    }
}

fn sanitizeTableCell(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, raw);
    for (out) |*ch| {
        if (ch.* < 0x20 or ch.* == 0x7F) {
            ch.* = ' ';
        }
    }
    return out;
}

fn formatPortsSummary(ports: []const u16, buf: *[64]u8) []const u8 {
    if (ports.len == 0) return "-";
    var fbs = std.io.fixedBufferStream(buf);
    const w = fbs.writer();
    for (ports, 0..) |p, i| {
        if (i > 0) w.writeByte(',') catch break;
        w.print(":{d}", .{p}) catch break;
        if (i == 1 and ports.len > 2) {
            w.print("+{d}", .{ports.len - 2}) catch {};
            break;
        }
    }
    return fbs.getWritten();
}

fn cmdLogs(allocator: std.mem.Allocator, log_args: []const []const u8) !void {
    var lines_str: []const u8 = "100";
    var follow = true;
    var path_only = false;
    var target_opt: ?[]const u8 = null;
    var end_of_opts = false;

    var i: usize = 0;
    while (i < log_args.len) : (i += 1) {
        const arg = log_args[i];
        if (!end_of_opts and std.mem.eql(u8, arg, "--")) {
            end_of_opts = true;
            continue;
        }
        if (!end_of_opts and (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--lines"))) {
            if (i + 1 >= log_args.len) return failMsg("缺少 -n 行数参数");
            i += 1;
            _ = std.fmt.parseInt(u32, log_args[i], 10) catch return failMsg("-n 参数必须是非负整数");
            lines_str = log_args[i];
        } else if (!end_of_opts and (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--follow"))) {
            follow = true;
        } else if (!end_of_opts and (std.mem.eql(u8, arg, "--no-follow") or std.mem.eql(u8, arg, "--no-f"))) {
            follow = false;
        } else if (!end_of_opts and std.mem.eql(u8, arg, "--path")) {
            path_only = true;
        } else if (!end_of_opts and arg.len > 1 and arg[0] == '-') {
            return failMsg("未知选项，用法: pk logs [-f|--no-follow] [-n 行数] [--path] [--] <id|名称>");
        } else if (target_opt == null) {
            target_opt = arg;
        } else {
            return failMsg("用法: pk logs [-f|--no-follow] [-n 行数] [--path] [--] <id|名称>");
        }
    }

    const target = target_opt orelse return failMsg("用法: pk logs [-f|--no-follow] [-n 行数] [--path] [--] <id|名称>");

    const sock_path = try protocol.getSocketPath(allocator);
    defer allocator.free(sock_path);

    const resp_line = sendRequest(allocator, sock_path, .{
        .cmd = "resolve",
        .target = target,
    }) catch return failMsg("无法连接 Pocketd 守护进程");
    defer allocator.free(resp_line);

    const parsed = try std.json.parseFromSlice(protocol.ActionResponse, allocator, resp_line, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    if (!parsed.value.ok) {
        return failMsg(parsed.value.@"error" orelse "未找到对应服务");
    }

    const log_path = parsed.value.log_path orelse return failMsg("服务缺少日志路径");
    if (path_only) {
        const stdout = std.io.getStdOut().writer();
        try stdout.print("{s}\n", .{log_path});
        return;
    }

    const log_z = try allocator.dupeZ(u8, log_path);
    defer allocator.free(log_z);
    const lines_z = try allocator.dupeZ(u8, lines_str);
    defer allocator.free(lines_z);

    if (follow) {
        const argv = [_:null]?[*:0]const u8{ "tail", "-n", lines_z.ptr, "-f", "--", log_z.ptr, null };
        _ = execvp("tail", &argv);
    } else {
        const argv = [_:null]?[*:0]const u8{ "tail", "-n", lines_z.ptr, "--", log_z.ptr, null };
        _ = execvp("tail", &argv);
    }
    return failMsg("无法启动 tail 查看日志");
}

pub fn codepointWidth(cp: u21) usize {
    if (cp == 0) return 0;
    if (cp < 0x20 or (cp >= 0x7F and cp < 0xA0)) return 0;
    if ((cp >= 0x1100 and cp <= 0x115F) or
        (cp >= 0x231A and cp <= 0x231B) or
        (cp >= 0x23E9 and cp <= 0x23F3) or
        (cp >= 0x25FD and cp <= 0x25FE) or
        (cp >= 0x2614 and cp <= 0x2615) or
        (cp >= 0x2648 and cp <= 0x2653) or
        cp == 0x267F or cp == 0x2693 or cp == 0x26A1 or
        (cp >= 0x26AA and cp <= 0x26AB) or
        (cp >= 0x26BD and cp <= 0x26BE) or
        (cp >= 0x26C4 and cp <= 0x26C5) or
        cp == 0x26CE or cp == 0x26D4 or cp == 0x26EA or
        (cp >= 0x26F2 and cp <= 0x26F3) or
        cp == 0x26F5 or cp == 0x26FA or cp == 0x26FD or
        cp == 0x2705 or (cp >= 0x270A and cp <= 0x270B) or
        cp == 0x2728 or cp == 0x274C or cp == 0x274E or
        (cp >= 0x2753 and cp <= 0x2755) or cp == 0x2757 or
        (cp >= 0x2795 and cp <= 0x2797) or cp == 0x27B0 or cp == 0x27BF or
        (cp >= 0x2E80 and cp <= 0xA4CF and cp != 0x303F) or
        (cp >= 0xAC00 and cp <= 0xD7A3) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFE10 and cp <= 0xFE19) or
        (cp >= 0xFE30 and cp <= 0xFE6F) or
        (cp >= 0xFF00 and cp <= 0xFF60) or
        (cp >= 0xFFE0 and cp <= 0xFFE6) or
        (cp >= 0x1F300 and cp <= 0x1FAFF) or
        (cp >= 0x20000 and cp <= 0x2FFFD) or
        (cp >= 0x30000 and cp <= 0x3FFFD))
    {
        return 2;
    }
    return 1;
}

pub fn displayWidth(s: []const u8) usize {
    var width: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            i += 1;
            width += 1;
            continue;
        };
        if (i + len > s.len) {
            width += 1;
            break;
        }
        const cp = std.unicode.utf8Decode(s[i .. i + len]) catch {
            i += 1;
            width += 1;
            continue;
        };
        width += codepointWidth(cp);
        i += len;
    }
    return width;
}

pub fn truncateDisplayWidth(s: []const u8, max_cols: usize) []const u8 {
    var width: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            if (width + 1 > max_cols) break;
            i += 1;
            width += 1;
            continue;
        };
        if (i + len > s.len) break;
        const cp = std.unicode.utf8Decode(s[i .. i + len]) catch {
            if (width + 1 > max_cols) break;
            i += 1;
            width += 1;
            continue;
        };
        const w = codepointWidth(cp);
        if (width + w > max_cols) break;
        width += w;
        i += len;
    }
    return s[0..i];
}

fn writePaddedLeft(writer: anytype, s: []const u8, col_width: usize) !void {
    const w = displayWidth(s);
    try writer.writeAll(s);
    if (w < col_width) {
        try writer.writeByteNTimes(' ', col_width - w);
    }
}

fn writePaddedRight(writer: anytype, s: []const u8, col_width: usize) !void {
    const w = displayWidth(s);
    if (w < col_width) {
        try writer.writeByteNTimes(' ', col_width - w);
    }
    try writer.writeAll(s);
}

fn failMsg(msg: []const u8) !void {
    const stderr = std.io.getStdErr().writer();
    try stderr.print("\x1b[31m✖\x1b[0m {s}\n", .{msg});
    std.process.exit(1);
}

fn printUsage() void {
    const stdout = std.io.getStdOut().writer();
    stdout.writeAll(
        \\Pocketd (pk) — 轻量级终端服务任务栏托管工具
        \\
        \\用法:
        \\  pk <命令...>                        在后台启动并托管服务（自动收进任务栏）
        \\  pk -n "名称" [--] <命令...>          自定义名称启动服务
        \\  pk -- <命令...>                     强制托管与子命令同名的命令（如 pk -- ls）
        \\  pk ls [--json]                      查看所有托管服务、端口及资源占用
        \\  pk stop <id|名称...>                停止一个或多个服务
        \\  pk stop --all | pk stop-all         停止所有运行中的服务
        \\  pk restart <id|名称...>             重启一个或多个服务
        \\  pk start <id|名称...>               重新启动已停止的服务
        \\  pk logs [-n N] [--no-follow] <目标> 查看服务日志（--path 仅输出日志路径）
        \\  pk rm <id|名称...>                  移除服务记录并删除日志
        \\  pk clean                            清理所有已停止/已完成服务及日志
        \\  pk daemon                           前台运行守护进程（通常自动启动）
        \\  pk -v | --version                   查看版本号
        \\
    ) catch {};
}

test "displayWidth, truncateDisplayWidth, and codepointWidth handle ASCII, CJK, and Emoji" {
    try std.testing.expectEqual(@as(usize, 5), displayWidth("hello"));
    try std.testing.expectEqual(@as(usize, 4), displayWidth("测试"));
    try std.testing.expectEqual(@as(usize, 10), displayWidth("测试-Alpha"));
    try std.testing.expectEqual(@as(usize, 2), codepointWidth(0x1F680)); // 🚀
    try std.testing.expectEqual(@as(usize, 2), codepointWidth(0x26A1)); // ⚡
    try std.testing.expectEqual(@as(usize, 1), codepointWidth(0x2713)); // ✓
    try std.testing.expectEqual(@as(usize, 1), codepointWidth(0x2716)); // ✖
    try std.testing.expectEqual(@as(usize, 5), displayWidth("🚀api"));
    try std.testing.expectEqual(@as(usize, 6), displayWidth("⚡测试"));
    try std.testing.expectEqualStrings("测试", truncateDisplayWidth("测试服务", 5));
    try std.testing.expectEqualStrings("测试服", truncateDisplayWidth("测试服务", 6));
    try std.testing.expectEqualStrings("● 运行中", truncateDisplayWidth("● 运行中", 8));
}
