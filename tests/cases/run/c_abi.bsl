// C 的调用约定（syntax.md 第 17 节）：extern fn 按 clang 算的传法调——结构体按值返回（lldiv_t 是 16 个字节：SysV 放两个寄存器、
// Win64 走 sret；div_t 是 8 个字节，放一个寄存器）、变参（浮点提升成 double、小整数提升成 int、字面量给 %s）
// #output: div 3 1
// #output: lldiv 33333333333 1
// #output: fmt 7 2.5 -3 hi x
// #output: abs 5 len 3
import std.core.io;

const Div = struct { quot: i32, rem: i32 };
const LongDiv = struct { quot: i64, rem: i64 };

extern fn div(a: i32, b: i32) Div;
extern fn lldiv(a: i64, b: i64) LongDiv;
extern fn snprintf(buf: [*]u8, n: usize, fmt: [*]const u8, ...) i32;
extern fn abs(x: i32) i32;
extern fn strlen(s: [*]const u8) usize;

pub fn main() void {
    const d = div(7, 2);
    io.println($"div {d.quot} {d.rem}");
    const l = lldiv(100000000000, 3);
    io.println($"lldiv {l.quot} {l.rem}");
    var buf: [64]u8 = undefined;
    const small: i8 = -3;
    const f: f32 = 2.5;
    const n = snprintf(&buf, 64, "%d %.1f %d %s %c", 7 as i32, f, small, "hi", 'x' as i32);
    io.println($"fmt {buf[0..(n as usize)]}");
    io.println($"abs {abs(-5)} len {strlen("abc")}");
}
