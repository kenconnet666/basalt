// 以 0 结尾的指针和切片（syntax.md 第 8 节、第 17.2 节）：[*:0]T / [:0]T 和 [*]T / []T 表示一样，
// 去掉结束符、加 const 不用写 as，加上结束符要写 as（自己保证）；字面量本来就以 0 结尾
// #output: lit 5 5 hello
// #output: z 3 3 abc [*:0]u8 [:0]const u8
// #output: back 3 xyz
// #output: pass 4 4
// #output: same true true true false
import std.io;
import std.core.mem;
import std.core.c;

extern fn strlen(s: [*:0]const u8) usize;
extern fn strcmp(a: [*:0]const u8, b: [*:0]const u8) i32;

fn plain(s: []const u8) usize { // [:0]const u8 交给普通的切片：不用写 as
    return s.len;
}

fn takes_z(s: [:0]const u8) usize {
    return strlen(s.ptr); // .ptr 是 [*:0]const u8
}

pub fn main() !void {
    const lit: [:0]const u8 = "hello";
    io.println($"lit {strlen("hello")} {lit.len} {lit}");
    const a = mem.c_allocator();
    const z = c.dupe_z(a, "abc");
    defer c.free_z(a, z);
    io.println($"z {z.len} {strlen(z.ptr)} {z} {#TypeOf(z.ptr)} {#TypeOf(c.span(z.ptr))}");
    var raw: [4]u8 = .{ 'x', 'y', 'z', 0 };
    const p = &raw as [*]u8 as [*:0]u8; // 加上结束符：自己保证有 0
    const back = c.span(p);
    io.println($"back {back.len} {back}");
    io.println($"pass {plain(c.span("four"))} {takes_z("four")}");
    // 带结尾 0 的切片和普通的切片比：哪边在左都行（两边变成装得下它们的那种）
    const text: []const u8 = "abc";
    var buf = [_]u8{ 'a', 'b', 'c' };
    const loose: []u8 = &buf;
    io.println($"same {z == text} {text == z} {z == loose} {c.span(p) == text}");
    if (strcmp("a", "a") != 0) return error.bad;
}
