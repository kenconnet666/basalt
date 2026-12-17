// !T 返回类型和 throw（errors.md）：throw 带着错误离开，try 传给上层，errdefer 生效
// #output: ok 4
// #output: caught empty
// #output: caught too_big
// #output: cleanup u
// #output: done
import std.io;

fn parse(x: u32) !u32 {
    if (x == 0) throw error.empty;
    if (x > 9) throw error.too_big;
    return x;
}

fn double(x: u32) !u32 {
    const v = try parse(x);
    return v * 2;
}

fn show(x: u32) void {
    const v = double(x) catch |e| {
        io.println($"caught {#error_name(e)}");
        return;
    };
    io.println($"ok {v}");
}

fn guarded(x: u32) !void {
    errdefer io.println("cleanup u");
    _ = try parse(x);
}

pub fn main() !void {
    show(2);
    show(0);
    show(10);
    guarded(0) catch {};
    try guarded(1);
    io.println("done");
}
