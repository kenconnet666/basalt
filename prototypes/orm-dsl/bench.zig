//! 运行期开销：编译期已经把条件渲成片段，运行期只拼字符串、取参数。
//! zig run -O ReleaseFast bench.zig

const std = @import("std");
const orm = @import("orm.zig");
const literal = @import("literal.zig");
const schema = @import("schema.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const n = 1_000_000;
    var buf: [2048]u8 = undefined;
    var params: [16]orm.Value = undefined;
    var total: usize = 0;

    const t0 = std.Io.Clock.awake.now(io);
    for (0..n) |i| {
        const min_age: ?i32 = if (i % 2 == 0) @intCast(i % 90) else null;
        const q = literal.select(schema.User, .{
            .where = .{
                .name = .{ .like = "ts%" },
                .age = .{ .ge = literal.opt(min_age) },
                .company = .{ .city = "Hangzhou" },
                .posts = .{ .any = .{ .score = .{ .gt = 10 } } },
            },
            .order_by = .{ .created_at = .desc },
            .limit = @as(u32, 20),
        });
        var w: std.Io.Writer = .fixed(&buf);
        total += try q.render(&w, &params) + w.end;
    }
    const ns = t0.untilNow(io, .awake).nanoseconds;
    std.mem.doNotOptimizeAway(total);
    std.debug.print("render with optional predicate: {d:.1} ns/query ({d} queries)\n", .{ @as(f64, @floatFromInt(ns)) / n, n });
}
