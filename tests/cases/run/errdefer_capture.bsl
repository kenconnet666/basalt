// errdefer |e| …：出错离开时拿到是哪个错误（同 Zig）；倒着做、和 defer 混着，成功时不做；错误只算一次；循环、里层的块、try、转交、编译期都一样
// #output: b:too_big a:too_big | b:late a:late | ok 5 | inner:oops outer:oops | made 1 log:made | done:gone | ct 3
import std.io;

fn step(n: u32) !u32 { return if (n > 9) error.too_big else n; }

fn work(n: u32) !u32 {
    errdefer |e| io.print($"a:{#error_name(e)} ");
    const x = try step(n);
    errdefer |e| { const name = #error_name(e); io.print($"b:{name} "); }
    if (x == 7) return error.late;
    return x;
}

fn first(n: u32) !u32 {
    errdefer |e| io.print($"b:{#error_name(e)} a:{#error_name(e)} ");
    return step(n); // 转交
}

fn nested() !void {
    errdefer |e| io.print($"outer:{#error_name(e)} ");
    for i in [0 as u32..3) {
        errdefer |e| io.print($"inner:{#error_name(e)} ");
        if (i == 1) return error.oops;
    }
}

var made: u32 = 0;
fn make() anyerror { made += 1; return error.made; }
fn once() !void {
    errdefer |e| io.print($"made {made} log:{#error_name(e)} ");
    return make();
}

fn cleaned() !void {
    var said: []const u8 = "none";
    defer io.print($"{said}:gone ");
    errdefer |_| said = "done";
    try fail();
}
fn fail() !void { return error.x; }

fn counted(out: *u32) !void {
    errdefer |e| { if (e == error.b) out.* = 3; }
    return error.b;
}
const at_compile_time = comptime count();
fn count() u32 { var n: u32 = 0; counted(&n) catch {}; return n; }

pub fn main() void {
    _ = first(10) catch 0;
    io.print($"| ");
    _ = work(7) catch 0;
    io.print($"| ok {work(5) catch 0} | ");
    nested() catch {};
    io.print($"| ");
    once() catch {};
    io.print($"| ");
    cleaned() catch {};
    io.println($"| ct {at_compile_time}");
}
