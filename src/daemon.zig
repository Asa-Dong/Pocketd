const std = @import("std");
const protocol = @import("protocol.zig");
const metrics = @import("metrics.zig");
const gpu = @import("gpu.zig");

extern "c" fn setsid() std.c.pid_t;
extern "c" fn chmod(path: [*:0]const u8, mode: std.posix.mode_t) c_int;
extern "c" fn fchmod(fd: c_int, mode: std.posix.mode_t) c_int;
extern "c" fn execvpe(
    file: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
) c_int;
extern "c" fn sysconf(name: c_int) c_long;
extern "c" fn sigemptyset(set: *std.posix.sigset_t) c_int;
extern "c" fn sigaddset(set: *std.posix.sigset_t, signum: c_int) c_int;

const Ctm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long,
    tm_zone: ?[*:0]const u8,
};
extern "c" fn localtime_r(timep: *const i64, result: *Ctm) ?*Ctm;

const Ucred = extern struct {
    pid: std.c.pid_t,
    uid: std.c.uid_t,
    gid: std.c.gid_t,
};

const SpawnErrPacket = extern struct {
    stage: u8, // 1 = chdir, 2 = execvpe
    errno_val: i32,
};

const _SC_CLK_TCK: c_int = 2;
const F_DUPFD_CLOEXEC: i32 = 1030;
const METRICS_DEBOUNCE_NS: i128 = 300 * std.time.ns_per_ms;
const MAX_PORTS_PER_SERVICE: usize = 8;

const Status = enum {
    running,
    stopped,
    exited,
    crashed,

    fn asStr(self: Status) []const u8 {
        return switch (self) {
            .running => "running",
            .stopped => "stopped",
            .exited => "exited",
            .crashed => "crashed",
        };
    }
};

const ManagedService = struct {
    id: u32,
    name: []u8,
    custom_name: bool = false,
    cmd_display: []u8,
    cwd: []u8,
    argv: [][]u8,
    env: [][]u8,
    log_path: []u8,

    status: Status = .stopped,
    pid: i32 = 0,
    exit_code: ?i32 = null,
    started_at: i64 = 0,
    stopped_at: ?i64 = null,
    stopping: bool = false,

    // Cached CPU/RAM/GPU/port metrics & error summary
    prev_cpu_ticks: u64 = 0,
    prev_sample_ns: i128 = 0,
    cpu_pct: f64 = 0.0,
    ram_mb: f64 = 0.0,
    gpu_pct: u32 = 0,
    vram_mb: f64 = 0.0,
    proc_count: u32 = 0,
    ports: []u16 = &[_]u16{},
    last_error: ?[]u8 = null,

    fn clearPorts(self: *ManagedService, allocator: std.mem.Allocator) void {
        if (self.ports.len > 0) {
            allocator.free(self.ports);
            self.ports = &[_]u16{};
        }
    }

    fn setLastError(self: *ManagedService, allocator: std.mem.Allocator, err_opt: ?[]u8) void {
        if (self.last_error) |old| {
            allocator.free(old);
        }
        self.last_error = err_opt;
    }

    fn deinit(self: *ManagedService, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.cmd_display);
        allocator.free(self.cwd);
        for (self.argv) |a| allocator.free(a);
        allocator.free(self.argv);
        for (self.env) |e| allocator.free(e);
        allocator.free(self.env);
        allocator.free(self.log_path);
        self.clearPorts(allocator);
        if (self.last_error) |le| allocator.free(le);
    }
};

const PersistedService = struct {
    id: u32,
    name: []const u8,
    custom_name: bool = false,
    cmd_display: []const u8,
    cwd: []const u8,
    argv: []const []const u8,
    env: []const []const u8 = &[_][]const u8{},
    log_path: []const u8,
    status: []const u8 = "stopped",
    exit_code: ?i32 = null,
    started_at: i64 = 0,
    stopped_at: ?i64 = null,
    last_error: ?[]const u8 = null,
};

const PersistedState = struct {
    version: u32 = 1,
    next_id: u32 = 1,
    services: []const PersistedService = &[_]PersistedService{},
};

pub const FindResult = union(enum) {
    found: usize,
    not_found,
    ambiguous: []usize,
};

