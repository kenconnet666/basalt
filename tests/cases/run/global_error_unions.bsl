// 全局变量的初值是 !T：成了的、出错的，在数组、结构体、可空里的，载荷是 void、联合的
// #output: 4 nothing | 1 empty 3 | late 9
// #output: done stuck | circle 2.5 no_shape | 5 none
import std.io;

const Shape = union(enum) { circle: f32, square: f32 };
const Job = struct { name: []const u8, result: !u8 = error.pending };

var last: !i32 = 4;
var bad: !i32 = error.nothing;
const table = [_]!i32{ 1, error.empty, 3 };
const fine: !void = .{};
const stuck: !void = error.stuck;
const jobs = [_]Job{ .{ .name = "a", .result = 9 }, .{ .name = "b" } };
const shapes = [_]!Shape{ .{ .circle = 2.5 }, error.no_shape };
const some: !?u32 = 5;
const none: !?u32 = null;

fn show(x: !i32) void {
    if (x) |v| io.print($"{v} ") else |e| io.print($"{e} ");
}

pub fn main() void {
    show(last);
    show(bad);
    io.print("| ");
    for t in table { show(t); }
    last = error.late;
    io.print("| ");
    show(last);
    io.println($"{jobs[0].result catch 0}");
    io.print($"{if (fine) |_| "done" else |_| "failed"} {if (stuck) |_| "done" else |e| #error_name(e)} | ");
    for s in shapes {
        if (s) |x| io.print($"circle {x.circle} ") else |e| io.print($"{e} ");
    }
    const n = (none catch 1) ?? 0;
    io.println($"| {(some catch null) ?? 0} {if (n == 0) "none" else "?"}");
}
