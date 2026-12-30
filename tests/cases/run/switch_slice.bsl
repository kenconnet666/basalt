// #output: put a=1 | get b | scan 0 | scan 2 last y | none | what fly x3 | 6 -1 7..9:3 | hello, world | 1 many
// #release
// switch 一个切片：长度和每个位置一起配，.. 是剩下的几个；名字写在捕获里（2026-12-30 自己定的，同元组的写法）
import std.io;

fn run(args: []const []const u8) void {
    switch (args) {
        .{} => io.print("none"),
        .{ "put", _, _ } => |.{ _, k, v }| io.print($"put {k}={v}"),
        .{ "get", _ } => |.{ _, k }| io.print($"get {k}"),
        .{ "scan" } => io.print("scan 0"),
        .{ "scan", .., _ } => |.{ _, some, last }| io.print($"scan {some.len + 1} last {last}"),
        .{ _, .. } => |.{ name, rest }| io.print($"what {name} x{rest.len}"),
    }
    io.print(" | ");
}

const Tok = union(enum) { num: i32, plus, minus, open, close };

fn value(ts: []const Tok) i32 {
    return switch (ts) {
        .{ .num } => |.{ n }| n,
        .{ .num, .plus, .. } => |.{ n, _, rest }| n + value(rest),
        .{ .minus, .. } => |.{ _, rest }| -value(rest),
        .{ .open, .., .close } => |.{ _, inner, _ }| value(inner),
        else => 1000,
    };
}

// 能改的切片：.. 拿到的也能改；守卫能用捕获的名字
fn sort_ends(xs: []u32) void {
    switch (xs) {
        .{ _, .., _ } => |.{ a, inner, z }| where (a > z) {
            xs[0] = z;
            xs[^1] = a;
            for *x in inner { x.* = 8; }
        },
        else => {},
    }
}

fn many(bytes: []const u32) []const u8 {
    return switch (bytes) {
        .{ in [1..3] }, .{ in [10..13] } => "1",
        else => "many",
    };
}

pub fn main() void {
    run(&.{ "put", "a", "1" });
    run(&.{ "get", "b" });
    run(&.{ "scan" });
    run(&.{ "scan", "x", "y" });
    run(&.{});
    run(&.{ "fly", "1", "2", "3" });
    io.print($"{value(&.{ .{ .num = 1 }, .plus, .{ .num = 5 } })} {value(&.{ .minus, .open, .{ .num = 1 }, .close })} ");
    var xs = [_]u32{ 9, 1, 7 };
    sort_ends(&xs);
    io.print($"{xs[0]}..{xs[2]}:{xs.len} | ");
    const words: []const []const u8 = &.{ "hello", "world" };
    switch (words) {
        .{ "hello", .. } => |all| io.print($"hello, {all.1[0]} | "),
        else => {},
    }
    io.println($"{many(&.{12})} {many(&.{ 1, 2 })}");
}