pub const Daemon = struct {
    allocator: std.mem.Allocator,
    services: std.ArrayList(ManagedService),
    next_id: u32 = 1,
    clk_tck: f64 = 100.0,
    logs_dir: []u8,
    state_path: []u8,
    sock_path: []u8,
    lock_path: []u8,
    state_rev_path: []u8,
    lock_fd: std.posix.fd_t = -1,
    owns_socket: bool = false,
    state_rev: u64 = 0,
    running: bool = true,

    // Metrics debounce cache
    last_metrics_ns: i128 = 0,
    last_gpu_state: gpu.GpuState = .unavailable,
    last_total_vram_mb: f64 = 0.0,

    pub fn init(allocator: std.mem.Allocator) !Daemon {
        const runtime_dir = try protocol.getRuntimeDir(allocator);
        defer allocator.free(runtime_dir);
        try protocol.ensureDir0700(allocator, runtime_dir);

        const logs_dir = try protocol.getLogsDir(allocator);
        errdefer allocator.free(logs_dir);
        if (std.fs.path.dirname(logs_dir)) |pocketd_state_dir| {
            try protocol.ensureDir0700(allocator, pocketd_state_dir);
        }
        try protocol.ensureDir0700(allocator, logs_dir);

        const state_path = try protocol.getServicesStatePath(allocator);
        errdefer allocator.free(state_path);

        const sock_path = try protocol.getSocketPath(allocator);
        errdefer allocator.free(sock_path);

        const lock_path = try protocol.getLockPath(allocator);
        errdefer allocator.free(lock_path);

        const state_rev_path = try protocol.getStateRevPath(allocator);
        errdefer allocator.free(state_rev_path);

        const ticks = sysconf(_SC_CLK_TCK);
        const clk_tck: f64 = if (ticks > 0) @floatFromInt(ticks) else 100.0;

        return .{
            .allocator = allocator,
            .services = std.ArrayList(ManagedService).init(allocator),
            .logs_dir = logs_dir,
            .state_path = state_path,
            .sock_path = sock_path,
            .lock_path = lock_path,
            .state_rev_path = state_rev_path,
            .clk_tck = clk_tck,
        };
    }

    pub fn deinit(self: *Daemon) void {
        var running_targets = std.ArrayList(*ManagedService).init(self.allocator);
        defer running_targets.deinit();
        for (self.services.items) |*svc| {
            if (svc.status == .running and svc.pid > 0) {
                running_targets.append(svc) catch {};
            }
        }
        if (running_targets.items.len > 0) {
            self.stopServices(running_targets.items);
            self.saveState();
        }

        for (self.services.items) |*svc| {
            svc.deinit(self.allocator);
        }
        self.services.deinit();

        if (self.owns_socket) {
            std.fs.deleteFileAbsolute(self.sock_path) catch {};
            std.fs.deleteFileAbsolute(self.state_rev_path) catch {};
        }
        if (self.lock_fd >= 0) {
            std.posix.close(self.lock_fd);
            self.lock_fd = -1;
        }
        self.allocator.free(self.logs_dir);
        self.allocator.free(self.state_path);
        self.allocator.free(self.sock_path);
        self.allocator.free(self.lock_path);
        self.allocator.free(self.state_rev_path);
    }

    fn acquireInstanceLock(self: *Daemon) !void {
        const lock_z = try self.allocator.dupeZ(u8, self.lock_path);
        defer self.allocator.free(lock_z);

        const fd = try std.posix.openZ(lock_z, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .CLOEXEC = true,
        }, 0o600);
        errdefer std.posix.close(fd);

        std.posix.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB) catch |err| switch (err) {
            error.WouldBlock => return error.DaemonAlreadyRunning,
            else => return err,
        };

        std.posix.ftruncate(fd, 0) catch {};
        var pid_buf: [32]u8 = undefined;
        const pid_str = std.fmt.bufPrint(&pid_buf, "{d}\n", .{std.os.linux.getpid()}) catch "";
        _ = std.posix.pwrite(fd, pid_str, 0) catch {};
        self.lock_fd = fd;
    }

    pub fn run(self: *Daemon) !void {
        // Acquire single-instance exclusive lock BEFORE touching socket
        try self.acquireInstanceLock();

        // Restore persisted service list (never auto-starting any service)
        self.loadState();

        // Ignore SIGPIPE so client disconnects don't kill daemon
        const ign_act = std.posix.Sigaction{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.empty_sigset,
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.PIPE, &ign_act, null);

        // Block SIGCHLD / SIGTERM / SIGINT and handle them via signalfd for 0Hz idle
        var sigmask: std.posix.sigset_t = undefined;
        _ = sigemptyset(&sigmask);
        _ = sigaddset(&sigmask, std.posix.SIG.CHLD);
        _ = sigaddset(&sigmask, std.posix.SIG.TERM);
        _ = sigaddset(&sigmask, std.posix.SIG.INT);
        std.posix.sigprocmask(std.posix.SIG.BLOCK, &sigmask, null);

        const sfd = try std.posix.signalfd(
            -1,
            &sigmask,
            std.os.linux.SFD.NONBLOCK | std.os.linux.SFD.CLOEXEC,
        );
        defer std.posix.close(sfd);

        // Safe to remove stale socket now that we hold the exclusive instance lock
        std.fs.deleteFileAbsolute(self.sock_path) catch {};

        const addr = try std.net.Address.initUnix(self.sock_path);
        var server = try addr.listen(.{ .reuse_address = true });
        defer server.deinit();

        // Ensure listening socket has CLOEXEC so children don't inherit it
        _ = std.posix.fcntl(server.stream.handle, std.posix.F.SETFD, std.posix.FD_CLOEXEC) catch {};

        // Restrict socket permissions to owner (0600)
        protocol.chmodPath(self.allocator, self.sock_path, 0o600) catch {};
        self.owns_socket = true;
        self.bumpStateRev();

        var pfds = [_]std.posix.pollfd{
            .{
                .fd = server.stream.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            },
            .{
                .fd = sfd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            },
        };

        while (self.running) {
            const ready = std.posix.poll(&pfds, -1) catch |err| switch (err) {
                error.Unexpected => continue,
                else => return err,
            };
            if (ready <= 0) continue;

            if ((pfds[1].revents & std.posix.POLL.IN) != 0) {
                self.drainSignalFd(sfd);
            }
            if (!self.running) break;

            if ((pfds[0].revents & std.posix.POLL.IN) != 0) {
                const conn = server.accept() catch continue;
                defer conn.stream.close();
                self.handleConnection(conn.stream) catch {};
            }
        }
    }

    fn drainSignalFd(self: *Daemon, sfd: std.posix.fd_t) void {
        var need_reap = false;
        while (true) {
            var info: std.os.linux.signalfd_siginfo = undefined;
            const n = std.posix.read(sfd, std.mem.asBytes(&info)) catch |err| switch (err) {
                error.WouldBlock => break,
                else => break,
            };
            if (n < @sizeOf(std.os.linux.signalfd_siginfo)) break;
            if (info.signo == std.posix.SIG.TERM or info.signo == std.posix.SIG.INT) {
                self.running = false;
            } else if (info.signo == std.posix.SIG.CHLD) {
                need_reap = true;
            }
        }
        if (need_reap) {
            self.reapChildren();
        }
    }

    fn bumpStateRev(self: *Daemon) void {
        if (!self.owns_socket) return;
        self.state_rev += 1;

        const tmp_path = std.fmt.allocPrint(self.allocator, "{s}.tmp", .{self.state_rev_path}) catch return;
        defer self.allocator.free(tmp_path);

        const tmp_z = self.allocator.dupeZ(u8, tmp_path) catch return;
        defer self.allocator.free(tmp_z);

        const fd = std.posix.openZ(tmp_z, .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .TRUNC = true,
            .CLOEXEC = true,
        }, 0o600) catch return;

        var buf: [32]u8 = undefined;
        const content = std.fmt.bufPrint(&buf, "{d}\n", .{self.state_rev}) catch {
            std.posix.close(fd);
            return;
        };
        _ = std.posix.write(fd, content) catch {};
        std.posix.close(fd);

        std.fs.renameAbsolute(tmp_path, self.state_rev_path) catch {};
    }

    pub fn saveState(self: *Daemon) void {
        if (self.state_path.len == 0) return;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        if (std.fs.path.dirname(self.state_path)) |dir| {
            protocol.ensureDir0700(a, dir) catch {};
        }

        var items = a.alloc(PersistedService, self.services.items.len) catch return;
        for (self.services.items, 0..) |svc, i| {
            items[i] = .{
                .id = svc.id,
                .name = svc.name,
                .custom_name = svc.custom_name,
                .cmd_display = svc.cmd_display,
                .cwd = svc.cwd,
                .argv = svc.argv,
                .env = svc.env,
                .log_path = svc.log_path,
                .status = svc.status.asStr(),
                .exit_code = svc.exit_code,
                .started_at = svc.started_at,
                .stopped_at = svc.stopped_at,
                .last_error = svc.last_error,
            };
        }

        const payload = PersistedState{
            .version = 1,
            .next_id = self.next_id,
            .services = items,
        };

        var buf = std.ArrayList(u8).init(a);
        std.json.stringify(payload, .{}, buf.writer()) catch return;
        buf.append('\n') catch return;

        const tmp_path = std.fmt.allocPrint(a, "{s}.tmp", .{self.state_path}) catch return;
        const tmp_z = a.dupeZ(u8, tmp_path) catch return;

        const fd = std.posix.openZ(tmp_z, .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .TRUNC = true,
            .CLOEXEC = true,
        }, 0o600) catch return;

        _ = fchmod(fd, 0o600);

        var written: usize = 0;
        var write_ok = true;
        while (written < buf.items.len) {
            const n = std.posix.write(fd, buf.items[written..]) catch {
                write_ok = false;
                break;
            };
            if (n == 0) {
                write_ok = false;
                break;
            }
            written += n;
        }
        if (write_ok) {
            std.posix.fsync(fd) catch {};
        }
        std.posix.close(fd);

        if (!write_ok) {
            std.fs.deleteFileAbsolute(tmp_path) catch {};
            return;
        }
        std.fs.renameAbsolute(tmp_path, self.state_path) catch {
            std.fs.deleteFileAbsolute(tmp_path) catch {};
        };
    }

    pub fn loadState(self: *Daemon) void {
        if (self.state_path.len == 0) return;

        const file = std.fs.openFileAbsolute(self.state_path, .{}) catch return;
        defer file.close();

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const content = file.readToEndAlloc(a, 4 * 1024 * 1024) catch return;
        if (content.len == 0) return;

        const parsed = std.json.parseFromSlice(PersistedState, a, content, .{
            .ignore_unknown_fields = true,
        }) catch return;

        var max_id: u32 = 0;
        const now_sec = std.time.timestamp();

        for (parsed.value.services) |ps| {
            if (ps.id == 0 or ps.argv.len == 0) continue;

            // Skip duplicate IDs
            var dup_id = false;
            for (self.services.items) |existing| {
                if (existing.id == ps.id) {
                    dup_id = true;
                    break;
                }
            }
            if (dup_id) continue;

            const was_running = std.mem.eql(u8, ps.status, "running");
            const restored_status: Status = if (std.mem.eql(u8, ps.status, "exited"))
                .exited
            else if (std.mem.eql(u8, ps.status, "crashed"))
                .crashed
            else
                .stopped;

            const svc = self.clonePersistedService(ps, restored_status, if (was_running) (ps.stopped_at orelse now_sec) else ps.stopped_at) catch continue;
            self.services.append(svc) catch {
                var owned = svc;
                owned.deinit(self.allocator);
                continue;
            };
            if (ps.id > max_id) max_id = ps.id;
        }

        const min_next = if (max_id < std.math.maxInt(u32)) max_id + 1 else std.math.maxInt(u32);
        self.next_id = @max(self.next_id, @max(parsed.value.next_id, min_next));
    }

    fn clonePersistedService(
        self: *Daemon,
        ps: PersistedService,
        restored_status: Status,
        stopped_at: ?i64,
    ) !ManagedService {
        const name_owned = try self.allocator.dupe(u8, ps.name);
        errdefer self.allocator.free(name_owned);

        const cmd_owned = try self.allocator.dupe(u8, ps.cmd_display);
        errdefer self.allocator.free(cmd_owned);

        const cwd_owned = try self.allocator.dupe(u8, ps.cwd);
        errdefer self.allocator.free(cwd_owned);

        var argv_owned = try self.allocator.alloc([]u8, ps.argv.len);
        var argv_i: usize = 0;
        errdefer {
            for (argv_owned[0..argv_i]) |item| self.allocator.free(item);
            self.allocator.free(argv_owned);
        }
        for (ps.argv) |arg| {
            argv_owned[argv_i] = try self.allocator.dupe(u8, arg);
            argv_i += 1;
        }

        var env_owned = try self.allocator.alloc([]u8, ps.env.len);
        var env_i: usize = 0;
        errdefer {
            for (env_owned[0..env_i]) |item| self.allocator.free(item);
            self.allocator.free(env_owned);
        }
        for (ps.env) |e| {
            env_owned[env_i] = try self.allocator.dupe(u8, e);
            env_i += 1;
        }

        const log_path_owned = try self.allocator.dupe(u8, ps.log_path);
        errdefer self.allocator.free(log_path_owned);

        const last_error_owned: ?[]u8 = if (ps.last_error) |le|
            try self.allocator.dupe(u8, le)
        else
            null;
        errdefer if (last_error_owned) |le| self.allocator.free(le);

        return .{
            .id = ps.id,
            .name = name_owned,
            .custom_name = ps.custom_name,
            .cmd_display = cmd_owned,
            .cwd = cwd_owned,
            .argv = argv_owned,
            .env = env_owned,
            .log_path = log_path_owned,
            .status = restored_status,
            .pid = 0,
            .exit_code = ps.exit_code,
            .started_at = ps.started_at,
            .stopped_at = stopped_at,
            .stopping = false,
            .last_error = last_error_owned,
        };
    }

    fn reapChildren(self: *Daemon) void {
        var any_changed = false;
        while (true) {
            var status: c_int = 0;
            const pid = std.c.waitpid(-1, &status, std.posix.W.NOHANG);
            if (pid <= 0) break;
            if (self.markChildExited(pid, @bitCast(status))) {
                any_changed = true;
            }
        }
        if (any_changed) {
            self.last_metrics_ns = 0;
            self.saveState();
            self.bumpStateRev();
        }
    }

    fn markChildExited(self: *Daemon, pid: i32, wait_status: u32) bool {
        for (self.services.items) |*svc| {
            if (svc.pid == pid and svc.status == .running) {
                const now = std.time.timestamp();
                svc.stopped_at = now;
                svc.pid = 0;
                svc.cpu_pct = 0;
                svc.ram_mb = 0;
                svc.gpu_pct = 0;
                svc.vram_mb = 0;
                svc.proc_count = 0;
                svc.prev_cpu_ticks = 0;
                svc.prev_sample_ns = 0;
                svc.clearPorts(self.allocator);

                if (std.posix.W.IFEXITED(wait_status)) {
                    const code: i32 = @intCast(std.posix.W.EXITSTATUS(wait_status));
                    svc.exit_code = code;
                    if (svc.stopping) {
                        svc.status = .stopped;
                    } else if (code == 0) {
                        svc.status = .exited;
                    } else {
                        svc.status = .crashed;
                    }
                } else if (std.posix.W.IFSIGNALED(wait_status)) {
                    const sig: i32 = @intCast(std.posix.W.TERMSIG(wait_status));
                    svc.exit_code = -sig;
                    svc.status = if (svc.stopping) .stopped else .crashed;
                } else {
                    svc.status = if (svc.stopping) .stopped else .crashed;
                }
                svc.stopping = false;

                if (svc.status == .crashed) {
                    const summary = extractLastErrorFromFile(self.allocator, svc.log_path);
                    svc.setLastError(self.allocator, summary);
                } else {
                    svc.setLastError(self.allocator, null);
                }
                return true;
            }
        }
        return false;
    }

    fn getPeerUid(fd: std.posix.fd_t) ?std.c.uid_t {
        var cred: Ucred = undefined;
        var cred_len: std.posix.socklen_t = @sizeOf(Ucred);
        if (std.c.getsockopt(
            fd,
            std.posix.SOL.SOCKET,
            std.posix.SO.PEERCRED,
            &cred,
            &cred_len,
        ) != 0 or cred_len != @sizeOf(Ucred)) {
            return null;
        }
        return cred.uid;
    }

    fn handleConnection(self: *Daemon, stream: std.net.Stream) !void {
        // Verify peer UID via SO_PEERCRED (calling std.c.getsockopt directly with initialized socklen_t)
        const peer_uid = getPeerUid(stream.handle) orelse return;
        if (peer_uid != std.os.linux.getuid()) return;

        // Guard against slowloris / stuck peers with 2s read/write timeouts
        const tv = std.posix.timeval{ .sec = 2, .usec = 0 };
        std.posix.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
        std.posix.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch {};

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const line = protocol.readLine(a, stream) catch |err| {
            if (err == error.MessageTooLarge) {
                protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                    .ok = false,
                    .@"error" = "request exceeds 1MB limit",
                }) catch {};
            }
            return;
        };
        if (line.len == 0) return;

        const parsed = std.json.parseFromSlice(protocol.Request, a, line, .{
            .ignore_unknown_fields = true,
        }) catch {
            try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                .ok = false,
                .@"error" = "invalid json request",
            });
            return;
        };
        const req = parsed.value;

        if (std.mem.eql(u8, req.cmd, "ping")) {
            try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                .ok = true,
                .message = "pong",
            });
        } else if (std.mem.eql(u8, req.cmd, "list")) {
            const with_metrics = req.metrics orelse true;
            try self.handleList(a, stream, with_metrics);
        } else if (std.mem.eql(u8, req.cmd, "start")) {
            try self.handleStart(a, stream, req);
        } else if (std.mem.eql(u8, req.cmd, "stop")) {
            try self.handleTargetAction(a, stream, req.target, .stop);
        } else if (std.mem.eql(u8, req.cmd, "restart")) {
            try self.handleTargetAction(a, stream, req.target, .restart);
        } else if (std.mem.eql(u8, req.cmd, "resume")) {
            try self.handleTargetAction(a, stream, req.target, .@"resume");
        } else if (std.mem.eql(u8, req.cmd, "remove")) {
            try self.handleTargetAction(a, stream, req.target, .remove);
        } else if (std.mem.eql(u8, req.cmd, "resolve")) {
            try self.handleResolve(a, stream, req.target);
        } else if (std.mem.eql(u8, req.cmd, "clean")) {
            try self.handleClean(a, stream);
        } else if (std.mem.eql(u8, req.cmd, "stop_all")) {
            var targets = std.ArrayList(*ManagedService).init(a);
            for (self.services.items) |*svc| {
                if (svc.status == .running) {
                    try targets.append(svc);
                }
            }
            if (targets.items.len > 0) {
                self.stopServices(targets.items);
                self.last_metrics_ns = 0;
                self.saveState();
                self.bumpStateRev();
            }
            try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                .ok = true,
                .message = "all services stopped",
            });
        } else {
            try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                .ok = false,
                .@"error" = "unknown command",
            });
        }
    }

    fn handleList(self: *Daemon, a: std.mem.Allocator, stream: std.net.Stream, with_metrics: bool) !void {
        self.reapChildren();

        const now_sec = std.time.timestamp();
        const now_ns = std.time.nanoTimestamp();

        var has_running = false;
        for (self.services.items) |svc| {
            if (svc.status == .running and svc.pid > 0) {
                has_running = true;
                break;
            }
        }

        var gpu_state_str: []const u8 = "unavailable";
        var total_vram_mb: f64 = self.last_total_vram_mb;

        if (with_metrics) {
            const within_debounce = self.last_metrics_ns > 0 and
                now_ns >= self.last_metrics_ns and
                (now_ns - self.last_metrics_ns) < METRICS_DEBOUNCE_NS;

            if (within_debounce) {
                gpu_state_str = self.last_gpu_state.asStr();
                total_vram_mb = self.last_total_vram_mb;
            } else if (has_running) {
                var proc_table = metrics.scanProcTable(a);
                defer proc_table.deinit();

                var sock_map = metrics.scanListeningSockets(a);
                defer sock_map.deinit();

                var gpu_snap = gpu.collectGpuSnapshot(a);
                defer gpu_snap.deinit();

                self.last_gpu_state = gpu_snap.state;
                gpu_state_str = gpu_snap.state.asStr();
                if (gpu_snap.total_vram_bytes > 0) {
                    total_vram_mb = @as(f64, @floatFromInt(gpu_snap.total_vram_bytes)) / (1024.0 * 1024.0);
                    self.last_total_vram_mb = total_vram_mb;
                } else if (gpu_snap.state == .unavailable) {
                    total_vram_mb = 0.0;
                    self.last_total_vram_mb = 0.0;
                }

                for (self.services.items) |*svc| {
                    if (svc.status != .running or svc.pid <= 0) continue;

                    const pids = metrics.collectTreePids(a, &proc_table, svc.pid) catch &[_]i32{};
                    const tm = metrics.aggregateTreeForPids(a, &proc_table, &gpu_snap, pids);
                    if (svc.prev_sample_ns > 0 and now_ns > svc.prev_sample_ns) {
                        const dt_sec: f64 = @as(f64, @floatFromInt(now_ns - svc.prev_sample_ns)) / 1_000_000_000.0;
                        if (dt_sec > 0.05 and tm.cpu_ticks >= svc.prev_cpu_ticks) {
                            const dticks: f64 = @floatFromInt(tm.cpu_ticks - svc.prev_cpu_ticks);
                            svc.cpu_pct = (dticks / self.clk_tck) / dt_sec * 100.0;
                        } else {
                            svc.cpu_pct = 0.0;
                        }
                    } else {
                        svc.cpu_pct = 0.0;
                    }
                    svc.prev_cpu_ticks = tm.cpu_ticks;
                    svc.prev_sample_ns = now_ns;
                    svc.ram_mb = @as(f64, @floatFromInt(tm.ram_bytes)) / (1024.0 * 1024.0);
                    svc.vram_mb = @as(f64, @floatFromInt(tm.vram_bytes)) / (1024.0 * 1024.0);
                    svc.gpu_pct = tm.gpu_pct;
                    svc.proc_count = tm.proc_count;

                    // Update listening TCP ports (max 8 per service)
                    if (metrics.collectListeningPorts(self.allocator, pids, &sock_map, MAX_PORTS_PER_SERVICE)) |new_ports| {
                        svc.clearPorts(self.allocator);
                        svc.ports = new_ports;
                    } else |_| {
                        svc.clearPorts(self.allocator);
                    }
                }

                self.last_metrics_ns = now_ns;
            } else {
                // No running services: skip /proc scan, /proc/net/tcp scan, and NVML
                const st = gpu.checkNvidiaPowerState();
                self.last_gpu_state = st;
                gpu_state_str = st.asStr();
                if (st == .unavailable) {
                    total_vram_mb = 0.0;
                    self.last_total_vram_mb = 0.0;
                }
                self.last_metrics_ns = now_ns;
            }
        } else {
            // Pure sysfs check — zero /proc scan, zero NVML touch, never wakes GPU
            gpu_state_str = gpu.checkNvidiaPowerState().asStr();
        }

        var list = std.ArrayList(protocol.ServiceInfo).init(a);
        var running_count: u32 = 0;
        var crashed_count: u32 = 0;

        for (self.services.items) |svc| {
            if (svc.status == .running) running_count += 1;
            if (svc.status == .crashed) crashed_count += 1;

            const end_sec = if (svc.status == .running) now_sec else (svc.stopped_at orelse now_sec);
            const uptime = @max(0, end_sec - svc.started_at);

            try list.append(.{
                .id = svc.id,
                .name = svc.name,
                .custom_name = svc.custom_name,
                .cmd = svc.cmd_display,
                .cwd = svc.cwd,
                .status = svc.status.asStr(),
                .pid = svc.pid,
                .exit_code = svc.exit_code,
                .started_at = svc.started_at,
                .stopped_at = svc.stopped_at,
                .uptime_sec = uptime,
                .log_path = svc.log_path,
                .cpu_pct = @round(svc.cpu_pct * 10.0) / 10.0,
                .ram_mb = @round(svc.ram_mb * 10.0) / 10.0,
                .gpu_pct = svc.gpu_pct,
                .vram_mb = @round(svc.vram_mb * 10.0) / 10.0,
                .proc_count = svc.proc_count,
                .ports = svc.ports,
                .last_error = svc.last_error,
            });
        }

        try protocol.writeJsonLine(stream, a, protocol.ListResponse{
            .ok = true,
            .version = protocol.VERSION,
            .gpu_state = gpu_state_str,
            .total_vram_mb = @round(total_vram_mb * 10.0) / 10.0,
            .running_count = running_count,
            .crashed_count = crashed_count,
            .services = list.items,
        });
    }

    fn handleStart(self: *Daemon, a: std.mem.Allocator, stream: std.net.Stream, req: protocol.Request) !void {
        const argv_in = req.argv orelse {
            try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                .ok = false,
                .@"error" = "missing argv",
            });
            return;
        };
        if (argv_in.len == 0) {
            try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                .ok = false,
                .@"error" = "empty argv",
            });
            return;
        }

        const cwd_in = req.cwd orelse "/";
        const id = self.next_id;

        var owns_parts = true;

        const cmd_display = try std.mem.join(self.allocator, " ", argv_in);
        errdefer if (owns_parts) self.allocator.free(cmd_display);

        const has_custom_name = if (req.name) |n| n.len > 0 else false;
        const name_owned = if (has_custom_name) blk: {
            break :blk try self.allocator.dupe(u8, req.name.?);
        } else blk: {
            const base = std.fs.path.basename(cwd_in);
            const cmd_label_buf = if (std.mem.indexOfScalar(u8, argv_in[0], '/') != null) blk2: {
                const bin_base = std.fs.path.basename(argv_in[0]);
                if (argv_in.len > 1) {
                    const rest_args = try std.mem.join(a, " ", argv_in[1..]);
                    break :blk2 try std.fmt.allocPrint(a, "{s} {s}", .{ bin_base, rest_args });
                } else {
                    break :blk2 bin_base;
                }
            } else cmd_display;
            const cmd_short = protocol.truncateUtf8(cmd_label_buf, 28);
            const raw = if (base.len > 0)
                try std.fmt.allocPrint(self.allocator, "{s} · {s}", .{ base, cmd_short })
            else
                try self.allocator.dupe(u8, cmd_short);
            break :blk raw;
        };
        errdefer if (owns_parts) self.allocator.free(name_owned);

        const cwd_owned = try self.allocator.dupe(u8, cwd_in);
        errdefer if (owns_parts) self.allocator.free(cwd_owned);

        var argv_owned = try self.allocator.alloc([]u8, argv_in.len);
        var argv_i: usize = 0;
        errdefer if (owns_parts) {
            for (argv_owned[0..argv_i]) |item| self.allocator.free(item);
            self.allocator.free(argv_owned);
        };
        for (argv_in) |arg| {
            argv_owned[argv_i] = try self.allocator.dupe(u8, arg);
            argv_i += 1;
        }

        const env_in = req.env orelse &[_][]const u8{};
        var env_owned = try self.allocator.alloc([]u8, env_in.len);
        var env_i: usize = 0;
        errdefer if (owns_parts) {
            for (env_owned[0..env_i]) |item| self.allocator.free(item);
            self.allocator.free(env_owned);
        };
        for (env_in) |e| {
            env_owned[env_i] = try self.allocator.dupe(u8, e);
            env_i += 1;
        }

        const log_path = try std.fmt.allocPrint(self.allocator, "{s}/{d}.log", .{ self.logs_dir, id });
        errdefer if (owns_parts) self.allocator.free(log_path);

        var svc = ManagedService{
            .id = id,
            .name = name_owned,
            .custom_name = has_custom_name,
            .cmd_display = cmd_display,
            .cwd = cwd_owned,
            .argv = argv_owned,
            .env = env_owned,
            .log_path = log_path,
        };
        // Transfer all individual part ownerships into a single ManagedService guard
        owns_parts = false;
        var owns_svc = true;
        errdefer if (owns_svc) svc.deinit(self.allocator);

        var detail_err: ?[]const u8 = null;
        self.spawnService(a, &svc, false, &detail_err) catch |err| {
            std.fs.deleteFileAbsolute(svc.log_path) catch {};
            svc.deinit(self.allocator);
            owns_svc = false;
            const msg = detail_err orelse (std.fmt.allocPrint(a, "启动失败: {s}", .{@errorName(err)}) catch "启动失败");
            protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                .ok = false,
                .@"error" = msg,
            }) catch {};
            return;
        };

        try self.services.append(svc);
        owns_svc = false;
        self.next_id += 1;
        self.last_metrics_ns = 0;
        self.saveState();
        self.bumpStateRev();

        const stored = &self.services.items[self.services.items.len - 1];
        protocol.writeJsonLine(stream, a, protocol.ActionResponse{
            .ok = true,
            .id = stored.id,
            .name = stored.name,
            .pid = stored.pid,
            .log_path = stored.log_path,
        }) catch {};
    }

    fn handleResolve(self: *Daemon, a: std.mem.Allocator, stream: std.net.Stream, target_opt: ?[]const u8) !void {
        const target = target_opt orelse {
            try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                .ok = false,
                .@"error" = "missing target",
            });
            return;
        };

        switch (try self.findServiceIndex(a, target)) {
            .found => |idx| {
                const svc = &self.services.items[idx];
                try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                    .ok = true,
                    .id = svc.id,
                    .name = svc.name,
                    .log_path = svc.log_path,
                });
            },
            .not_found => {
                try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                    .ok = false,
                    .@"error" = "service not found",
                });
            },
            .ambiguous => |matches| {
                const msg = try self.formatAmbiguousError(a, target, matches);
                try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                    .ok = false,
                    .@"error" = msg,
                });
            },
        }
    }

    fn handleClean(self: *Daemon, a: std.mem.Allocator, stream: std.net.Stream) !void {
        self.reapChildren();

        var removed: u32 = 0;
        var i: usize = 0;
        while (i < self.services.items.len) {
            const st = self.services.items[i].status;
            if (st == .stopped or st == .exited) {
                var svc = self.services.orderedRemove(i);
                std.fs.deleteFileAbsolute(svc.log_path) catch {};
                svc.deinit(self.allocator);
                removed += 1;
            } else {
                i += 1;
            }
        }

        if (removed > 0) {
            self.last_metrics_ns = 0;
            self.saveState();
            self.bumpStateRev();
        }

        const msg = try std.fmt.allocPrint(a, "cleaned {d} service(s)", .{removed});
        try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
            .ok = true,
            .message = msg,
        });
    }

    const TargetAction = enum { stop, restart, @"resume", remove };

    fn handleTargetAction(self: *Daemon, a: std.mem.Allocator, stream: std.net.Stream, target_opt: ?[]const u8, action: TargetAction) !void {
        const target = target_opt orelse {
            try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                .ok = false,
                .@"error" = "missing target",
            });
            return;
        };

        const idx = switch (try self.findServiceIndex(a, target)) {
            .found => |found_idx| found_idx,
            .not_found => {
                try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                    .ok = false,
                    .@"error" = "service not found",
                });
                return;
            },
            .ambiguous => |matches| {
                const msg = try self.formatAmbiguousError(a, target, matches);
                try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                    .ok = false,
                    .@"error" = msg,
                });
                return;
            },
        };

        switch (action) {
            .stop => {
                const svc = &self.services.items[idx];
                if (svc.status == .running) {
                    var single = [_]*ManagedService{svc};
                    self.stopServices(&single);
                    self.last_metrics_ns = 0;
                    self.saveState();
                    self.bumpStateRev();
                }
                try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                    .ok = true,
                    .id = svc.id,
                    .name = svc.name,
                    .message = "stopped",
                });
            },
            .restart => {
                const svc = &self.services.items[idx];
                if (svc.status == .running) {
                    var single = [_]*ManagedService{svc};
                    self.stopServices(&single);
                }
                var detail_err: ?[]const u8 = null;
                self.spawnService(a, svc, true, &detail_err) catch |err| {
                    self.last_metrics_ns = 0;
                    self.saveState();
                    self.bumpStateRev();
                    const msg = detail_err orelse try std.fmt.allocPrint(a, "重启失败: {s}", .{@errorName(err)});
                    try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                        .ok = false,
                        .@"error" = msg,
                    });
                    return;
                };
                self.last_metrics_ns = 0;
                self.saveState();
                self.bumpStateRev();
                try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                    .ok = true,
                    .id = svc.id,
                    .name = svc.name,
                    .pid = svc.pid,
                    .message = "restarted",
                });
            },
            .@"resume" => {
                const svc = &self.services.items[idx];
                if (svc.status != .running) {
                    var detail_err: ?[]const u8 = null;
                    self.spawnService(a, svc, true, &detail_err) catch |err| {
                        const msg = detail_err orelse try std.fmt.allocPrint(a, "启动失败: {s}", .{@errorName(err)});
                        try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                            .ok = false,
                            .@"error" = msg,
                        });
                        return;
                    };
                    self.last_metrics_ns = 0;
                    self.saveState();
                    self.bumpStateRev();
                }
                try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                    .ok = true,
                    .id = svc.id,
                    .name = svc.name,
                    .pid = svc.pid,
                    .message = "started",
                });
            },
            .remove => {
                if (self.services.items[idx].status == .running) {
                    var single = [_]*ManagedService{&self.services.items[idx]};
                    self.stopServices(&single);
                }
                var svc = self.services.orderedRemove(idx);
                std.fs.deleteFileAbsolute(svc.log_path) catch {};
                const resp_id = svc.id;
                const resp_name = try a.dupe(u8, svc.name);
                svc.deinit(self.allocator);
                self.last_metrics_ns = 0;
                self.saveState();
                self.bumpStateRev();
                try protocol.writeJsonLine(stream, a, protocol.ActionResponse{
                    .ok = true,
                    .id = resp_id,
                    .name = resp_name,
                    .message = "removed",
                });
            },
        }
    }

    fn formatAmbiguousError(self: *Daemon, a: std.mem.Allocator, target: []const u8, matches: []const usize) ![]u8 {
        var buf = std.ArrayList(u8).init(a);
        const w = buf.writer();
        try w.print("目标 \"{s}\" 匹配到多个服务，请使用 ID 指定: ", .{target});
        for (matches, 0..) |idx, i| {
            if (i > 0) try w.writeAll(", ");
            const svc = self.services.items[idx];
            try w.print("#{d} {s}", .{ svc.id, svc.name });
        }
        return buf.toOwnedSlice();
    }

    pub fn findServiceIndex(self: *Daemon, a: std.mem.Allocator, target: []const u8) !FindResult {
        if (target.len == 0) return .not_found;

        if (std.fmt.parseInt(u32, target, 10)) |id| {
            for (self.services.items, 0..) |svc, i| {
                if (svc.id == id) return .{ .found = i };
            }
        } else |_| {}

        // Exact name match
        var exact_matches = std.ArrayList(usize).init(a);
        errdefer exact_matches.deinit();
        for (self.services.items, 0..) |svc, i| {
            if (std.mem.eql(u8, svc.name, target)) {
                try exact_matches.append(i);
            }
        }
        if (exact_matches.items.len == 1) {
            const only = exact_matches.items[0];
            exact_matches.deinit();
            return .{ .found = only };
        }
        if (exact_matches.items.len > 1) {
            return .{ .ambiguous = try exact_matches.toOwnedSlice() };
        }
        exact_matches.deinit();

        // Substring match (case-insensitive)
        var sub_matches = std.ArrayList(usize).init(a);
        errdefer sub_matches.deinit();
        for (self.services.items, 0..) |svc, i| {
            if (std.ascii.indexOfIgnoreCase(svc.name, target) != null) {
                try sub_matches.append(i);
            }
        }
        if (sub_matches.items.len == 0) {
            sub_matches.deinit();
            return .not_found;
        }
        if (sub_matches.items.len == 1) {
            const only = sub_matches.items[0];
            sub_matches.deinit();
            return .{ .found = only };
        }
        return .{ .ambiguous = try sub_matches.toOwnedSlice() };
    }

    fn spawnService(
        self: *Daemon,
        req_arena: std.mem.Allocator,
        svc: *ManagedService,
        is_restart: bool,
        detail_err: *?[]const u8,
    ) !void {
        // Prepare null-terminated argv/envp/cwd BEFORE fork so child does zero allocations
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const cwd_z = try a.dupeZ(u8, svc.cwd);
        const log_z = try a.dupeZ(u8, svc.log_path);

        var argv_z = try a.allocSentinel(?[*:0]const u8, svc.argv.len, null);
        for (svc.argv, 0..) |arg, i| {
            argv_z[i] = (try a.dupeZ(u8, arg)).ptr;
        }

        // Build envp and inject PYTHONUNBUFFERED=1 if absent
        var env_items = std.ArrayList(?[*:0]const u8).init(a);
        var has_python_unbuffered = false;
        if (svc.env.len > 0) {
            for (svc.env) |e| {
                if (std.mem.startsWith(u8, e, "PYTHONUNBUFFERED=")) {
                    has_python_unbuffered = true;
                }
                try env_items.append((try a.dupeZ(u8, e)).ptr);
            }
        } else {
            var env_ptr = std.c.environ;
            while (env_ptr[0]) |entry| : (env_ptr += 1) {
                const span = std.mem.span(entry);
                if (std.mem.startsWith(u8, span, "PYTHONUNBUFFERED=")) {
                    has_python_unbuffered = true;
                }
                try env_items.append((try a.dupeZ(u8, span)).ptr);
            }
        }
        if (!has_python_unbuffered) {
            try env_items.append((try a.dupeZ(u8, "PYTHONUNBUFFERED=1")).ptr);
        }
        var env_z = try a.allocSentinel(?[*:0]const u8, env_items.items.len, null);
        for (env_items.items, 0..) |item, i| {
            env_z[i] = item;
        }

        // Open/create log file (truncate if fresh start or > 10MB), 0600 + O_CLOEXEC
        var truncate = !is_restart;
        if (!truncate) {
            if (std.fs.openFileAbsolute(svc.log_path, .{})) |f| {
                defer f.close();
                if (f.stat()) |st| {
                    if (st.size > 10 * 1024 * 1024) truncate = true;
                } else |_| {}
            } else |_| {}
        }

        const flags: std.posix.O = .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .TRUNC = truncate,
            .APPEND = !truncate,
            .CLOEXEC = true,
        };
        const log_fd = try std.posix.openZ(log_z, flags, 0o600);
        defer std.posix.close(log_fd);
        _ = fchmod(log_fd, 0o600);

        var ts_buf: [32]u8 = undefined;
        const ts_str = formatTimestamp(std.time.timestamp(), &ts_buf);
        const header_line = if (is_restart)
            try std.fmt.allocPrint(a, "\n--- [pocketd] service restarted at {s} | {s} ---\n", .{ ts_str, svc.cmd_display })
        else
            try std.fmt.allocPrint(a, "--- [pocketd] started at {s} | {s} ---\n", .{ ts_str, svc.cmd_display });
        _ = std.posix.write(log_fd, header_line) catch {};

        // Create CLOEXEC error-reporting pipe so parent immediately detects chdir/execvpe failure
        const err_pipe = try std.posix.pipe2(.{ .CLOEXEC = true });
        var err_w_open = true;
        defer {
            std.posix.close(err_pipe[0]);
            if (err_w_open) std.posix.close(err_pipe[1]);
        }

        const pid = try std.posix.fork();
        if (pid == 0) {
            // Child process: close read end of error pipe
            std.posix.close(err_pipe[0]);

            // Unblock all signals inherited from daemon and reset handlers to SIG_DFL
            var empty_mask: std.posix.sigset_t = undefined;
            _ = sigemptyset(&empty_mask);
            std.posix.sigprocmask(std.posix.SIG.SETMASK, &empty_mask, null);

            const dfl = std.posix.Sigaction{
                .handler = .{ .handler = std.posix.SIG.DFL },
                .mask = std.posix.empty_sigset,
                .flags = 0,
            };
            std.posix.sigaction(std.posix.SIG.PIPE, &dfl, null);
            std.posix.sigaction(std.posix.SIG.CHLD, &dfl, null);
            std.posix.sigaction(std.posix.SIG.TERM, &dfl, null);
            std.posix.sigaction(std.posix.SIG.INT, &dfl, null);

            // Detach into new session / process group
            _ = setsid();

            // Move err_pipe_w and child_log_fd above fd 2 so dup2(devnull, 0)/dup2(_, 1/2) can never clobber them
            var err_w = err_pipe[1];
            if (err_w <= 2) {
                if (std.posix.fcntl(err_w, F_DUPFD_CLOEXEC, 3)) |moved_u| {
                    const moved: std.posix.fd_t = @intCast(moved_u);
                    std.posix.close(err_w);
                    err_w = moved;
                } else |_| {}
            }
            var child_log_fd = log_fd;
            if (child_log_fd <= 2) {
                if (std.posix.fcntl(child_log_fd, F_DUPFD_CLOEXEC, 3)) |moved_u| {
                    const moved: std.posix.fd_t = @intCast(moved_u);
                    std.posix.close(child_log_fd);
                    child_log_fd = moved;
                } else |_| {}
            }

            // Redirect stdin -> /dev/null, stdout & stderr -> child_log_fd
            // Note: dup2 clears FD_CLOEXEC on target fds 0, 1, 2
            const devnull = std.posix.openZ("/dev/null", .{ .ACCMODE = .RDONLY }, 0) catch -1;
            if (devnull >= 0) {
                if (devnull != 0) {
                    std.posix.dup2(devnull, 0) catch {};
                    if (devnull > 2) std.posix.close(devnull);
                }
            }
            std.posix.dup2(child_log_fd, 1) catch {};
            std.posix.dup2(child_log_fd, 2) catch {};
            if (child_log_fd > 2) std.posix.close(child_log_fd);

            if (std.c.chdir(cwd_z.ptr) != 0) {
                const pkt = SpawnErrPacket{ .stage = 1, .errno_val = std.c._errno().* };
                _ = std.posix.write(err_w, std.mem.asBytes(&pkt)) catch {};
                std.posix.exit(126);
            }

            _ = execvpe(argv_z[0].?, argv_z.ptr, env_z.ptr);

            const pkt = SpawnErrPacket{ .stage = 2, .errno_val = std.c._errno().* };
            _ = std.posix.write(err_w, std.mem.asBytes(&pkt)) catch {};
            std.posix.exit(127);
        }

        // Parent: close write end and wait for either EOF (exec succeeded) or SpawnErrPacket
        std.posix.close(err_pipe[1]);
        err_w_open = false;

        var pkt_bytes: [@sizeOf(SpawnErrPacket)]u8 = undefined;
        var total_read: usize = 0;
        while (total_read < pkt_bytes.len) {
            const n = std.posix.read(err_pipe[0], pkt_bytes[total_read..]) catch |err| switch (err) {
                else => break,
            };
            if (n == 0) break;
            total_read += n;
        }

        if (total_read == pkt_bytes.len) {
            // Reap failed child immediately so no zombie or stale entry remains
            var st: c_int = 0;
            while (std.c.waitpid(pid, &st, 0) < 0) {
                if (std.c._errno().* != @intFromEnum(std.posix.E.INTR)) break;
            }
            const pkt: SpawnErrPacket = @bitCast(pkt_bytes);
            detail_err.* = formatSpawnError(req_arena, pkt, svc.cwd, svc.argv[0]) catch null;
            return error.SpawnFailed;
        }

        // Success
        svc.pid = pid;
        svc.status = .running;
        svc.exit_code = null;
        svc.started_at = std.time.timestamp();
        svc.stopped_at = null;
        svc.stopping = false;
        svc.prev_cpu_ticks = 0;
        svc.prev_sample_ns = 0;
        svc.cpu_pct = 0;
        svc.ram_mb = 0;
        svc.gpu_pct = 0;
        svc.vram_mb = 0;
        svc.proc_count = 1;
        svc.clearPorts(self.allocator);
        svc.setLastError(self.allocator, null);
    }

    fn stopServices(self: *Daemon, targets: []*ManagedService) void {
        const Entry = struct {
            svc: *ManagedService,
            orig_pid: i32,
            reaped: bool = false,
        };

        var active = std.ArrayList(Entry).init(self.allocator);
        defer active.deinit();

        for (targets) |svc| {
            if (svc.status == .running and svc.pid > 0) {
                svc.stopping = true;
                active.append(.{ .svc = svc, .orig_pid = svc.pid }) catch {};
            } else {
                svc.status = .stopped;
            }
        }
        if (active.items.len == 0) return;

        // Collect full process trees (including descendants that changed pgid)
        var tracked_pids = std.AutoHashMap(i32, void).init(self.allocator);
        defer tracked_pids.deinit();

        {
            var proc_table = metrics.scanProcTable(self.allocator);
            defer proc_table.deinit();
            for (active.items) |entry| {
                const pids = metrics.collectTreePids(self.allocator, &proc_table, entry.orig_pid) catch continue;
                defer self.allocator.free(pids);
                for (pids) |p| {
                    tracked_pids.put(p, {}) catch {};
                }
            }
        }

        // Send SIGTERM in parallel to all target process groups and all collected descendants
        for (active.items) |entry| {
            std.posix.kill(-entry.orig_pid, std.posix.SIG.TERM) catch {};
        }
        {
            var it = tracked_pids.keyIterator();
            while (it.next()) |p| {
                std.posix.kill(p.*, std.posix.SIG.TERM) catch {};
            }
        }

        // Wait up to 2.5s for ALL main processes AND all descendants/pgrps to exit
        var waited_ms: u32 = 0;
        while (waited_ms < 2500) : (waited_ms += 50) {
            var all_reaped = true;
            for (active.items) |*entry| {
                if (entry.reaped) continue;
                var status: c_int = 0;
                const wp = std.c.waitpid(entry.orig_pid, &status, std.posix.W.NOHANG);
                if (wp == entry.orig_pid) {
                    _ = self.markChildExited(wp, @bitCast(status));
                    entry.reaped = true;
                } else if (wp < 0) {
                    entry.reaped = true;
                } else {
                    all_reaped = false;
                }
            }

            if (all_reaped) {
                var any_survivor = false;
                var it = tracked_pids.keyIterator();
                while (it.next()) |p| {
                    if (metrics.isPidAliveNonZombie(p.*)) {
                        any_survivor = true;
                        break;
                    }
                }
                if (!any_survivor) {
                    // Double-check process groups for newly spawned descendants
                    for (active.items) |entry| {
                        if (std.posix.kill(-entry.orig_pid, 0)) |_| {
                            any_survivor = true;
                            break;
                        } else |_| {}
                    }
                }
                if (!any_survivor) break;
            }
            std.time.sleep(50 * std.time.ns_per_ms);
        }

        // Rescan process trees and SIGKILL any remaining survivors in parallel
        var need_kill_wait = false;
        {
            var proc_table = metrics.scanProcTable(self.allocator);
            defer proc_table.deinit();
            for (active.items) |entry| {
                const pids = metrics.collectTreePids(self.allocator, &proc_table, entry.orig_pid) catch continue;
                defer self.allocator.free(pids);
                for (pids) |p| {
                    tracked_pids.put(p, {}) catch {};
                }
            }
        }

        for (active.items) |entry| {
            if (!entry.reaped) need_kill_wait = true;
            if (std.posix.kill(-entry.orig_pid, std.posix.SIG.KILL)) |_| {
                need_kill_wait = true;
            } else |_| {}
        }
        {
            var it = tracked_pids.keyIterator();
            while (it.next()) |p| {
                if (metrics.isPidAliveNonZombie(p.*)) {
                    need_kill_wait = true;
                    std.posix.kill(p.*, std.posix.SIG.KILL) catch {};
                }
            }
        }

        if (need_kill_wait) {
            var kill_wait: u32 = 0;
            while (kill_wait < 500) : (kill_wait += 50) {
                var all_done = true;
                for (active.items) |*entry| {
                    if (entry.reaped) continue;
                    var status: c_int = 0;
                    const wp = std.c.waitpid(entry.orig_pid, &status, std.posix.W.NOHANG);
                    if (wp == entry.orig_pid) {
                        _ = self.markChildExited(wp, @bitCast(status));
                        entry.reaped = true;
                    } else if (wp < 0) {
                        entry.reaped = true;
                    } else {
                        all_done = false;
                    }
                }
                if (all_done) {
                    var any_alive = false;
                    var it = tracked_pids.keyIterator();
                    while (it.next()) |p| {
                        if (metrics.isPidAliveNonZombie(p.*)) {
                            any_alive = true;
                            break;
                        }
                    }
                    if (!any_alive) break;
                }
                std.time.sleep(50 * std.time.ns_per_ms);
            }
        }

        const now = std.time.timestamp();
        for (active.items) |entry| {
            if (entry.svc.status == .running) {
                entry.svc.status = .stopped;
                entry.svc.pid = 0;
                entry.svc.stopped_at = now;
                entry.svc.stopping = false;
                entry.svc.cpu_pct = 0;
                entry.svc.ram_mb = 0;
                entry.svc.gpu_pct = 0;
                entry.svc.vram_mb = 0;
                entry.svc.proc_count = 0;
                entry.svc.prev_cpu_ticks = 0;
                entry.svc.prev_sample_ns = 0;
                entry.svc.clearPorts(self.allocator);
            }
        }
    }
};

