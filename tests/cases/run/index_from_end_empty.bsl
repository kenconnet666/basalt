// 空的切片上 xs[^1]：说下标越界（原来按“长度 - 1”的减法报成 integer overflow）
// #exit: 101
// #output: panic: index ^1 is out of bounds for length 0
import std.io;
import std.core.collections.{List};
import std.core.mem;

fn last(xs: []const i32) i32 {
    return xs[^1];
}

pub fn main() void {
    var xs = List(i32).init(mem.c_allocator());
    defer xs.deinit();
    xs.push(7);
    io.println($"{last(xs.items)} {xs.items[^1..].len}");
    _ = xs.pop();
    io.println($"{last(xs.items)}");
}
