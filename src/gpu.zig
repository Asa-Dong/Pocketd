const std = @import("std");

pub const GpuState = enum {
    active,
    sleeping,
    unavailable,

    pub fn asStr(self: GpuState) []const u8 {
        return switch (self) {
            .active => "active",
            .sleeping => "sleeping",
            .unavailable => "unavailable",
        };
    }
};

pub const PidGpuUsage = struct {
    vram_bytes: u64 = 0,
    sm_util: u32 = 0,
};

pub const GpuSnapshot = struct {
    state: GpuState,
    total_vram_bytes: u64 = 0,
    by_pid: std.AutoHashMap(u32, PidGpuUsage),

    pub fn init(allocator: std.mem.Allocator, state: GpuState) GpuSnapshot {
        return .{
            .state = state,
            .total_vram_bytes = 0,
            .by_pid = std.AutoHashMap(u32, PidGpuUsage).init(allocator),
        };
    }

    pub fn deinit(self: *GpuSnapshot) void {
        self.by_pid.deinit();
    }
};

const NvmlReturn = c_int;
const NVML_SUCCESS: NvmlReturn = 0;
const NVML_ERROR_INSUFFICIENT_SIZE: NvmlReturn = 7;
const NVML_VALUE_NOT_AVAILABLE: u64 = std.math.maxInt(u64);

const NvmlDevice = *opaque {};

const NvmlMemory = extern struct {
    total: c_ulonglong,
    free: c_ulonglong,
    used: c_ulonglong,
};

const NvmlProcessInfoV2 = extern struct {
    pid: c_uint,
    usedGpuMemory: c_ulonglong,
    gpuInstanceId: c_uint,
    computeInstanceId: c_uint,
};

pub const NvmlProcessUtilizationSample = extern struct {
    pid: c_uint,
    timeStamp: c_ulonglong,
    smUtil: c_uint,
    memUtil: c_uint,
    encUtil: c_uint,
    decUtil: c_uint,
};

const FnInit = *const fn () callconv(.C) NvmlReturn;
const FnShutdown = *const fn () callconv(.C) NvmlReturn;
const FnDeviceGetCount = *const fn (*c_uint) callconv(.C) NvmlReturn;
const FnDeviceGetHandle = *const fn (c_uint, *NvmlDevice) callconv(.C) NvmlReturn;
const FnDeviceGetMemoryInfo = *const fn (NvmlDevice, *NvmlMemory) callconv(.C) NvmlReturn;
const FnGetProcs = *const fn (NvmlDevice, *c_uint, ?[*]NvmlProcessInfoV2) callconv(.C) NvmlReturn;
const FnGetProcUtil = *const fn (NvmlDevice, ?[*]NvmlProcessUtilizationSample, *c_uint, c_ulonglong) callconv(.C) NvmlReturn;

/// Cached NVML library handle and function pointers.
/// Opening & closing libnvidia-ml.so.1 repeatedly leaks an eventfd per dlopen/dlclose cycle
/// in the NVIDIA driver; keeping the shared object mapped while calling nvmlInit_v2()/nvmlShutdown()
/// on each active query avoids FD leaks without blocking RTD3 sleep.
const NvmlApi = struct {
    lib: std.DynLib,
    nvmlInit: FnInit,
    nvmlShutdown: FnShutdown,
    nvmlDeviceGetCount: FnDeviceGetCount,
    nvmlDeviceGetHandle: FnDeviceGetHandle,
    getMemoryInfo: ?FnDeviceGetMemoryInfo,
    getComputeProcs: ?FnGetProcs,
    getGraphicsProcs: ?FnGetProcs,
    getProcUtil: ?FnGetProcUtil,
};

var nvml_cache: ?NvmlApi = null;
var nvml_load_attempted: bool = false;

