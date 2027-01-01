// #output: 2 b|3 9 1|ab
// const x = comptime …：切它的一段切的是一份常量（同 &x），能带出函数（2026-12-31，写 json.Skip 时撞出来的）
import std.io;

fn squares(n: usize) [4]u32 {
    var out: [4]u32 = undefined;
    for *x, i in &out, [0..) { x.* = if (i < n) (i * i) as u32 else 0; }
    return out;
}

fn names() []const []const u8 {
    const all = comptime [_][]const u8{ "a", "b", "c" };
    return all[0..2];
}

fn some(hi: usize) []const u32 {
    const all = comptime squares(4);
    return all[1..hi];
}

fn word() []const u8 {
    const w = comptime [_]u8{ 'a', 'b', 'c' };
    return w[0..^1];
}

pub fn main() void {
    const s = some(4);
    io.println($"{names().len} {names()[1]}|{s.len} {s[2]} {s[0]}|{word()}");
}
