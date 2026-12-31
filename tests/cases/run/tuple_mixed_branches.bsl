// 元组字面量的一格里 if / switch 几支是不同的结构体、文字、null：这一格是 A | B | null，取出来还是那一支的值
// #output: a1 a1 a1 - b2 | b b text b - | b C - C a3 |
import std.io;

const A = struct { x: i32 };
const B = struct { s: []const u8 };
const C = struct { ok: bool };

fn show(x: $T) void {
    if (T == A) io.print($"a{x.x} ")
    else if (T == B) io.print($"{x.s} ")
    else if (T == C) io.print($"C ")
    else if (T == []const u8) io.print($"{x} ")
    else for f in #fields(T) {
        if (#tag_name(x) != f.name) continue;
        if (comptime f.type == void) io.print($"- ") else show(#field(x, f.name));
    }
}

fn all(xs: $T) void {
    for f in #fields(T) { show(#field(xs, f.name)); }
    io.print($"| ");
}

fn odd(n: u32) ?i32 { return if (n % 2 == 1) n as i32 + 2 else null; }

pub fn main() void {
    for n in [0 as u32..3) {
        all(.{
            if (n == 0) A{ .x = 1 } else B{ .s = "b" },
            if (n == 0) A{ .x = 1 } else if (n == 1) B{ .s = "b" } else C{ .ok = true },
            if (n == 0) A{ .x = 1 } else if (n == 1) "text" else null,
            if (n == 0) null else if (n == 1) B{ .s = "b" } else C{ .ok = false },
            switch (n) { 0 => B{ .s = "b2" }, 1 => null, else => if (odd(n + 1)) |v| A{ .x = v - 2 } else C{ .ok = true } },
        });
    }
}
