// 编译期通过函数指针调用具名函数（结构体里的 *const fn 字段）；闭包（捕获变量的 Fn）不行
// #output: 42 7
import std.io;

fn double(x: i32) i32 {
    return x * 2;
}

fn seven() i32 {
    return 7;
}

const Op = struct { f: *const fn (i32) i32, g: *const fn () i32 };

fn run(op: Op, x: i32) i32 {
    return op.f(x);
}

const via_field: i32 = comptime run(.{ .f = double, .g = seven }, 21);
const via_call: i32 = comptime (Op{ .f = double, .g = seven }).g();

pub fn main() void {
    io.println($"{via_field} {via_call}");
}
