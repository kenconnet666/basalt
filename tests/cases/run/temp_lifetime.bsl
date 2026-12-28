// 临时值（&.{ … }、&T{ … }）活到外面那个 }：不带花括号的 if / else 的一支里写的，后面照样能用。
// 2026-12-28 以前 release 档在那一支结束时就把栈槽交还了：查询带条件拼 where，悄悄少条件、多条件，甚至崩
// #release
// #output: 871 91 21 201
// #output: 3
import std.io;

const Node = struct { v: i32, next: ?*const Node = null };

@inline(.never)
fn dirty(n: i32) i32 { // 用掉一段栈，交还了的槽就被它盖掉
    var xs: [64]i32 = undefined;
    for *x, i in &xs, [0..) { x.* = n + i as i32; }
    return xs[(n & 63) as usize];
}

@inline(.never)
fn pick(a: bool, b: bool, n: i32) i32 {
    var p: *const Node = &.{ .v = 1 };
    if (a) p = &.{ .v = n, .next = p };
    _ = dirty(n);
    if (b) p = &.{ .v = n + 1, .next = p } else p = &.{ .v = n + 2, .next = p };
    _ = dirty(n + 3);
    var sum: i32 = 0;
    var it: ?*const Node = p;
    while (it) |x| : (it = x.next) { sum = sum * 10 + x.v; }
    return sum;
}

pub fn main() void {
    io.println($"{pick(true, true, 7)} {pick(false, false, 7)} {pick(false, true, 1)} {pick(true, false, 0)}");
    var n: i32 = 0;
    while (n < 3) : (n += 1) _ = dirty(n);
    io.println($"{n}");
}
