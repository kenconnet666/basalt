// 插值字符串（syntax.md 第 15 节）：$"…" 交给 io.print / w.print 贴进来，展开成一串写入；格式 [[填充]对齐][+][0][宽度][.精度][x X b o]；
// 洞：整数、浮点、bool、字符串、枚举（成员名）、错误（错误名）、写了 format 的结构体；自己写的 Writer；\n// 洞在写它的时候才算（try、orelse 的前置语句跟着它），前面的写出错了后面的洞不算
// #output: 共 42 项，平均 3.14，basalt
// #output: [    42] [42    ] [  42  ] [000042] [2a] [###2A] [-7] [+5] [3.14159] [true]
// #output: [ab   ] [  ab] [abc] [x] {x} q
// #output: big: 18446744073709551615 -9223372036854775808 100000000000000000000 1e+21 -0.5 nan inf
// #output: wide: 340282366920938463463374607431768211455 -170141183460469231731687303715884105728 [   ff] 0x1_0000000000000000
// #output: float: 3.14 0.1 3.140 1e-7
// #output: enum: green error: bad
// #output: point: (1, -2)
// #output: buffer: n=7 ok=true
// #output: holes: 5 a 7 b a err bad
// #output: plain
// #output: [note] k = 7
// #output: [note] k+1 = 8
// #output: [note] k+1 = 8
// #output: [note] just text
import std.io;
import std.core.fmt;

const Color = enum { red, green };
const E = error{bad};

const Point = struct {
    x: i32,
    y: i32,

    pub fn format(self: Point, w: io.Writer, spec: fmt.Spec) io.Error!void {
        _ = spec;
        w.print($"({self.x}, {self.y})") catch |cause| return cause;
    }
};

// 写进定长缓冲的 Writer
const Buffer = struct {
    bytes: [64]u8 = undefined,
    len: usize = 0,

    pub fn write(self: *Buffer, data: []const u8) io.Error!void {
        if (self.bytes.len - self.len < data.len) return error.write_failed;
        for b, i in data, [0..) { self.bytes[self.len + i] = b; }
        self.len += data.len;
    }

    fn text(self: *const Buffer) []const u8 {
        return self.bytes[0..self.len];
    }
};

fn fail() E!void {
    return error.bad;
}

fn get(ok: bool) E!u32 {
    if (!ok) return error.bad;
    return 7;
}

fn show(ok: bool) E!void {
    io.print($"a {get(ok) catch |cause| return cause} b ");
}

pub fn main() void {
    const n: u32 = 42;
    const avg: f64 = 3.14159;
    const name: []const u8 = "basalt";
    io.print($"共 {n} 项，平均 {avg:.2}，{name}\n[{n:>6}] [{n:<6}] [{n:^6}] [{n:06}] [{n:x}] [{n:#>5X}] [{-7:+}] [{5:+}] [{avg}] [{n > 1}]\n");
    const s: []const u8 = "abc";
    io.print($"[{s[0..2]:<5}] [{s[0..2]:>4}] [{s}] [{s:.0}x] {{x}} {"q"}\n");
    const max: u64 = 0xffffffffffffffff;
    const min: i64 = -9223372036854775807 - 1;
    const zero: f64 = 0;
    io.print($"big: {max} {min} {1e20} {1e21} {-0.5} {zero / zero} {1 / zero}\n");
    // 128 位的整数（另一条路，格式说明一样）
    const umax: u128 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF;
    const imin: i128 = -0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF - 1;
    const ff: u128 = 255;
    const high: u128 = (1 as u128) << 64;
    io.print($"wide: {umax} {imin} [{ff:5x}] 0x{high >> 64:x}_{high & 0xFFFFFFFFFFFFFFFF:016x}\n");
    const pi: f32 = 3.14;
    const tiny: f32 = 1e-7;
    io.print($"float: {pi} {0.1} {pi:.3} {tiny}\n");
    const c: Color = .green;
    if (fail()) |_| {} else |e| io.print($"enum: {c} error: {e}\n");
    const p = Point{ .x = 1, .y = -2 };
    io.print($"point: {p}\n");
    var buf = Buffer{};
    var w = &buf as io.Writer;
    const ok = if (w.print($"n={7}")) |_| true else |_| false;
    io.print($"buffer: {buf.text()} ok={ok}\n");
    const opt: ?u32 = null;
    io.print($"holes: {opt orelse 5} ");
    show(true) catch {};
    if (show(false)) |_| {} else |e| io.print($"err {e}\n");
    io.println("plain");
    // fn 把收到的 fmt.Interp 原样交给别的（同一个模块的、std 的）：洞在最初的调用处算，每次展开算一次
    const k: u32 = 7;
    note($"k = {k}");
    twice($"k+1 = {k + 1}");
    note("just text");
}

fn note(s: fmt.Interp) void {
    io.print("[note] ");
    io.println(s); // std 的 fn：别的模块
}

fn twice(s: fmt.Interp) void {
    note(s); // 两层
    note(s);
}