fn getNvmlApi() ?*const NvmlApi {
    if (nvml_cache) |*api| return api;
    if (nvml_load_attempted) return null;
    nvml_load_attempted = true;

    var lib = std.DynLib.open("libnvidia-ml.so.1") catch return null;
    const nvmlInit = lib.lookup(FnInit, "nvmlInit_v2") orelse {
        lib.close();
        return null;
    };
    const nvmlShutdown = lib.lookup(FnShutdown, "nvmlShutdown") orelse {
        lib.close();
        return null;
    };
    const nvmlDeviceGetCount = lib.lookup(FnDeviceGetCount, "nvmlDeviceGetCount_v2") orelse {
        lib.close();
        return null;
    };
    const nvmlDeviceGetHandle = lib.lookup(FnDeviceGetHandle, "nvmlDeviceGetHandleByIndex_v2") orelse {
        lib.close();
        return null;
    };

    nvml_cache = .{
        .lib = lib,
        .nvmlInit = nvmlInit,
        .nvmlShutdown = nvmlShutdown,
        .nvmlDeviceGetCount = nvmlDeviceGetCount,
        .nvmlDeviceGetHandle = nvmlDeviceGetHandle,
        .getMemoryInfo = lib.lookup(FnDeviceGetMemoryInfo, "nvmlDeviceGetMemoryInfo"),
        .getComputeProcs = lib.lookup(FnGetProcs, "nvmlDeviceGetComputeRunningProcesses_v3") orelse
            lib.lookup(FnGetProcs, "nvmlDeviceGetComputeRunningProcesses_v2"),
        .getGraphicsProcs = lib.lookup(FnGetProcs, "nvmlDeviceGetGraphicsRunningProcesses_v3") orelse
            lib.lookup(FnGetProcs, "nvmlDeviceGetGraphicsRunningProcesses_v2"),
        .getProcUtil = lib.lookup(FnGetProcUtil, "nvmlDeviceGetProcessUtilization"),
    };
    return &nvml_cache.?;
}

/// Pure sysfs check: reads /sys/bus/pci/devices/*/power/runtime_status for NVIDIA display controllers.
/// NEVER opens /dev/nvidia* and NEVER wakes a suspended dGPU.
pub fn checkNvidiaPowerState() GpuState {
    return checkNvidiaPowerStateInDir("/sys/bus/pci/devices");
}

pub fn checkNvidiaPowerStateInDir(pci_devices_dir: []const u8) GpuState {
    var dir = std.fs.openDirAbsolute(pci_devices_dir, .{ .iterate = true }) catch return .unavailable;
    defer dir.close();

    var found_nvidia = false;
    var any_active = false;

    var it = dir.iterate();
    while (it.next() catch null) |entry| {
        if (entry.kind != .directory and entry.kind != .sym_link) continue;

        var path_buf: [512]u8 = undefined;
        var val_buf: [64]u8 = undefined;

        // Check vendor == 0x10de (NVIDIA)
        const vendor_path = std.fmt.bufPrint(&path_buf, "{s}/{s}/vendor", .{ pci_devices_dir, entry.name }) catch continue;
        const vendor = readTrimmedFile(vendor_path, &val_buf) orelse continue;
        if (!std.mem.eql(u8, vendor, "0x10de")) continue;

        // Check PCI class starts with 0x03 (Display controller: VGA 0x0300xx / 3D 0x0302xx)
        const class_path = std.fmt.bufPrint(&path_buf, "{s}/{s}/class", .{ pci_devices_dir, entry.name }) catch continue;
        const class_val = readTrimmedFile(class_path, &val_buf) orelse continue;
        if (!std.mem.startsWith(u8, class_val, "0x03")) continue;

        found_nvidia = true;

        // Check power/runtime_status without waking the device.
        // Only "suspended" and "suspending" are treated as sleeping;
        // "active", "unsupported", or missing file (e.g. desktop GPU without RTD3) are active.
        const status_path = std.fmt.bufPrint(&path_buf, "{s}/{s}/power/runtime_status", .{ pci_devices_dir, entry.name }) catch continue;
        const status = readTrimmedFile(status_path, &val_buf) orelse {
            any_active = true;
            continue;
        };
        if (!std.mem.eql(u8, status, "suspended") and !std.mem.eql(u8, status, "suspending")) {
            any_active = true;
        }
    }

    if (!found_nvidia) return .unavailable;
    return if (any_active) .active else .sleeping;
}

