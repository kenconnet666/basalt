// 位标志（syntax.md 第 7.1 节）：@flags 的枚举，每个成员是一位；读写一位、| & ^ ~、.{ … } 列出成员、经指针改
// #output: read: true false true
// #output: write: 7 5 1 3
// #output: ops: 3 2 6 4 true
// #output: lit: 0 0 3 true
// #output: ptr: 4 true
// #output: wide: 4294967296 true 1 8
import std.io;

@flags
pub const Mods = enum(u8) {
    shift,
    ctrl,
    alt,

    pub fn none() Mods {
        return .{};
    }
};

@flags
const Big = enum { // 33 个：标签是 u64
    b0, b1, b2, b3, b4, b5, b6, b7, b8, b9, b10, b11, b12, b13, b14, b15,
    b16, b17, b18, b19, b20, b21, b22, b23, b24, b25, b26, b27, b28, b29, b30, b31, b32,
};

fn n(m: Mods) u64 {
    return m as u8;
}

fn yes(b: bool) void {
    io.print(if (b) " true" else " false");
}

fn press(m: *Mods, which: bool) void {
    m.alt = which;
    m.shift = false;
}

pub fn main() void {
    const m: Mods = .{ .shift, .alt };
    if (!m.has_all(.{ .shift, .alt }) or !m.has_any(.{ .ctrl, .alt }) or m.has_any(.{}) or !m.has_all(.{})) #panic("flags");
    io.print("read:");
    yes(m.shift);
    yes(m.ctrl);
    yes(m.alt and !m.ctrl);
    io.println("");

    var x = Mods{};
    x.shift = true;
    x.ctrl = true;
    x.alt = 1 + 1 == 2;
    io.print($"write: {n(x)}");
    x.ctrl = false;
    io.print($" {n(x)}");
    var on = false;
    x.alt = on;
    io.print($" {n(x)}");
    x |= .ctrl;
    io.println($" {n(x)}");

    const a: Mods = .{ .shift, .ctrl };
    const b: Mods = .{ .ctrl, .alt };
    io.print($"ops: {n(a)} {n(a & b)} ");
    const c: Mods = .{ .shift, .alt };
    io.print($"{n(a ^ c)}");
    io.print($" {n(~a)}");
    yes(a & ~b == Mods.shift);
    io.println("");

    io.print("lit: ");
    io.print($"{n(Mods{})}");
    io.print($" {n(Mods.none())} {n(.shift | .ctrl)}");
    yes(a == .{ .ctrl, .shift });
    io.println("");

    var y: Mods = .{ .shift, .ctrl };
    press(&y, true);
    io.print($"ptr: {n(y & ~Mods.ctrl)}");
    on = true;
    yes(on and y.alt);
    io.println("");

    var w: Big = .{ .b32, .b0 };
    w.b0 = false;
    io.print($"wide: {w as u64}");
    yes(w.b32);
    io.println($" {#size_of(Big) / 8} {#size_of(Big)}");
}
