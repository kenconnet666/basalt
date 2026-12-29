// lambda 落在 !Fn(…)、?Fn(…)、!?Fn(…) 上：直接 return、if / switch 的一支（另一支是错误、null）、字段里；元组、枚举、字面量也一样
// #output: 2 2 2 2 2 2 2 2 3 3
// #output: 2 q 99 ab q p
import std.io;
const F = Fn(i32) i32;
fn a1(k: i32) !F { if (k > 5) return error.big; return |x| => x + 1; }
fn a2(k: i32) !F { return if (k == 0) |x| => x + 1 else error.none; }
fn a3(k: i32) !F { return switch (k) { 0 => |x| => x + 1, else => error.none }; }
fn a4(k: i32) ?F { if (k > 5) return null; return |x| => x + 1; }
fn a5(k: i32) ?F { return if (k == 0) |x| => x + 1 else null; }
fn a6(k: i32) ?F { return switch (k) { 0 => |x| => x + 1, else => null }; }
fn a7(k: i32) !?F { if (k > 5) return error.big; return |x| => x + 1; }
fn a8(k: i32) !F { return if (k == 0) (|x| => x + 1) else return error.none; }
const S = struct { f: ?F = null };
fn a9() S { return .{ .f = |x| => x + 1 }; }
fn a10(k: i32) !S { if (k > 5) return error.big; return .{ .f = |x| => x + 1 }; }
fn b1(k: i32) !.{ i32, i32 } { return switch (k) { 0 => .{ 1, 2 }, else => error.none }; }
const E = enum { p, q };
fn b2(k: i32) !E { return switch (k) { 0 => .p, 1 => .q, else => error.none }; }
fn b3(k: i32) !u8 { return switch (k) { 0 => 1, 1 => 'c', else => error.none }; }
fn b4(k: i32) ![]const u8 { return switch (k) { 0 => &.{ 1, 2 }, 1 => "ab", else => error.none }; }
fn b5(k: i32) ?E { return switch (k) { 0 => .p, 1 => .q, else => null }; }
fn b6(k: i32) !?E { return switch (k) { 0 => .p, 1 => null, else => error.none }; }
pub fn main() !void {
    io.println($"{(try a1(0))(1)} {(try a2(0))(1)} {(try a3(0))(1)} {a4(0).!(1)} {a5(0).!(1)} {a6(0).!(1)} {(try a7(0)).!(1)} {(try a8(0))(1)} {a9().f.!(2)} {(try a10(0)).f.!(2)}");
    io.println($"{(try b1(0)).1} {try b2(1)} {try b3(1)} {try b4(1)} {b5(1).!} {(try b6(0)).!}");
}
