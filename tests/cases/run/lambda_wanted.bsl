// lambda 的结果照体推出来的落不到外面要的类型上时，照外面要的来（2026-12-31；原来报 []const .{ … } 不是 []const Item）：
// .{ … } 落到 Item、f64 落到 ?f64、.name 落到枚举；本来落得上的不动（i32 里加完再转成 i64，溢出照旧看得见）
// #output: a1 b2
// #output: 3 1.5 null
// #output: 2 1
// #output: 3000000000 int
import std.core.mem;
import std.io;

const Kind = enum { red, blue };
const Item = struct { value: u32, label: []const u8, kind: Kind = .red };
const Box = struct { items: []const Item = &.{}, values: []const ?f64 = &.{}, kinds: []const Kind = &.{} };

fn map(a: mem.Allocator, xs: []const $T, f: Fn(T) $R) []const R {
    const out = mem.alloc(a, R, xs.len);
    for *to, x in out, xs { to.* = f(x); }
    return out;
}

fn add_up(xs: []const $T, f: Fn(T) $R) R {
    var s: R = 0;
    for x in xs { s += f(x); }
    return s;
}

pub fn main() void {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const names = [_].{ u32, []const u8 }{ .{ 1, "a" }, .{ 2, "b" } };
    const box = Box{
        .items = map(a, &names, |x| => .{ .value = x.0, .label = x.1 }),
        .values = map(a, &[_]f64{ 1.5, -1 }, |x| => if (x < 0) null else x),
        .kinds = map(a, &names, |x| => if (x.0 == 1) .blue else .red)
    };
    for x, i in box.items, [0..) { io.print($"{if (i == 0) "" else " "}{x.label}{x.value}"); }
    io.println("");
    const more: []const ?f64 = map(a, &[_]f64{3}, |x| => x);
    io.println($"{more[0]:?} {box.values[0]:?} {box.values[1]:?}");
    io.println($"{box.kinds.count_where(|k| => k == .red) + 1} {box.kinds.count_where(|k| => k == .blue)}");
    const big: i64 = add_up(&[_]i64{ 1_000_000_000, 2_000_000_000 }, |x| => x);
    const kept: f64 = add_up(&[_]i32{ 1, 2 }, |x| => x); // 照体是 i32，再落到 f64
    io.println($"{big} {if (kept == 3) "int" else "?"}");
}
