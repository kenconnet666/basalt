// ?T 上的 .!：有值取出来，没有就停（两档都查）
// #exit: 101
// #output: 3
// #output: panic: unwrapped an empty optional ('.!')
import std.io;

fn find(x: u32) ?u32 {
    if (x == 0) return null;
    return x;
}

const c = comptime find(2).!;

pub fn main() void {
    io.println($"{find(1).! + c}");
    _ = find(0).!;
}
