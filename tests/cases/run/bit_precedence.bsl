// 位运算的优先级（syntax.md 第 6.4 节）：& 比 ^ 紧、^ 比 | 紧，都比 ?? 和比较紧、比移位和加减松；不写括号也和 C、Rust 一个意思（比较那条 C 不一样）
// #output: replace: 0xa5 0xa5
// #output: mixed: 7 6 7
// #output: shift: 0x1234 14
// #output: compare: true true
// #output: else: 6 9 3
// #output: comptime: 0xa5 7
import std.io;

fn replace(x: u32, mask: u32, v: u32) u32 {
    return x & ~mask | v & mask;
}

const at_comptime = comptime replace(0xa0, 0x0f, 0x75);

fn maybe(v: ?u32, other: u32, bit: u32) u32 {
    return v ?? other | bit;
}

fn fails(yes: bool) !u32 {
    return if (yes) error.no else 3;
}

pub fn main() void {
    io.println($"replace: 0x{replace(0xa0, 0x0f, 0x75):x} 0x{(0xa0 as u32 & ~(0x0f as u32)) | (0x75 as u32 & 0x0f):x}");
    var a: u32 = 5;
    var b: u32 = 3;
    var c: u32 = 6;
    _ = .{ &a, &b, &c };
    io.println($"mixed: {a | b & c} {a ^ b & c ^ 1} {a & b ^ c & 2 | a & 4}");
    var hi: u32 = 0x12;
    var lo: u32 = 0x1234;
    _ = .{ &hi, &lo };
    io.println($"shift: 0x{hi << 8 | lo & 0xff:x} {1 + a & 6 | b + 5}");
    io.println($"compare: {a & 4 != 0} {a | b & 1 == 5}");
    io.println($"else: {maybe(6, 8, 1)} {maybe(null, 8, 1)} {fails(false) catch 8 | 1}");
    io.println($"comptime: 0x{at_comptime:x} {comptime 5 | 3 & 6}");
}
