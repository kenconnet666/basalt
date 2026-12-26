// if / switch 当值、lambda 的几个 return：几支的类型合成一个（syntax.md 第 9 节）——[]u8 和 []const u8 是 []const u8，同符号的整数、小数取宽的，
// 有一支是 null 就是可选；先后不影响（以前 switch、串着的 else if 照第一支定，后面装不下的就报错）
// #output: x0 x0 x0 1 none none 1.5 a lit
// #output: lit lit lit 300 1 1 2.5 lit lit
// #output: z none lit 70000 7 6 3 bb lit
// #output: u32 ?u32 ?u64 f64 []const u8
import std.io;
import std.core.fmt;
import std.core.mem;

const Kind = enum { a, b, c, d };

fn call(f: Fn(bool) $R) R {
    return f(true);
}

fn text(a: mem.Allocator, n: u32, k: Kind) void {
    const lit: []const u8 = "lit";
    const in_switch = switch (n) { 0 => fmt.alloc_print(a, $"x{n}"), 1 => lit, else => "z" };
    const in_chain = if (n == 0) fmt.alloc_print(a, $"x{n}") else if (n == 1) lit else null;
    const long = if (n == 0) fmt.alloc_print(a, $"x{n}")
        else if (n == 1) lit
        else switch (n) { 2 => "two", else => lit };
    const wide = switch (k) { .a => 1 as u8, .b => 300 as u16, .c => 2, .d => 70000 as u32 };
    const maybe = switch (k) { .a => null, .b => 1 as u32, .c => null, .d => 7 };
    const deep = switch (k) { .a => null, .b => 1 as u32, .c => 0, .d => if (n == 0) 5 as u64 else 6 };
    const real = switch (k) { .a => 1.5 as f32, .b => 2.5 as f64, .c => return, .d => 3 };
    const ended = switch (n) { 0 => "a", 1 => lit, else => "bb" }; // 字面量的 [:0]const u8 和 []const u8
    const got = call(|on| => { if (on) return lit; return fmt.alloc_print(a, $"m{n}"); });
    io.println(
        $"{in_switch} {in_chain ?? "none"} {long} {wide} {if (maybe) |v| fmt.alloc_print(a, $"{v}") else "none"} {if (deep) |v| fmt.alloc_print(a, $"{v}") else "none"} {real} {ended} {got}"
    );
    if (k == .d)
        io.println(
            $"{#type_name(#TypeOf(wide))} {#type_name(#TypeOf(maybe))} {#type_name(#TypeOf(deep))} {#type_name(#TypeOf(real))} {#type_name(#TypeOf(in_switch))}"
        );
}

pub fn main() void {
    const a = mem.c_allocator();
    text(a, 0, .a);
    text(a, 1, .b);
    text(a, 3, .d);
}
