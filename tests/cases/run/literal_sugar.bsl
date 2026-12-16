// 第十五批的写法（syntax.md 第 3、5、8、9 节，用户 2026-12-11 定）：字段同名简写 .{ .x, .y }、没定类型的 const、&.{ 运行时的值 }、
// if … else null 合成 ?T、倒数下标 xs[^1]；一致性的修补：Self{ … }、不可改的值上的 |*x| 是 *const T、字段默认值写 comptime f(…)、
// 以及 #src() 当默认值是调用处
// #output: p 1 2, q 3 7, anon 5 9
// #output: buf 4, page 4096, half 2048, ratio 0.5, big 4194304
// #output: total 14, after bump 18
// #output: pick some none, other 7
// #output: last 4, middle 2..3, tail 3 4, k 3, set 9
// #output: field from end 10 11
// #output: self 5, payload 7, optional 3, seed 42, line 92
import builtin;
import std.io;

const Box = struct { items: []u32 };

const page = 4096;
const half = page / 2;
const ratio = 0.5;

const P = struct { x: u32, y: u32 = 7 };

fn make(x: u32, y: u32) P {
    return .{ .x, .y };
}

fn make_x(x: u32) P {
    return P{ .x };
}

fn total(xs: []const u32) u32 {
    var s: u32 = 0;
    for x in xs { s += x; }
    return s;
}

fn bump(xs: []u32) u32 {
    for *x in xs { x.* += 1; }
    return total(xs);
}

fn pick(c: bool, a: *u8) ?*u8 {
    const r = if (c) a else null;
    return r;
}

pub fn main() void {
    const p = make(1, 2);
    const q = make_x(3);
    const n: i64 = 5;
    const id: u8 = 9;
    const anon = .{ .n, .id };
    io.println($"p {p.x} {p.y}, q {q.x} {q.y}, anon {anon.n} {anon.id}");

    const four = 4;
    var buf: [four]u8 = undefined;
    buf[four - 1] = 0;
    const f: f32 = ratio;
    const big: u64 = page * 1024;
    io.println($"buf {buf.len}, page {page as u32}, half {half as u32}, ratio {f}, big {big}");

    var a: u32 = 3;
    const b: u32 = 4;
    io.println($"total {total(&.{ a, b, a + b })}, after bump {bump(&.{ a, b, a + b + 1 })}");
    a += 1;

    var x: u8 = 1;
    const k: u32 = 7;
    const other = if (x > 5) null else k;
    io.println($"pick {if (pick(true, &x) != null) "some" else "none"} {if (pick(false, &x) == null) "none" else "some"}, other {other.?}");

    var arr = [_]u32{ 1, 2, 3, 4 };
    const xs: []const u32 = &arr;
    const mid = xs[1..^1];
    const tail = xs[^2..];
    const back: usize = 2;
    const third = xs[^back];
    arr[^1] = 9;
    io.println($"last {xs[^1] - 5}, middle {mid[0]}..{mid[1]}, tail {tail[0]} {tail[1] - 5}, k {third}, set {arr[3]}");
    // 字段上的 [^1] 也是能赋值、能取地址的位置（名字、字段再读一遍长度，不先存起来）
    var box = Box{ .items = arr[0..] };
    box.items[^1] = 11;
    const lastp = &box.items[^2];
    lastp.* = 10;
    io.println($"field from end {arr[2]} {arr[3]}");

    const sv = S.make();
    const u: U = .{ .a = 7 };
    const o: ?u32 = 3;
    var seen: u32 = 0;
    if (o) |*v| seen = v.*;
    const qd = Q{};
    io.println($"self {sv.a}, payload {peek(&u)}, optional {seen}, seed {qd.h.seed}, line {where_called()}");
}

const S = struct {
    a: u32,

    pub fn make() S {
        return Self{ .a = 5 };
    }
};

const U = union(enum) { a: u32, b };

fn peek(s: *const U) u32 {
    switch (s.*) {
        .a => |*p| return p.*,
        .b => return 0,
    }
}

const H = struct {
    seed: u64,

    pub fn init(s: u64) H {
        return .{ .seed = s * 2 };
    }
};

const Q = struct { h: H = comptime H.init(21), n: u32 = 1 };

fn where_called(at: builtin.Src = #src()) u32 {
    return at.line;
}
