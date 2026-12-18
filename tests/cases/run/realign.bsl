// 超过 16 字节对齐的局部变量和聚合值：帧重新对齐（自己的后端：and rsp、槽按 rsp 算、存的寄存器 push；Windows 上帧寄存器在分配以后）。
// 地址都对齐、栈上传进来的参数读得对、递归穿过这样的帧也对
// #output: aligned true true true
// #output: args 36 4096
// #output: deep 55 true
import std.io;

@align(64)
const Line = struct { v: [8]u64 };

@align(32)
const Half = struct { a: u64, b: u64 };

fn fill(seed: u64) Line {
    var l: Line = undefined;
    for i in [0..8) { l.v[i] = seed + i; }
    return l;
}

fn sum(l: Line) u64 {
    var s: u64 = 0;
    for x in l.v { s += x; }
    return s;
}

// 8 个参数：后面几个在栈上（Windows 4 个以后、Linux 6 个以后）
fn many(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, h: u64) u64 {
    var line = fill(a);
    const p = #int_from_ptr(&line);
    if (p % 64 != 0) return 0;
    return b + c + d + e + f + g + h + (sum(line) - 8 * a - 28) + 8;
}

// 递归：每层一个 64 对齐的局部变量，和几个跨调用活着的值（分到被调用方保存的寄存器、push 存）
fn deep(n: u64, acc: u64) u64 {
    var line = fill(n);
    const x = n * 3;
    const y = acc + 1;
    if (n == 0) return acc;
    const r = deep(n - 1, acc + n);
    if (#int_from_ptr(&line) % 64 != 0) return 0;
    return r + (x - 3 * n) + (y - acc - 1) + (sum(line) - sum(fill(n)));
}

pub fn main() void {
    var a = fill(1);
    var h = Half{ .a = 1, .b = 2 };
    const big = [_]Line{ fill(0), fill(8) };
    io.println($"aligned {#int_from_ptr(&a) % 64 == 0} {#int_from_ptr(&h) % 32 == 0} {sum(a) + h.a + h.b + sum(big[1]) == 36 + 3 + 92}");
    io.println($"args {many(1, 2, 3, 4, 5, 6, 7, 1)} {many(1, 2, 3, 4, 5, 6, 7, 4060) + 1}");
    io.println($"deep {deep(10, 0)} {deep(3, 0) == 6}");
}