fn formatTimestamp(epoch_sec: i64, buf: *[32]u8) []const u8 {
    var sec = epoch_sec;
    var tm: Ctm = undefined;
    if (localtime_r(&sec, &tm) != null) {
        return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
            @as(u32, @intCast(tm.tm_year + 1900)),
            @as(u32, @intCast(tm.tm_mon + 1)),
            @as(u32, @intCast(tm.tm_mday)),
            @as(u32, @intCast(tm.tm_hour)),
            @as(u32, @intCast(tm.tm_min)),
            @as(u32, @intCast(tm.tm_sec)),
        }) catch "unknown-time";
    }
    return std.fmt.bufPrint(buf, "{d}", .{epoch_sec}) catch "unknown-time";
}

fn formatSpawnError(a: std.mem.Allocator, pkt: SpawnErrPacket, cwd: []const u8, cmd0: []const u8) ![]const u8 {
    const e: std.posix.E = @enumFromInt(@as(u16, @intCast(@max(0, pkt.errno_val))));
    if (pkt.stage == 1) {
        return switch (e) {
            .NOENT => std.fmt.allocPrint(a, "工作目录不存在: {s}", .{cwd}),
            .NOTDIR => std.fmt.allocPrint(a, "工作路径不是目录: {s}", .{cwd}),
            .ACCES => std.fmt.allocPrint(a, "无权访问工作目录: {s}", .{cwd}),
            else => std.fmt.allocPrint(a, "切换工作目录失败 ({s}): {s}", .{ @tagName(e), cwd }),
        };
    } else {
        return switch (e) {
            .NOENT => std.fmt.allocPrint(a, "命令未找到: {s}", .{cmd0}),
            .ACCES => std.fmt.allocPrint(a, "命令无执行权限: {s}", .{cmd0}),
            .NOEXEC => std.fmt.allocPrint(a, "命令格式不可执行: {s}", .{cmd0}),
            else => std.fmt.allocPrint(a, "执行命令失败 ({s}): {s}", .{ @tagName(e), cmd0 }),
        };
    }
}