fn readTrimmedFile(path: []const u8, buf: []u8) ?[]const u8 {
    const file = std.fs.openFileAbsolute(path, .{}) catch return null;
    defer file.close();
    const n = file.readAll(buf) catch return null;
    return std.mem.trim(u8, buf[0..n], " \t\r\n");
}

/// Collects per-PID VRAM and SM% via NVML only if the NVIDIA GPU is currently active.
/// Always shuts down NVML immediately after querying so we never hold a reference that blocks RTD3 sleep.
pub fn collectGpuSnapshot(allocator: std.mem.Allocator) GpuSnapshot {
    const power_state = checkNvidiaPowerState();
    var snap = GpuSnapshot.init(allocator, power_state);

    if (power_state != .active) {
        return snap;
    }

    const api = getNvmlApi() orelse return snap;

    if (api.nvmlInit() != NVML_SUCCESS) return snap;
    defer _ = api.nvmlShutdown();

    var dev_count: c_uint = 0;
    if (api.nvmlDeviceGetCount(&dev_count) != NVML_SUCCESS or dev_count == 0) return snap;

    const now_us: u64 = @intCast(@max(0, std.time.microTimestamp()));
    const lookback_us: u64 = if (now_us > 2_000_000) now_us - 2_000_000 else 0;

    var i: c_uint = 0;
    while (i < dev_count) : (i += 1) {
        var dev: NvmlDevice = undefined;
        if (api.nvmlDeviceGetHandle(i, &dev) != NVML_SUCCESS) continue;

        if (api.getMemoryInfo) |fn_mem| {
            var mem_info: NvmlMemory = undefined;
            if (fn_mem(dev, &mem_info) == NVML_SUCCESS) {
                snap.total_vram_bytes += @intCast(mem_info.total);
            }
        }

        // Deduplicate compute + graphics within a single GPU via max, then sum across GPUs
        var dev_vram = std.AutoHashMap(u32, u64).init(allocator);
        defer dev_vram.deinit();

        if (api.getComputeProcs) |fn_procs| {
            queryDeviceProcessMemory(allocator, dev, fn_procs, &dev_vram);
        }
        if (api.getGraphicsProcs) |fn_procs| {
            queryDeviceProcessMemory(allocator, dev, fn_procs, &dev_vram);
        }
        mergeDeviceVram(&dev_vram, &snap.by_pid);

        if (api.getProcUtil) |fn_util| {
            queryProcessUtilization(allocator, dev, fn_util, lookback_us, &snap.by_pid);
        }
    }

    return snap;
}

fn queryDeviceProcessMemory(
    allocator: std.mem.Allocator,
    dev: NvmlDevice,
    fn_procs: FnGetProcs,
    dev_vram: *std.AutoHashMap(u32, u64),
) void {
    var count: c_uint = 64;
    var list = allocator.alloc(NvmlProcessInfoV2, count) catch return;
    defer allocator.free(list);

    var rc = fn_procs(dev, &count, list.ptr);
    if (rc == NVML_ERROR_INSUFFICIENT_SIZE and count > 0) {
        const new_list = allocator.alloc(NvmlProcessInfoV2, count + 16) catch return;
        allocator.free(list);
        list = new_list;
        count = @intCast(list.len);
        rc = fn_procs(dev, &count, list.ptr);
    }
    if (rc != NVML_SUCCESS) return;

    recordDeviceProcessList(list[0..count], dev_vram);
}

fn recordDeviceProcessList(list: []const NvmlProcessInfoV2, dev_vram: *std.AutoHashMap(u32, u64)) void {
    for (list) |info| {
        const mem: u64 = if (info.usedGpuMemory == NVML_VALUE_NOT_AVAILABLE) 0 else @intCast(info.usedGpuMemory);
        const gop = dev_vram.getOrPut(info.pid) catch continue;
        if (!gop.found_existing or mem > gop.value_ptr.*) {
            gop.value_ptr.* = mem;
        }
    }
}

