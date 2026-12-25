//! Zig's default terminal test runner, able to run one part of a test binary.
//!
//! `GRAPHCODE_TEST_PART=1/2` runs every second test, starting with the first; `2/2` runs
//! the others. CI uses it to spread the App tests over two machines. Without the variable
//! every test runs. The parts cover every test by construction.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

pub const std_options: std.Options = .{ .logFn = log };

var log_err_count: usize = 0;

const Part = struct { index: usize = 0, count: usize = 1 };

fn parsePart(text: []const u8) error{InvalidPart}!Part {
    const slash = std.mem.indexOfScalar(u8, text, '/') orelse return error.InvalidPart;
    const number = std.fmt.parseUnsigned(usize, text[0..slash], 10) catch return error.InvalidPart;
    const count = std.fmt.parseUnsigned(usize, text[slash + 1 ..], 10) catch return error.InvalidPart;
    if (number == 0 or number > count) return error.InvalidPart;
    return .{ .index = number - 1, .count = count };
}

fn requestedPart() !Part {
    var buffer: [256]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);
    const text = std.process.getEnvVarOwned(fba.allocator(), "GRAPHCODE_TEST_PART") catch |err| switch (err) {
        error.EnvironmentVariableNotFound => return .{},
        else => return err,
    };
    return parsePart(text);
}

pub fn main() void {
    const part = requestedPart() catch @panic("GRAPHCODE_TEST_PART must look like 1/2");
    const tests = builtin.test_functions;
    var selected: usize = 0;
    var passed: usize = 0;
    var skipped: usize = 0;
    var failed: usize = 0;
    var leaked: usize = 0;

    for (tests, 0..) |test_fn, index| {
        if (index % part.count != part.index) continue;
        selected += 1;
        testing.allocator_instance = .{};
        defer if (testing.allocator_instance.deinit() == .leak) {
            leaked += 1;
        };
        testing.log_level = .warn;
        std.debug.print("{d}/{d} {s}...", .{ index + 1, tests.len, test_fn.name });
        if (test_fn.func()) |_| {
            passed += 1;
            std.debug.print("OK\n", .{});
        } else |err| if (err == error.SkipZigTest) {
            skipped += 1;
            std.debug.print("SKIP\n", .{});
        } else {
            failed += 1;
            std.debug.print("FAIL ({s})\n", .{@errorName(err)});
            if (@errorReturnTrace()) |trace| std.debug.dumpStackTrace(trace.*);
        }
    }

    std.debug.print("Part {d}/{d} ran {d} of {d} tests.\n", .{ part.index + 1, part.count, selected, tests.len });
    std.debug.print("{d} passed; {d} skipped; {d} failed.\n", .{ passed, skipped, failed });
    if (log_err_count != 0) std.debug.print("{d} errors were logged.\n", .{log_err_count});
    if (leaked != 0) std.debug.print("{d} tests leaked memory.\n", .{leaked});
    if (failed != 0 or leaked != 0 or log_err_count != 0) std.process.exit(1);
}

pub fn log(
    comptime message_level: std.log.Level,
    comptime scope: @Type(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    if (@intFromEnum(message_level) <= @intFromEnum(std.log.Level.err)) log_err_count +|= 1;
    if (@intFromEnum(message_level) <= @intFromEnum(testing.log_level)) {
        std.debug.print("[" ++ @tagName(scope) ++ "] (" ++ @tagName(message_level) ++ "): " ++ format ++ "\n", args);
    }
}
