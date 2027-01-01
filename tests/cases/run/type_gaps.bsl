// “类型 × 操作”的表（tools/check/type_table.py，2027-01-01）翻出来的几格：数组比先后、切片和 EnumSet 当映射的键、
// 一列布尔 / 可空 / 切片直接排序、?按位排的结构体 比相等、?位标志 落字面量
import std.io;
import std.core.mem;
import std.core.collections.{EnumSet, HashMap, SortedMap};

const Color = enum { red, green };
@flags
const Mode = enum(u8) { read, write, run };
const Bits = packed struct(u8) { a: u4 = 0, on: bool = false, rest: u3 = 0 };
@derive(.eq, .order)
const Version = struct { parts: [3]u16, tags: []const []const u8 = &.{} };

pub fn main() void {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const al = arena.allocator();
    const a = [_]i32{ 1, 2, 3 };
    const b = [_]i32{ 1, 3, 0 };
    io.println($"{a < b} {a >= b} {a <= a} {Version{ .parts = .{ 1, 10, 0 } } > Version{ .parts = .{ 1, 9, 9 } }}"); // #output: true false true true

    var seen: HashMap([]const u32, u8) = .{};
    seen.put(al, &.{ 1, 2 }, 1);
    seen.put(al, &.{ 1, 2, 3 }, 2);
    seen.put(al, al_dupe(al, &.{ 1, 2 }), 9);
    io.println($"{seen.len()} {seen.get(&.{ 1, 2 }) ?? 0}"); // #output: 2 9
    var by: HashMap(EnumSet(Color), u8) = .{};
    by.put(al, .of(&.{ .red, .green }), 5);
    io.println($"{by.get(.all()) ?? 0} {by.get(.of(&.{.red})) ?? 0}"); // #output: 5 0
    var order: SortedMap([]const u32, u8) = .{};
    order.put(al, &.{ 2 }, 3);
    order.put(al, &.{ 1, 5 }, 2);
    order.put(al, &.{1}, 1);
    for _, n in order { io.print($"{n}"); }
    io.println(""); // #output: 123

    var on = [_]bool{ true, false, true, false };
    on[0..].sort();
    var some = [_]?u32{ 7, null, 3 };
    some[0..].sort();
    var rows = [_][]const u32{ &.{ 2, 1 }, &.{}, &.{2} };
    rows[0..].sort();
    io.println($"{on[0]} {on[3]} {some[0] == null} {some[1]:?} {rows[0].len} {rows[1].len} {rows[2].len}"); // #output: false true true 3 0 1 2

    const bits: ?Bits = .{ .a = 3, .on = true };
    const mode: ?Mode = .read | .run;
    io.println($"{bits == Bits{ .a = 3, .on = true }} {bits == Bits{}} {mode.! == (Mode.run | .read)}"); // #output: true false true
}

fn al_dupe(a: mem.Allocator, xs: []const u32) []const u32 { return mem.dupe(a, u32, xs); }
