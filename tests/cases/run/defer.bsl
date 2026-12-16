// defer / errdefer（errors.md）：离开块时倒着做；errdefer 只在出错返回时做
// #output: block: body b a
// #output: loop: 0 d0 1 d1 d2 done
// #output: ok: body d
// #output: static error: e2 d1
// #output: forwarded: e
// #output: forwarded ok:
// #output: value before defer: 1
// #output: union error: e
// #output: union ok:
// #output: comptime: 111
import std.io;

const Bad = enum { bad };

var log_count: u32 = 0;

fn block_order() void {
    defer io.println(" a");
    defer io.print(" b");
    io.print("block: body");
}

fn loops() void {
    io.print("loop:");
    var i: u32 = 0;
    while (i < 5) : (i += 1) {
        defer io.print($" d{i}");
        if (i == 2) break;
        io.print($" {i}");
    }
    io.println(" done");
}

fn plain(fail: bool) anyerror!void {
    defer io.print(" d");
    errdefer io.print(" e");
    if (fail) return error.bad;
    io.print(" body");
    return;
}

fn mixed() anyerror!void {
    defer io.print(" d1");
    errdefer io.print(" e2");
    return error.bad;
}

fn inner(fail: bool) anyerror!void {
    if (fail) return error.bad;
    return;
}

fn forward(fail: bool) anyerror!void {
    errdefer io.print(" e");
    return inner(fail);
}

fn value() u32 {
    var x: u32 = 1;
    defer x = 2;
    return x;
}

fn uinner(fail: bool) void | !Bad {
    if (fail) return error.bad;
    return;
}

fn uforward(fail: bool) void | !Bad {
    errdefer io.print(" e");
    return uinner(fail);
}

fn sum() u32 {
    var n: u32 = 0;
    for _ in [0..1) {
        defer n += 100;
        n += 10;
    }
    defer n += 1000;
    n += 1;
    return n;
}

pub fn main() void {
    block_order();
    loops();
    io.print("ok:");
    plain(false) catch {};
    io.println("");
    io.print("static error:");
    mixed() catch {};
    io.println("");
    io.print("forwarded:");
    forward(true) catch {};
    io.println("");
    io.print("forwarded ok:");
    forward(false) catch {};
    io.println("");
    io.println($"value before defer: {value()}");
    io.print("union error:");
    uforward(true) catch {};
    io.println("");
    io.print("union ok:");
    uforward(false) catch {};
    io.println("");
    const c = comptime sum();
    io.println($"comptime: {c}");
}
