// 全局的常量、变量指着写在那里的字面量：&[_]T{ … }、&T{ … }、*const T 要的 &.{ … }，指着的是只读的常量（2026-12-29 以前要先另起一个名字）
// #output: a
// #output: b
// #output: c
// #output: Point{ .x = 3, .y = 4 } 5 8 6 3 3 3
// #output: 3 c
import std.io;

const names = &[_][]const u8{ "a", "b", "c" };
const Point = struct { x: i32, y: i32 };
const origin = &Point{ .x = 3, .y = 4 };
const also: *const Point = &.{ .x = 5, .y = 6 };
const Node = struct { v: i32, next: ?*const Node = null };
const chain = &Node{ .v = 1, .next = &Node{ .v = 2, .next = &.{ .v = 3 } } };
var current: *const Point = &.{ .x = 7, .y = 8 };
const n = names.len;
const second = comptime names[1].len + chain.next.!.v as usize;
var table: [n]u8 = undefined;

pub fn main() void {
    for x in names { io.println(x); }
    var sum: i32 = 0;
    var at: ?*const Node = chain;
    while (at) |p| { sum += p.v; at = p.next; }
    io.println($"{origin.*:?} {also.x} {current.y} {sum} {n} {second} {table.len}");
    current = origin;
    io.println($"{current.x} {names[^1]}");
}
