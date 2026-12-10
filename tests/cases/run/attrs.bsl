// 编译器认的属性（syntax.md 第 4.1 节）：packed struct 按位排、@layout(.packed) 按字节紧排、@export 的名字、
// @inline / @cold / @section / @align / @float_mode 生成的 IR 属性
// #output: 5 1 9 64 42
// #output: bits: 157 1 true
// #output: packed: 3 bytes 1 7 2
// #output: fast: 6
import std.io;

const Header = packed struct(u8) {
    kind: u3,
    dirty: bool,
    level: u4,
};

@layout(.packed)
const Wire = struct {
    tag: u8,
    len: u16,
};

@export("basalt_answer")
fn answer() u32 {
    return 42;
}

@cold
@inline(.never)
fn report(n: u32) void {
    io.print($"{n}");
}

@inline(.always)
fn sq(x: u32) u32 {
    return x * x;
}

@float_mode(.fast)
fn sum(xs: []const f32) f32 {
    var s: f32 = 0;
    for (xs) |x| s += x;
    return s;
}

@align(64)
@section(".bsdata")
var buffer: [16]u8 = undefined;

pub fn main() void {
    var h = Header{ .kind = 5, .dirty = false, .level = 3 };
    h.dirty = true;
    h.level = 9;
    io.print($"{h.kind} {h.dirty as u8} {h.level} ");
    report(sq(8));
    io.print(" ");
    buffer[0] = 1;
    io.println($"{answer()}");

    const same = h == Header{ .kind = 5, .dirty = true, .level = 9 };
    io.println($"bits: {h as u8} {#size_of(Header)} {same}");

    var w = Wire{ .tag = 1, .len = 2 };
    w.len += 5;
    var ws = [_]Wire{ w, .{ .tag = 2, .len = 3 } };
    ws[1].tag = (ws[1].len - 1) as u8;
    io.println($"packed: {#size_of(Wire)} bytes {w.tag} {w.len} {ws[1].tag}");

    const xs = [_]f32{ 1, 2, 3 };
    io.println($"fast: {sum(xs[0..])}");
}