fn mergeDeviceVram(
    dev_vram: *const std.AutoHashMap(u32, u64),
    by_pid: *std.AutoHashMap(u32, PidGpuUsage),
) void {
    var it = dev_vram.iterator();
    while (it.next()) |entry| {
        const gop = by_pid.getOrPut(entry.key_ptr.*) catch continue;
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .vram_bytes = entry.value_ptr.*, .sm_util = 0 };
        } else {
            gop.value_ptr.vram_bytes += entry.value_ptr.*;
        }
    }
}

fn queryProcessUtilization(
    allocator: std.mem.Allocator,
    dev: NvmlDevice,
    fn_util: FnGetProcUtil,
    last_seen_us: u64,
    by_pid: *std.AutoHashMap(u32, PidGpuUsage),
) void {
    var count: c_uint = 64;
    var samples = allocator.alloc(NvmlProcessUtilizationSample, count) catch return;
    defer allocator.free(samples);

    var rc = fn_util(dev, samples.ptr, &count, last_seen_us);
    if (rc == NVML_ERROR_INSUFFICIENT_SIZE and count > 0) {
        const new_samples = allocator.alloc(NvmlProcessUtilizationSample, count + 16) catch return;
        allocator.free(samples);
        samples = new_samples;
        count = @intCast(samples.len);
        rc = fn_util(dev, samples.ptr, &count, last_seen_us);
    }
    if (rc != NVML_SUCCESS) return;

    applyUtilizationSamples(allocator, samples[0..count], by_pid);
}

fn applyUtilizationSamples(
    allocator: std.mem.Allocator,
    samples: []const NvmlProcessUtilizationSample,
    by_pid: *std.AutoHashMap(u32, PidGpuUsage),
) void {
    const LatestSample = struct {
        ts: u64,
        sm: u32,
    };
    var latest = std.AutoHashMap(u32, LatestSample).init(allocator);
    defer latest.deinit();

    for (samples) |sample| {
        if (sample.pid == 0) continue;
        const sm: u32 = if (sample.smUtil > 100) 0 else @intCast(sample.smUtil);
        const ts: u64 = @intCast(sample.timeStamp);
        const gop = latest.getOrPut(sample.pid) catch continue;
        if (!gop.found_existing or ts >= gop.value_ptr.ts) {
            gop.value_ptr.* = .{ .ts = ts, .sm = sm };
        }
    }

    var it = latest.iterator();
    while (it.next()) |entry| {
        const gop = by_pid.getOrPut(entry.key_ptr.*) catch continue;
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .vram_bytes = 0, .sm_util = entry.value_ptr.sm };
        } else {
            gop.value_ptr.sm_util = @min(100, gop.value_ptr.sm_util + entry.value_ptr.sm);
        }
    }
}