/// Sanitizes arbitrary bytes into a valid UTF-8 string of at most `max_bytes`,
/// replacing invalid UTF-8 bytes with '?' and control characters with ' '.
fn sanitizeUtf8Alloc(allocator: std.mem.Allocator, raw: []const u8, max_bytes: usize) ?[]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();

    var i: usize = 0;
    while (i < raw.len and out.items.len < max_bytes) {
        const b = raw[i];
        if (b < 0x80) {
            const ch: u8 = if (b < 0x20 or b == 0x7F) ' ' else b;
            out.append(ch) catch return null;
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
            out.append('?') catch return null;
            i += 1;
            continue;
        };
        if (i + seq_len > raw.len) {
            out.append('?') catch return null;
            i += 1;
            continue;
        }
        const slice = raw[i .. i + seq_len];
        if (std.unicode.utf8Decode(slice)) |_| {
            if (out.items.len + seq_len > max_bytes) break;
            out.appendSlice(slice) catch return null;
            i += seq_len;
        } else |_| {
            out.append('?') catch return null;
            i += 1;
        }
    }

    const trimmed = std.mem.trim(u8, out.items, " ");
    if (trimmed.len == 0) {
        out.deinit();
        return null;
    }
    const result = allocator.dupe(u8, trimmed) catch {
        out.deinit();
        return null;
    };
    out.deinit();
    return result;
}

