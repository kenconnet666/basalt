// 编译器的内建和饱和运算（syntax.md 第 2.1、2.2、5.2、11 节）
// #output: size: 8 4 true
// #output: sat: 255 0 127 -128 200 2147483647 -2147483648
// #output: checked: none 30
// #output: hash: same diff same
// #output: trunc: 52 ptr ok likely
// #output: bits: 3 28 4 64 1 8
// #output: minmax: -2 9 1.5 200
// #output: minmax const: 16 true 3
// #output: minmax if: 48 0.5
// #output: builtin: true true true
// #output: bit_cast: 3fc00000 3f800000 2 1.5
// #output: layout: true true true 5 5 32
// #output: src: 30 where_am_i true
// #output: math: 1.4142 3 -3 -2 3 7.00 1.5 2.0 -2 2.5
import std.io;
import builtin;

// #size_of 在 C 里是 sizeof；编译期（comptime、数组的长度）按 C 的布局算，两边要一样
const P = struct { a: u8, b: u32, c: u64 };
const Big = struct { p: ?P, e: !u16, s: []const u8, arr: [3]u16 };
const U = union(enum) { i: i64, f: f32, none };
@layout(.packed) const Packed = struct { a: u8, b: u32 };
const Pair = struct { x: f32, y: f32 };

const one_bits = comptime #bit_cast(u32, 1.0 as f32);
const buf_len = comptime #size_of(P) * 2;

fn where_am_i() builtin.Src {
    return #src();
}

pub fn main() void {
    io.println($"size: {#size_of(u64)} {#align_of(f32)} {#size_of([]u8) == 2 * #size_of(usize)}"); // 切片是两个字

    var x: u8 = 250;
    x +|= 10;
    const y: u8 = (5 as u8) -| 10;
    const z: i8 = (100 as i8) +| 100;
    const w: i8 = (-100 as i8) -| 100;
    const m: u8 = (20 as u8) *| 10;
    const s: i32 = (1 as i32) <<| (40 as u32);
    const t: i32 = (-3 as i32) <<| (31 as u32);
    io.println($"sat: {x} {y} {z} {w} {m} {s} {t}");

    io.print("checked: ");
    if (#checked_add(250 as u8, 10)) |v| io.print($"{v}") else io.print("none");
    io.print(" ");
    if (#checked_mul(5 as i32, 6)) |v| io.print($"{v}") else io.print("none");
    io.println("");

    io.print("hash: ");
    const word: []const u8 = "abc";
    io.print(if (#hash(word) == #hash("abc")) "same" else "diff");
    io.print(" ");
    io.print(if (#hash(1 as u32) == #hash(2 as u32)) "same" else "diff");
    io.print(" ");
    io.print(if (#hash(0.0 as f64) == #hash(-0.0 as f64)) "same" else "diff");
    io.println("");

    io.print($"trunc: {#trunc(u8, 0x1234 as u32)}");
    const p = &x;
    const q = #ptr_from_int(*u8, #int_from_ptr(p));
    io.print(if (q == p) " ptr ok" else " ptr bad");
    if (#likely(x > 1)) io.print(" likely");
    io.println("");

    io.println($"bits: {#ctz(8 as u32)} {#clz(9 as u32)} {#pop_count(0xf0 as u8)} {#ctz(0 as u64)} {#clz(0x7f as u8)} {#pop_count(-1 as i8)}");

    io.println($"minmax: {#min(-2 as i32, 5)} {#max(y, 9)} {#min(1.5 as f64, 2.5)} {#max(m, 7)}");
    // 两边都是常数：编译期算出来，结果还是没定类型的常数（能当 #Vector 的长度）
    const scan = #max(16, #min(8, 4));
    const Wide = #Vector(#max(4, #lanes(u8)), u8);
    io.println($"minmax const: {#max(scan, 2) as u32} {#size_of(Wide) == #max(4, #lanes(u8))} {#min(3, 7) as u8}");
    // 几支都是字面量的 if 照另一边的类型落，写在哪边都行
    io.println($"minmax if: {#min(x, if (m > 0) 48 else 96)} {#max(if (m > 0) 0.5 else if (m < 0) 1 else 2, 0.25 as f32)}");
    io.println($"builtin: {builtin.arch.len != 0} {#tag_name(builtin.os).len != 0} {comptime builtin.libc.len != 0}"); // 编译期常量（import builtin；架构是名字、系统按 #tag_name 看：别的架构、系统也是 true）

    const f: f32 = 1.5;
    const back = #bit_cast(Pair, #bit_cast(u64, Pair{ .x = 1.5, .y = 2 }));
    io.println($"bit_cast: {#bit_cast(u32, f):x} {one_bits:x} {back.y} {back.x}");
    var buf: [buf_len]u8 = undefined;
    buf[0] = 1;
    io.println($"layout: {#size_of(Big) == comptime #size_of(Big)} {comptime #align_of(Big) == #align_of(u64)} {#size_of(U) == comptime #size_of(U)} {#size_of(Packed)} {comptime #size_of(Packed)} {buf.len}"); // 编译期和运行时一样（大小随目标）
    const here = where_am_i();
    io.println($"src: {here.line} {here.func} {here.file.len > 0}");
    // 浮点的数学内建：运行时和编译期算的一样
    var fx: f64 = 2.0;
    const fy: f32 = -2.5;
    const ct = comptime #fma(2.0, 3.0, 1.0);
    io.println($"math: {#sqrt(fx):.4} {#ceil(2.5)} {#floor(fy)} {#trunc(fy)} {#round(2.5)} {ct:.2} {#fma(fx, 0.5, 0.5)} {comptime #sqrt(4.0):.1} {#round(-1.5)} {#sqrt(6.25 as f32)}");
    fx += 1;
}
