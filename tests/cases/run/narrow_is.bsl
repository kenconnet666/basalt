// is not 也缩小（同 is 的反过来）；缩小了的再问 is、和 null 比，问的是整个联合（syntax.md 第 7 节）
// #output: 4 1 no 7
// #output: 1 true none
fn kind(v: u8 | bool | []const u8) usize {
    if (v is u8) return 1;
    if (v is not []const u8 and v is not bool) return 0;
    if (v is bool) return 1;
    return v.len; // 只剩 []const u8
}

fn both(v: u8 | bool) []const u8 {
    if (v is not u8 and !(v is not bool)) return if (v) "yes" else "no"; // 到这里是 bool
    return "number";
}

fn next(v: u8 | null) u8 {
    if (v != null and !(v == null)) return v + 1;
    return 0;
}

fn again(v: u8 | bool) u8 {
    if (v is u8) {
        if (v is bool) return 100; // 走不到：问的还是整个联合
        if (v is u8 n) return n + v;
    }
    return 1;
}

pub fn main() void {
    io.println($"{kind("four")} {kind(true)} {both(false)} {next(6)}");
    io.println($"{again(true)} {again(4) == 8} {if (next(null) == 0) "none" else "some"}");
}

import std.io;
