// #output: 7 null 7 null 3.5 -4 5 1
// #release
// 可空的数落到更宽的可空上（2026-12-30）：f(x) catch null 交给要 ?u32 的地方
import std.io;

fn digit(n: u8) !u8 { return if (n > 9) error.big else n; }
fn found(n: u8) ?u32 { return digit(n) catch null; }
fn passed(n: ?u8) ?i64 { return n; }

fn show(n: ?u32) []const u8 { return if (n == null) "null" else "some"; }

var calls: u32 = 0;
fn once() ?u8 {
    calls += 1;
    return 5;
}

const Row = struct { size: ?f64, change: ?i32 };

pub fn main() void {
    const half: ?f32 = 3.5;
    const less: ?i8 = -4;
    const row = Row{ .size = half, .change = less };
    const wide: ?u64 = once(); // 左边只算一次
    const none = if (passed(null) == null) "null" else "some";
    io.println($"{found(7).!} {show(found(70))} {passed(7).!} {none} {row.size.!} {row.change.!} {wide.!} {calls}");
}
