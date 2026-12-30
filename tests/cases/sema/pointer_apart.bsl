// 两个 [*]T 相减要是同一种元素；*T 不能减；io.buffered 说该写什么
import std.io;

fn f(a: [*]u32, b: [*]u8, c: *u32, d: *u32, n: i32) void {
    _ = a - b; // #error(S002): a [*]T moves by an unsigned integer (usize), found [*]u8
    _ = a - n; // #error(S002): a [*]T moves by an unsigned integer (usize), found i32
    _ = c - d; // #error(S002): '-' needs
    const out = io.buffered(io.stdout()); // #error(S012): 'var out = io.BufferedWriter.init(w, &buf)'
    _ = out;
}

pub fn main() void { _ = f; }
