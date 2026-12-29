// x in .{ 1, in [5..9], 'x' }：列出的里面能有区间，x 只算一次；switch 的分支同样写法
// #output: 1.45.6.7.8x.9
// #output: true false true | 1
// #output: null null 5 7
// #output: 0 5 12
// #output: 6 true 2
import std.io;

fn mark(c: u8) []const u8 {
    return if (c in .{ '1', in ['5'..'7'], 'x' }) "." else "";
}

var calls: u32 = 0;
fn next() i32 {
    calls += 1;
    return 12;
}

fn twice(k: i32) ??i32 {
    return if (k == 0) null else if (k == 1) (null as ?i32) else k;
}

// ??T 上的 ?? null 去掉外面一层
fn once(k: i32) ?i32 {
    return twice(k) ?? null;
}

// 空的 .{} 是一个都没有的元组
fn many(args: $A) usize {
    var n: usize = 0;
    for x in args {
        _ = x;
        n += 1;
    }
    for *x, i in args, [0..) {
        _ = x;
        n += i;
    }
    for f in #fields(A) {
        _ = f;
        n += 1;
    }
    return n;
}

fn sizes(f: $F) usize {
    _ = f;
    var n: usize = 0;
    for p in #params(F) { n += #size_of(p.type); }
    return n;
}

const Point = struct { x: i32, y: u8 };

pub fn main() void {
    for c in "145678x9" { io.print($"{c:c}{mark(c)}"); }
    io.println("");
    const x: f64 = 2.5;
    const far = next() in .{ in (..0), 3, in [10..12] };
    io.println($"{x in .{ in [2..3), 9 }} {7 as i32 not in .{ in [1..9] }} {far} | {calls}");
    io.println($"{once(0):?} {once(1):?} {once(5):?} {once(7):?}");
    io.println($"{many(.{})} {many(.{ 1 as i32, "a" })} {sizes(|a: i32, b: u64| => a as u64 + b)}");
    const xs = [_]Point{ .{ .x = 1, .y = 2 }, .{ .x = 5, .y = 6 } };
    io.println($"{xs.find(|p| => p.x > 2).!.y} {xs[0..].find(|p| => p.x > 9) == null} {(xs.find(|p| => p.x > 9) ?? xs[0]).y}");
}
