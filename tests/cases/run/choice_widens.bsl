// #output: 7 9 abc lit 5 mut -3 2.5 ui none
// #release
// 几种之一收一个能自己加宽的：只有一种装得下时落在它上面（2026-12-30）
import std.io;

const Key = i64 | []const u8;
const Attrs = struct { key: ?Key = null };

fn show(a: Attrs) void {
    const k = a.key ?? {
        io.print("none");
        return;
    };
    switch (k) { i64 => |n| io.print($"{n} "), []const u8 => |s| io.print($"{s} ") }
}

fn number(x: f64 | bool) void {
    if (x is f64 v) io.print($"{v} ");
}

fn id_of(x: u64 | i64) []const u8 { return if (x is u64) "u" else "i"; }

pub fn main() void {
    const id: u32 = 7;
    const small: i8 = -3;
    const half: f32 = 2.5;
    var buf = [_]u8{ 'm', 'u', 't' };
    const text: []u8 = &buf;
    show(.{ .key = id });
    show(.{ .key = 9 as i64 });
    show(.{ .key = "abc"[0..] });
    show(.{ .key = "lit" });
    show(.{ .key = 5 });
    show(.{ .key = text });
    show(.{ .key = small });
    number(half);
    io.print($"{id_of(id)}{id_of(small)} ");
    show(.{});
    io.println("");
}
