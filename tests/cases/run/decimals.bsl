// 内建的十进制 d64 … d512（syntax.md 第 2 节，数的类型 ③）：字面量精确落地，运算符、比较、转换、插值调 std.core.decimal；
// 规矩照 C# 的 decimal（加减取大的小数位数、乘法精确、除法精确时取最短不然占满有效数字），比较按值
// #stage0: skip C++ 版的第 0 级不认 d64 这些
// #output: price 12.5 total 37.5 tax 3.000 sum 40.50 cmp true true false -12.5
// #output: div 3.3333333333333333 0.25 2 0.333333333333333333333333333333333333
// #output: convert 12.5 37 0.1 -3 4 12.5 128
// #output: checked true 37.5 min 3.000 max 37.5 same-hash true
// #output: wide 123456789012345678901234567890.123456789 0.0000000000000000000000000000000000000000000000000001
// #output: comptime 25.0 rem -1.5 keys 1 2
import std.core.io;
import std.core.mem;
import std.core.collections.{HashMap};

const Line = struct { name: []const u8, price: d64, qty: u32 };

fn line_total(l: Line) d64 {
    return l.price * l.qty; // u32 隐式变成 d64（系数 56 位装得下）
}

pub fn main() void {
    const price: d64 = 12.50;
    const total = line_total(.{ .name = "pen", .price, .qty = 3 });
    const tax = total * 0.08;
    io.println($"price {price} total {total} tax {tax} sum {total + tax:.2} cmp {price > 12} {price == 12.5} {price != 12.5} {-price}");
    const ten: d64 = 10;
    io.println($"div {ten / 3} {(1 as d64) / 4} {(6.00 as d64) / 3} {1 / (3 as d128)}");
    const big: i64 = -3;
    const f: f64 = 0.1;
    io.println($"convert {price as f64} {total as i32} {f as d64} {big as d64} {(3.5 as d64) as i64 + 1} {#abs(-price)} {#bits(d128)}");
    const huge: d64 = 9999999999999999;
    const h1 = #hash(price);
    const h2 = #hash(price * 1.00); // 12.5000：值一样，哈希一样
    io.println($"checked {#checked_mul(huge, ten) == null} {#checked_add(total, 0) orelse 0} min {#min(total, tax)} max {#max(total, tax)} same-hash {h1 == h2}");
    const w: d256 = 123456789012345678901234567890.123456789;
    const tiny: d512 = 1e-52;
    io.println($"wide {w} {tiny}");
    const c = comptime (price * 2); // 编译期跑 std.core.decimal
    const a = mem.c_allocator();
    var m: HashMap(d64, u32) = .{}; // 键按值比、按值哈希：12.5 和 12.5000 是同一个键
    defer m.deinit(a);
    m.put(a, price, 1).!;
    m.put(a, price * 1.00, 2).!;
    io.println($"comptime {c} rem {(-7.5 as d64) % 2} keys {m.count} {m.get(12.5) orelse 0}");
}