pub fn extractLastErrorFromBytes(allocator: std.mem.Allocator, content: []const u8) ?[]u8 {
    var end = content.len;
    while (end > 0) {
        const start = if (std.mem.lastIndexOfScalar(u8, content[0..end], '\n')) |nl| nl + 1 else 0;
        const line = std.mem.trim(u8, content[start..end], " \t\r");
        if (line.len > 0 and std.mem.indexOf(u8, line, "[pocketd]") == null) {
            if (sanitizeUtf8Alloc(allocator, line, 160)) |clean| {
                return clean;
            }
        }
        if (start == 0) break;
        end = start - 1;
    }
    return null;
}

fn extractLastErrorFromFile(allocator: std.mem.Allocator, log_path: []const u8) ?[]u8 {
    const file = std.fs.openFileAbsolute(log_path, .{}) catch return null;
    defer file.close();

    const st = file.stat() catch return null;
    if (st.size == 0) return null;
    const seeked = st.size > 4096;
    if (seeked) {
        file.seekFromEnd(-4096) catch {};
    }

    var buf: [4096]u8 = undefined;
    const n = file.readAll(&buf) catch return null;
    var slice: []const u8 = buf[0..n];
    if (seeked) {
        // Skip leading UTF-8 continuation bytes if seekFromEnd landed mid-codepoint
        var skip: usize = 0;
        while (skip < slice.len and (slice[skip] & 0xC0) == 0x80) : (skip += 1) {}
        slice = slice[skip..];
    }
    return extractLastErrorFromBytes(allocator, slice);
}

