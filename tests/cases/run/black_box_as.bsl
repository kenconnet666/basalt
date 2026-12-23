// #black_box(x) as T：T 是转换的目标，不是对 x 的要求（原来报 expected i32, found E）；套着别的再转也一样。
// 要的类型只用来定字面量：const n: u32 = #black_box(97)
// #output: 1 1 1 3 1 1 201 3 200 200
// #output: 1.5 200 1 200 97 200 7 -1 2
import std.io;

const E = enum { a, b };
const P = struct { x: i32, y: i32 = 2 };

fn get(fail: bool) !u8 {
    if (fail) return error.nope;
    return 1;
}

fn opt() ?u8 {
    return 1;
}

fn same(x: $T) T {
    return x;
}

pub fn main() !void {
    const e = E.b;
    const u: u8 = 200;
    const f: f32 = 1.5;
    const x1 = #black_box(e) as i32;
    const x2 = (try get(false)) as i32;
    const x3 = (opt() ?? 2) as i32;
    const x4 = (get(true) catch 3) as i32;
    const x5 = opt().! as i64;
    const x6 = (e) as u8;
    const x7 = (u as i32 + 1) as i64;
    const x8 = #min(u, 3) as i32;
    const x9 = #black_box(u) as u32;
    const x10 = same(u) as i32;
    io.println($"{x1} {x2} {x3} {x4} {x5} {x6} {x7} {x8} {x9} {x10}");
    const x11 = #black_box(f) as f64;
    const x12 = #max(u, u) as f32;
    const x13 = #abs(f) as i32;
    const x14 = #black_box(u) as f64;
    const n: u32 = #black_box(97);
    const m: u32 = #black_box(u);
    const o: ?i32 = #black_box(7);
    const none: ?i32 = #black_box(null);
    const p: P = #black_box(.{ .x = 1 });
    io.println($"{x11} {x12} {x13} {x14} {n} {m} {o ?? 0} {none ?? -1} {p.y}");
}
