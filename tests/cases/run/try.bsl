// try：出错就交给调用方（= catch |err| return err），成功拿到值
// #output: ok 6
// #output: failed bad
// #output: union ok 6
// #output: union failed bad
// #output: cleanup: e d
// #output: void ok
import std.io;

const Bad = enum { bad };

fn leaf(x: u32) anyerror!u32 {
    if (x == 0) return error.bad;
    return x;
}

fn mid(x: u32) anyerror!u32 {
    const v = try leaf(x);
    return v * 2;
}

fn uleaf(x: u32) u32 | !Bad {
    if (x == 0) return error.bad;
    return x;
}

fn umid(x: u32) u32 | !Bad {
    return (try uleaf(x)) * 2;
}

fn cleanup(x: u32) anyerror!void {
    defer io.println(" d");
    errdefer io.print(" e");
    _ = try leaf(x);
}

fn nothing(x: u32) anyerror!void {
    try check_only(x);
    return;
}

fn check_only(x: u32) anyerror!void {
    if (x == 0) return error.bad;
}

fn show_mid() void {
    _ = mid(0) catch |e| {
        io.println($"failed {#error_name(e)}");
        return;
    };
}

fn show_umid() void {
    _ = umid(0) catch |e| {
        io.println($"union failed {#error_name(e)}");
        return;
    };
}

pub fn main() void {
    const a = mid(3) catch 0;
    io.println($"ok {a}");
    show_mid();
    const b = umid(3) catch 0;
    io.println($"union ok {b}");
    show_umid();
    io.print("cleanup:");
    cleanup(0) catch {};
    nothing(1) catch return;
    io.println("void ok");
}
