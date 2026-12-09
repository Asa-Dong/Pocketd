const std = @import("std");
const cli = @import("cli.zig");

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    cli.run(allocator) catch |err| {
        const stderr = std.io.getStdErr().writer();
        stderr.print("pk error: {s}\n", .{@errorName(err)}) catch {};
        std.process.exit(1);
    };
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(@import("protocol.zig"));
    std.testing.refAllDecls(@import("metrics.zig"));
    std.testing.refAllDecls(@import("gpu.zig"));
    std.testing.refAllDecls(@import("daemon.zig"));
    std.testing.refAllDecls(@import("cli.zig"));
}