test "Daemon.findServiceIndex handles id, exact name, substring, and ambiguity" {
    const allocator = std.testing.allocator;
    var d = Daemon{
        .allocator = allocator,
        .services = std.ArrayList(ManagedService).init(allocator),
        .logs_dir = try allocator.dupe(u8, "/tmp"),
        .state_path = try allocator.dupe(u8, ""),
        .sock_path = try allocator.dupe(u8, "/tmp/test-nonexistent.sock"),
        .lock_path = try allocator.dupe(u8, "/tmp/test-nonexistent.lock"),
        .state_rev_path = try allocator.dupe(u8, "/tmp/test-nonexistent.rev"),
    };
    defer d.deinit();

    const makeSvc = struct {
        fn call(a: std.mem.Allocator, id: u32, name: []const u8) !ManagedService {
            return .{
                .id = id,
                .name = try a.dupe(u8, name),
                .cmd_display = try a.dupe(u8, "sleep 1"),
                .cwd = try a.dupe(u8, "/tmp"),
                .argv = try a.alloc([]u8, 0),
                .env = try a.alloc([]u8, 0),
                .log_path = try a.dupe(u8, "/tmp/test.log"),
            };
        }
    }.call;

    try d.services.append(try makeSvc(allocator, 1, "API Server"));
    try d.services.append(try makeSvc(allocator, 2, "api"));
    try d.services.append(try makeSvc(allocator, 3, "前端 Dev"));
    try d.services.append(try makeSvc(allocator, 4, "API Worker"));

    // By numeric ID
    const r1 = try d.findServiceIndex(allocator, "1");
    try std.testing.expectEqual(@as(usize, 0), r1.found);

    // Exact name beats substring match ("api" -> id 2)
    const r2 = try d.findServiceIndex(allocator, "api");
    try std.testing.expectEqual(@as(usize, 1), r2.found);

    // Unique substring
    const r3 = try d.findServiceIndex(allocator, "worker");
    try std.testing.expectEqual(@as(usize, 3), r3.found);

    // Ambiguous substring ("API" matches #1, #2, #4)
    const r_amb = try d.findServiceIndex(allocator, "API");
    switch (r_amb) {
        .ambiguous => |list| {
            defer allocator.free(list);
            try std.testing.expectEqual(@as(usize, 3), list.len);
        },
        else => return error.TestUnexpectedResult,
    }

    // Empty target must never match any service
    const r_empty = try d.findServiceIndex(allocator, "");
    try std.testing.expect(r_empty == .not_found);

    // Missing
    const r_none = try d.findServiceIndex(allocator, "nonexistent");
    try std.testing.expect(r_none == .not_found);
}

