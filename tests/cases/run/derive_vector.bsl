// 向量当结构体的字段、元组的一格、数组的元素、可空的值、HashMap 的键：每个分量都一样才算一样；向量自己的 == 照旧是掩码
// #output: field: true false true false
// #output: tuple: true false
// #output: array: true false
// #output: optional: true false false
// #output: matrix: true false
// #output: more: true 1 true false
// #output: hash: same diff same
// #output: map: 7 9 none
// #output: mask: true false true
import std.core.collections.{HashMap};
import std.heap;
import std.io;

const F3 = #Vector(3, f32);
const M2 = #Matrix(2, 2, f32);

@derive(.eq, .hash)
const Place = struct { at: F3 = .{ 0, 0, 0 }, turn: f32 = 0, cell: #Vector(2, i32) = .{ 0, 0 } };

@derive(.eq)
const Still = struct { m: M2 };

fn moved(x: f32) F3 {
    return F3{ 1, 2, 3 } + F3{ x, 0, 0 };
}

pub fn main() void {
    const p = Place{ .at = moved(0), .cell = .{ 4, 5 } };
    const q = Place{ .at = .{ 1, 2, 3 }, .cell = .{ 4, 5 } };
    const far = Place{ .at = moved(0.5), .cell = .{ 4, 5 } };
    io.println($"field: {p == q} {p == far} {p != far} {p == Place{ .at = q.at, .cell = .{ 4, 6 } }}");
    const one = .{ moved(0), 1 as i32 };
    io.println($"tuple: {one == .{ moved(0), 1 as i32 }} {one == .{ moved(1), 1 as i32 }}");
    const xs = [2]F3{ moved(0), moved(1) };
    io.println($"array: {xs == [2]F3{ moved(0), moved(1) }} {xs == [2]F3{ moved(0), moved(2) }}");
    const some: ?F3 = moved(0);
    const none: ?F3 = null;
    io.println($"optional: {some == moved(0)} {some == moved(1)} {none == some}");
    const m = Still{ .m = .{ 1, 2, 3, 4 } };
    io.println($"matrix: {m == Still{ .m = .{ 1, 2, 3, 4 } }} {m == Still{ .m = .{ 1, 2, 3, 5 } }}");
    const row: ?[2]i32 = .{ 1, 2 };
    const list: []const F3 = &xs;
    io.println($"more: {row == [2]i32{ 1, 2 }} {list.index_of(moved(1)) ?? 9} {list.eql(&.{ moved(0), moved(1) })} {list.contains(moved(3))}");
    io.print(if (p.hash() == q.hash()) "hash: same " else "hash: diff ");
    io.print(if (p.hash() == far.hash()) "same " else "diff ");
    io.println(if (#hash(moved(0)) == #hash(q.at)) "same" else "diff");
    const a = heap.gpa();
    var by: HashMap(F3, i32) = .{};
    defer by.deinit(a);
    by.put(a, moved(0), 7);
    by.put(a, moved(1), 9);
    io.print($"map: {by.get(.{ 1, 2, 3 }).!} {by.get(.{ 2, 2, 3 }).!} ");
    io.println(if (by.get(.{ 0, 0, 0 }) == null) "none" else "some");
    const lanes = moved(0) == F3{ 1, 0, 3 };
    io.println($"mask: {lanes[0]} {lanes[1]} {lanes[2]}");
}
