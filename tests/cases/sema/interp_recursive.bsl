// 收 fmt.Interp 的函数在调用处展开：自己调自己（直接的、经过别人的）展不完，报错；重复的那部分收写好的文字就行
import std.core.fmt;
import std.core.mem;
import std.io;

fn down(m: fmt.Interp, n: u32) void {
    if (n == 0) return;
    io.println($"{m} {n}");
    down(m, n - 1); // #error(S019): 'down' can't be pasted here: it calls itself, and what takes a fmt.Interp is written out where it's called
}

fn round(m: fmt.Interp) void { square($"({m})"); } // #error(S019): it calls itself (through 'round')
fn square(m: fmt.Interp) void { round($"[{m}]"); } // #error(S019): it calls itself (through 'square')

fn all(a: mem.Allocator, m: fmt.Interp, n: u32) void {
    const text = fmt.alloc_print(a, m);
    defer mem.free(a, text);
    again(text, n);
}

fn again(text: []const u8, n: u32) void {
    if (n == 0) return;
    io.println($"{text} {n}");
    again(text, n - 1);
}

fn half(n: u32) void {
    io.println($"{n} file{if (n != 1) $"s of {n}"}"); // #error(S002): 'if' used as a value needs an 'else'
}

pub fn main() void {
    all(mem.c_allocator(), $"x", 3);
    half(2);
}