test "extractLastErrorFromBytes skips pocketd markers, sanitizes invalid UTF-8, and serializes as JSON string" {
    const allocator = std.testing.allocator;
    const sample =
        \\--- [pocketd] started at 2026-01-01 00:00:00 | python3 app.py ---
        \\Traceback (most recent call last):
        \\ValueError: 端口已被占用
        \\--- [pocketd] service restarted ---
        \\
    ;
    const msg = extractLastErrorFromBytes(allocator, sample) orelse return error.TestUnexpectedResult;
    defer allocator.free(msg);
    try std.testing.expectEqualStrings("ValueError: 端口已被占用", msg);

    try std.testing.expect(extractLastErrorFromBytes(allocator, "--- [pocketd] started ---\n\n") == null);

    // Invalid binary bytes + truncated UTF-8 lead/continuation bytes must still produce valid UTF-8 JSON string
    const dirty = [_]u8{ 0x80, 0xBF, 'E', 'r', 'r', ':', ' ', 0xFF, 0xFE, 0xE4, 0xB8, 0xAD, 0xE6, 0x96 };
    const clean = extractLastErrorFromBytes(allocator, &dirty) orelse return error.TestUnexpectedResult;
    defer allocator.free(clean);
    try std.testing.expect(std.unicode.utf8ValidateSlice(clean));

    var json_buf = std.ArrayList(u8).init(allocator);
    defer json_buf.deinit();
    try std.json.stringify(clean, .{}, json_buf.writer());
    try std.testing.expect(json_buf.items.len >= 2 and json_buf.items[0] == '"' and json_buf.items[json_buf.items.len - 1] == '"');
}

