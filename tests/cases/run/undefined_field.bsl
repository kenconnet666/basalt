// #output: ok 1 2
// 字面量里写着 undefined 的字段：debug 档同整个变量一样填 0xAA（以前留着栈上的旧字节）；别的字段照写
import builtin;
import std.io;

const Box = struct { n: u32, tag: u8, bytes: [2]u8, id: u16, big: [5000]u8 };

fn made(n: u32) Box {
    return .{ .n, .tag = undefined, .bytes = undefined, .id = undefined, .big = undefined };
}

pub fn main() void {
    var b = made(1);
    const p = &b as *const volatile Box;
    const filled = builtin.mode != .debug
        or p.tag == 0xaa and p.bytes[0] == 0xaa and p.bytes[1] == 0xaa and p.id == 0xaaaa;
    b = made(2);
    io.println($"{if (filled) "ok" else "stale"} 1 {b.n}");
}
