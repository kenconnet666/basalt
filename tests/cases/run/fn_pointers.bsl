// #output: 104 111 117 / 3 3 / 41
// #output: 7 2.5 basalt
// #release
// 函数指针的几样：函数名直接 as 成别的样子的（C 里放函数的表）、带 ... 的（C 的变参函数）；
// 常量里 "…".* 接上补的 0、全局的初值里“数组的地址 + 常数”（翻 SQLite 时撞上的，2026-12-30）
// #not: wasm32（没有 C 库；函数表里按类型认，换了样子的指针调不了）
import std.io;

extern fn printf(format: [*:0]const u8, ...) i32;
extern fn fflush(file: ?*anyopaque) i32;

const Entry = struct { name: [7]u8, call: ?*fn () void = null };
fn next(a: i32) i32 { return a + 1; }

const table = [_]Entry{
    Entry{ .name = "hour".* ++ #zero([3]u8), .call = next as *fn () void },
    Entry{ .name = "day".* ++ #zero([4]u8) }
};
const bytes = [_]u8{ 1, 2, 3, 4 };
var middle: ?[*]const u8 = (&bytes as [*]const u8) + 2;

const Api = struct { print: ?*fn ([*:0]const u8, ...) i32 };

pub fn main() void {
    const e = &table[0];
    io.println($"{e.name[0]} {e.name[1]} {e.name[2]} / {middle.![0]} {(&bytes[2]).*} / {(e.call.! as *fn (i32) i32)(40)}");
    const api = Api{ .print = printf };
    _ = api.print.!("%d %.1f %s\n", 7 as i32, 2.5 as f32, "basalt" as [*:0]const u8); // f32 照 C 的规矩提成 double
    _ = fflush(null);
}
