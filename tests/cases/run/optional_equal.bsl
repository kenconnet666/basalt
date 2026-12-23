// ?T 和 T 直接比相等：没有值就不等于任何值，!= 正好反过来；两边都是 ?T 时都没有值算相等；两边各算一次、先左后右；.名字、字面量落成 T
// #output: int: true false false | false true true
// #output: float: true false
// #output: swapped: true true
// #output: enum: true false true
// #output: string: true false true
// #output: bool: true false false
// #output: order: a b true
// #output: once: 1 true
// #output: comptime: true true
// #output: both: true false false true | false true true false | true false
// #output: both once: a b false
// #output: struct: true false false | true false true | true true
import std.io;

const Mode = enum { on, off };

@derive(.eq)
const Spot = struct { x: i32, name: []const u8 };

fn half(n: i32) ?i32 {
    return if (n % 2 == 0) n / 2 else null;
}

fn say(name: []const u8, v: i32) i32 {
    io.print($"{name} ");
    return v;
}

fn maybe(name: []const u8, v: ?i32) ?i32 {
    io.print($"{name} ");
    return v;
}

var calls: i32 = 0;

fn counted() ?i32 {
    calls += 1;
    return 7;
}

const at_comptime = comptime half(8) == 4;

pub fn main() void {
    const none = half(3);
    io.println($"int: {half(8) == 4} {half(8) == 5} {none == 0} | {half(8) != 4} {half(8) != 5} {none != 0}");
    const f: ?f32 = 1.5;
    io.println($"float: {f == 1.5} {f == 2}");
    io.println($"swapped: {4 == half(8)} {5 != none}");
    var m: ?Mode = .on;
    const before = m == .on;
    m = null;
    io.println($"enum: {before} {m == .on} {m != .off}");
    const s: ?[]const u8 = "abc";
    const t: ?[]const u8 = null;
    io.println($"string: {s == "abc"} {t == ""} {t != "abc"}");
    const b: ?bool = true;
    const c: ?bool = null;
    io.println($"bool: {b == true} {b == false} {c == false}");
    io.print("order: ");
    const ordered = say("a", 3) == maybe("b", 3);
    io.println($"{ordered}");
    const hit = counted() == 7;
    io.println($"once: {calls} {hit}");
    io.println($"comptime: {at_comptime} {comptime half(3) != 1}");
    const four = half(8);
    io.println($"both: {four == half(8)} {four == half(6)} {four == none} {none == half(5)} | {four != half(8)} {four != half(6)} {none != four} {none != half(5)} | {s == s} {s == t}");
    io.print("both once: ");
    const apart = maybe("a", null) == maybe("b", 1);
    io.println($"{apart}");
    const spot: ?Spot = .{ .x = 1, .name = "a" };
    const other: ?Spot = .{ .x = 1, .name = "b" };
    const nowhere: ?Spot = null;
    io.print($"struct: {spot == Spot{ .x = 1, .name = "a" }} {spot == other} {spot == nowhere}");
    io.println($" | {nowhere == nowhere} {nowhere == Spot{ .x = 0, .name = "" }} {spot != other} | {Spot{ .x = 1, .name = "b" } == other} {spot == .{ .x = 1, .name = "a" }}");
}