test "checkNvidiaPowerStateInDir distinguishes sleeping, suspending, unsupported, active, and unavailable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const allocator = std.testing.allocator;
    const base_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(base_path);

    // 1. Empty dir -> unavailable
    try std.testing.expectEqual(GpuState.unavailable, checkNvidiaPowerStateInDir(base_path));

    // 2. NVIDIA audio subfunction (0x040300) ignored -> still unavailable
    try tmp.dir.makePath("0000:01:00.1/power");
    try tmp.dir.writeFile(.{ .sub_path = "0000:01:00.1/vendor", .data = "0x10de\n" });
    try tmp.dir.writeFile(.{ .sub_path = "0000:01:00.1/class", .data = "0x040300\n" });
    try tmp.dir.writeFile(.{ .sub_path = "0000:01:00.1/power/runtime_status", .data = "active\n" });
    try std.testing.expectEqual(GpuState.unavailable, checkNvidiaPowerStateInDir(base_path));

    // 3. NVIDIA display controller suspended -> sleeping
    try tmp.dir.makePath("0000:01:00.0/power");
    try tmp.dir.writeFile(.{ .sub_path = "0000:01:00.0/vendor", .data = "0x10de\n" });
    try tmp.dir.writeFile(.{ .sub_path = "0000:01:00.0/class", .data = "0x030000\n" });
    try tmp.dir.writeFile(.{ .sub_path = "0000:01:00.0/power/runtime_status", .data = "suspended\n" });
    try std.testing.expectEqual(GpuState.sleeping, checkNvidiaPowerStateInDir(base_path));

    // 4. NVIDIA display controller suspending -> sleeping
    try tmp.dir.writeFile(.{ .sub_path = "0000:01:00.0/power/runtime_status", .data = "suspending\n" });
    try std.testing.expectEqual(GpuState.sleeping, checkNvidiaPowerStateInDir(base_path));

    // 5. NVIDIA display controller unsupported (desktop/RTD3 disabled) -> active
    try tmp.dir.writeFile(.{ .sub_path = "0000:01:00.0/power/runtime_status", .data = "unsupported\n" });
    try std.testing.expectEqual(GpuState.active, checkNvidiaPowerStateInDir(base_path));

    // 6. NVIDIA display controller active -> active
    try tmp.dir.writeFile(.{ .sub_path = "0000:01:00.0/power/runtime_status", .data = "active\n" });
    try std.testing.expectEqual(GpuState.active, checkNvidiaPowerStateInDir(base_path));

    // 7. Missing runtime_status -> active
    try tmp.dir.deleteFile("0000:01:00.0/power/runtime_status");
    try std.testing.expectEqual(GpuState.active, checkNvidiaPowerStateInDir(base_path));
}

test "multi-GPU VRAM deduplicates within one GPU and sums across GPUs" {
    const allocator = std.testing.allocator;
    var by_pid = std.AutoHashMap(u32, PidGpuUsage).init(allocator);
    defer by_pid.deinit();

    // GPU 0: PID 100 appears in both compute (500) and graphics (400) -> max 500
    var dev0 = std.AutoHashMap(u32, u64).init(allocator);
    defer dev0.deinit();
    const g0_compute = [_]NvmlProcessInfoV2{
        .{ .pid = 100, .usedGpuMemory = 500, .gpuInstanceId = 0, .computeInstanceId = 0 },
    };
    const g0_graphics = [_]NvmlProcessInfoV2{
        .{ .pid = 100, .usedGpuMemory = 400, .gpuInstanceId = 0, .computeInstanceId = 0 },
    };
    recordDeviceProcessList(&g0_compute, &dev0);
    recordDeviceProcessList(&g0_graphics, &dev0);
    mergeDeviceVram(&dev0, &by_pid);

    // GPU 1: PID 100 uses 700 -> total across GPUs = 1200
    var dev1 = std.AutoHashMap(u32, u64).init(allocator);
    defer dev1.deinit();
    const g1_compute = [_]NvmlProcessInfoV2{
        .{ .pid = 100, .usedGpuMemory = 700, .gpuInstanceId = 0, .computeInstanceId = 0 },
    };
    recordDeviceProcessList(&g1_compute, &dev1);
    mergeDeviceVram(&dev1, &by_pid);

    const usage = by_pid.get(100) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 1200), usage.vram_bytes);
}

test "applyUtilizationSamples keeps latest timestamp instead of sticky max" {
    const allocator = std.testing.allocator;
    var by_pid = std.AutoHashMap(u32, PidGpuUsage).init(allocator);
    defer by_pid.deinit();

    const samples = [_]NvmlProcessUtilizationSample{
        .{ .pid = 42, .timeStamp = 1000, .smUtil = 95, .memUtil = 0, .encUtil = 0, .decUtil = 0 },
        .{ .pid = 42, .timeStamp = 2000, .smUtil = 12, .memUtil = 0, .encUtil = 0, .decUtil = 0 },
        .{ .pid = 42, .timeStamp = 1500, .smUtil = 80, .memUtil = 0, .encUtil = 0, .decUtil = 0 },
    };
    applyUtilizationSamples(allocator, &samples, &by_pid);

    const usage = by_pid.get(42) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 12), usage.sm_util);
}
