// #output: none zero zero z | 1 1 1 1 | 7 9 null 3
// 左边是可写的切片、右边是 if / switch 选出来的文字：合成只读的（以前要右边也是可写的）
import std.core.fmt;
import std.core.mem;
import std.io;

fn maybe(a: mem.Allocator, n: i32) ?[]u8 {
    return if (n > 0) fmt.alloc_print(a, $"{n}") else null;
}

fn four(w: io.Writer, a: []const u8, b: []const u8, c: []const u8, d: []const u8) !void {
    try w.print($"{a} {b} {c} {d}");
}

pub fn main() !void {
    const a = mem.c_allocator();
    const w = io.stdout();
    for n in [0..2) {
        const r = maybe(a, n as i32);
        defer if (r) |x| mem.free(a, x);
        const s = r ?? if (n == 0) "zero" else "more";
        try four(w, r ?? "none", r ?? if (n == 0) "zero" else "more", s, r ?? switch (n) { 0 => "z", else => "m" });
        try w.write(" | ");
    }
    const small: ?u8 = null;
    const on = maybe(a, 0) == null;
    const x = small ?? if (on) 7 else 8; // 字面量照左边的类型落
    const y: u8 = small ?? if (on) x + 2 else 0;
    const z = small ?? if (on) null else 1; // 有一支是 null：还是可空的
    const k = small ?? switch (x) { 7 => 3, else => x };
    try w.print($"{x} {y} {z:?} {k}\n");
}
