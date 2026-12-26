// 类型参数的参数有默认值（args: $A = .{}）：不给时 $A 是默认值的类型（syntax.md 第 12 节）
// #output: hi
// #output: 3
// #output: 7 7
// #output: 5
import std.io;

fn call(f: $F, args: $A = .{}) void {
    #call(f, args);
}

fn both(a: $T, b: $U = 7 as i32) void {
    io.println($"{a} {b}");
}

fn hello() void {
    io.println("hi");
}

fn show(n: i32) void {
    io.println($"{n}");
}

pub fn main() void {
    call(hello);
    call(show, .{3 as i32});
    both(7 as u8);
    var n: i32 = 0;
    call(|| => { n = 5; });
    io.println($"{n}");
}