test "Daemon.getPeerUid reads current process uid over Unix socketpair" {
    var fds: [2]std.posix.fd_t = undefined;
    const rc = std.os.linux.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds);
    try std.testing.expectEqual(@as(usize, 0), rc);
    defer std.posix.close(fds[0]);
    defer std.posix.close(fds[1]);

    const uid = Daemon.getPeerUid(fds[0]) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(std.os.linux.getuid(), uid);
}

test "Daemon.saveState and loadState persist services, convert running to stopped without auto-start, and preserve next_id" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(base);

    const state_file = try std.fmt.allocPrint(allocator, "{s}/state/services.json", .{base});
    defer allocator.free(state_file);

    // 1. Populate daemon with a running service and a crashed service (with special JSON chars & UTF-8)
    {
        var d = Daemon{
            .allocator = allocator,
            .services = std.ArrayList(ManagedService).init(allocator),
            .next_id = 7,
            .logs_dir = try allocator.dupe(u8, base),
            .state_path = try allocator.dupe(u8, state_file),
            .sock_path = try allocator.dupe(u8, "/tmp/test-persist.sock"),
            .lock_path = try allocator.dupe(u8, "/tmp/test-persist.lock"),
            .state_rev_path = try allocator.dupe(u8, "/tmp/test-persist.rev"),
        };
        defer d.deinit();

        var argv1 = try allocator.alloc([]u8, 2);
        argv1[0] = try allocator.dupe(u8, "python3");
        argv1[1] = try allocator.dupe(u8, "-c \"print('hi')\"");
        var env1 = try allocator.alloc([]u8, 1);
        env1[0] = try allocator.dupe(u8, "FOO=bar\\baz");

        try d.services.append(.{
            .id = 2,
            .name = try allocator.dupe(u8, "前端 \"Dev\" 服务"),
            .custom_name = true,
            .cmd_display = try allocator.dupe(u8, "python3 -c \"print('hi')\""),
            .cwd = try allocator.dupe(u8, "/tmp/my \"dir\""),
            .argv = argv1,
            .env = env1,
            .log_path = try allocator.dupe(u8, "/tmp/2.log"),
            .status = .running,
            .pid = 0, // keep 0 in test so deinit doesn't try to kill a fake pid
            .started_at = 1700000000,
        });

        var argv2 = try allocator.alloc([]u8, 1);
        argv2[0] = try allocator.dupe(u8, "/bin/false");
        try d.services.append(.{
            .id = 5,
            .name = try allocator.dupe(u8, "worker"),
            .custom_name = false,
            .cmd_display = try allocator.dupe(u8, "/bin/false"),
            .cwd = try allocator.dupe(u8, "/tmp"),
            .argv = argv2,
            .env = try allocator.alloc([]u8, 0),
            .log_path = try allocator.dupe(u8, "/tmp/5.log"),
            .status = .crashed,
            .exit_code = 1,
            .started_at = 1700000010,
            .stopped_at = 1700000020,
            .last_error = try allocator.dupe(u8, "Error: \"boom\""),
        });

        d.saveState();

        // Verify file permissions are 0600
        const f = try std.fs.openFileAbsolute(state_file, .{});
        defer f.close();
        const st = try f.stat();
        try std.testing.expectEqual(@as(std.fs.File.Mode, 0o600), st.mode & 0o777);
    }

    // 2. Load into a fresh Daemon and verify restoration
    {
        var d2 = Daemon{
            .allocator = allocator,
            .services = std.ArrayList(ManagedService).init(allocator),
            .logs_dir = try allocator.dupe(u8, base),
            .state_path = try allocator.dupe(u8, state_file),
            .sock_path = try allocator.dupe(u8, "/tmp/test-persist2.sock"),
            .lock_path = try allocator.dupe(u8, "/tmp/test-persist2.lock"),
            .state_rev_path = try allocator.dupe(u8, "/tmp/test-persist2.rev"),
        };
        defer d2.deinit();

        d2.loadState();

        try std.testing.expectEqual(@as(u32, 7), d2.next_id);
        try std.testing.expectEqual(@as(usize, 2), d2.services.items.len);

        const s0 = d2.services.items[0];
        try std.testing.expectEqual(@as(u32, 2), s0.id);
        try std.testing.expectEqualStrings("前端 \"Dev\" 服务", s0.name);
        try std.testing.expect(s0.custom_name);
        try std.testing.expectEqual(Status.stopped, s0.status);
        try std.testing.expectEqual(@as(i32, 0), s0.pid);
        try std.testing.expectEqualStrings("/tmp/my \"dir\"", s0.cwd);
        try std.testing.expectEqual(@as(usize, 2), s0.argv.len);
        try std.testing.expectEqualStrings("-c \"print('hi')\"", s0.argv[1]);
        try std.testing.expectEqual(@as(usize, 1), s0.env.len);
        try std.testing.expectEqualStrings("FOO=bar\\baz", s0.env[0]);

        const s1 = d2.services.items[1];
        try std.testing.expectEqual(@as(u32, 5), s1.id);
        try std.testing.expectEqual(Status.crashed, s1.status);
        try std.testing.expectEqual(@as(?i32, 1), s1.exit_code);
        try std.testing.expectEqualStrings("Error: \"boom\"", s1.last_error.?);
    }
}

test "Daemon.loadState degrades gracefully on missing or corrupted state file" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(base);

    const missing_path = try std.fmt.allocPrint(allocator, "{s}/does-not-exist.json", .{base});
    defer allocator.free(missing_path);

    {
        var d = Daemon{
            .allocator = allocator,
            .services = std.ArrayList(ManagedService).init(allocator),
            .logs_dir = try allocator.dupe(u8, base),
            .state_path = try allocator.dupe(u8, missing_path),
            .sock_path = try allocator.dupe(u8, "/tmp/test-missing.sock"),
            .lock_path = try allocator.dupe(u8, "/tmp/test-missing.lock"),
            .state_rev_path = try allocator.dupe(u8, "/tmp/test-missing.rev"),
        };
        defer d.deinit();
        d.loadState();
        try std.testing.expectEqual(@as(usize, 0), d.services.items.len);
        try std.testing.expectEqual(@as(u32, 1), d.next_id);
    }

    const corrupt_path = try std.fmt.allocPrint(allocator, "{s}/corrupt.json", .{base});
    defer allocator.free(corrupt_path);
    {
        const f = try std.fs.createFileAbsolute(corrupt_path, .{});
        defer f.close();
        try f.writeAll("{not valid json!!!");
    }
    {
        var d = Daemon{
            .allocator = allocator,
            .services = std.ArrayList(ManagedService).init(allocator),
            .logs_dir = try allocator.dupe(u8, base),
            .state_path = try allocator.dupe(u8, corrupt_path),
            .sock_path = try allocator.dupe(u8, "/tmp/test-corrupt.sock"),
            .lock_path = try allocator.dupe(u8, "/tmp/test-corrupt.lock"),
            .state_rev_path = try allocator.dupe(u8, "/tmp/test-corrupt.rev"),
        };
        defer d.deinit();
        d.loadState();
        try std.testing.expectEqual(@as(usize, 0), d.services.items.len);
        try std.testing.expectEqual(@as(u32, 1), d.next_id);
    }
}
