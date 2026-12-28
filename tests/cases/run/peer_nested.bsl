// else if 那支里又套着一个 if / switch：前一支的类型到里面也只是提示，几支合成 []const u8（2026-12-28）
// #exit: 0
// #output: x s a z q
// #output: x s a z q
import std.io;
import std.core.mem;

fn by_if(a: mem.Allocator, c: u32, s: []const u8) []const u8 {
    const v = if (c == 0) mem.dupe(a, u8, "x") else if (c < 9) (if (c == 1) s else if (c == 2) "a" else "z") else "q";
    return v;
}

fn by_switch(a: mem.Allocator, c: u32, s: []const u8) []const u8 {
    const v = if (c == 0) mem.dupe(a, u8, "x") else if (c < 9) switch (c) { 1 => s, 2 => "a", else => "z" } else "q";
    return v;
}

pub fn main() void {
    const a = mem.c_allocator();
    io.println($"{by_if(a, 0, "s")} {by_if(a, 1, "s")} {by_if(a, 2, "s")} {by_if(a, 3, "s")} {by_if(a, 9, "s")}");
    io.println($"{by_switch(a, 0, "s")} {by_switch(a, 1, "s")} {by_switch(a, 2, "s")} {by_switch(a, 3, "s")} {by_switch(a, 9, "s")}");
}
