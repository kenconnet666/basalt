// try：出错就交给调用方（= catch |err| return err），成功拿到值
// #output: ok 6
// #output: failed bad
// #output: cleanup: e d
// #output: void ok
// #output: void call 1
import std.io;

fn leaf(x: u32) !u32 {
    if (x == 0) return error.bad;
    return x;
}

fn mid(x: u32) !u32 {
    const v = try leaf(x);
    return v * 2;
}

fn cleanup(x: u32) !void {
    defer io.println(" d");
    errdefer io.print(" e");
    _ = try leaf(x);
}

fn nothing(x: u32) !void {
    try check_only(x);
    return;
}

fn record(n: *u32) void {
    n.* += 1;
}

// !void 里 return 一个 void 的调用：调用要算（以前被丢掉）
fn forward_void(n: *u32) !void {
    return record(n);
}

fn check_only(x: u32) !void {
    if (x == 0) return error.bad;
}

fn show_mid() void {
    _ = mid(0) catch |e| {
        io.println($"failed {#error_name(e)}");
        return;
    };
}

pub fn main() void {
    const a = mid(3) catch 0;
    io.println($"ok {a}");
    show_mid();
    io.print("cleanup:");
    cleanup(0) catch {};
    nothing(1) catch return;
    io.println("void ok");
    var hits: u32 = 0;
    forward_void(&hits) catch {};
    io.println($"void call {hits}");
}
