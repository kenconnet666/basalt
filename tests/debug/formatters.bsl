// 调试信息测试用（tests/debug/debug.py）：basalt debug 的 lldb 格式化器（runtime/basalt_lldb.py）——
// 字符串、切片、可选、错误联合、带标签的联合按 basalt 的样子显示（错误集在调试信息里是枚举，不靠格式化器）；26 行断住看
import std.core.io;

const Boom = error{boom};
const Vec2 = struct { x: i32, y: i32 };
const Shape = union(enum) { circle: f64, rect: Vec2, none };

fn half(n: u32) Boom!u32 {
    if (n % 2 == 1) return error.boom;
    return n / 2;
}

pub fn main() void {
    const name: []const u8 = "héllo\n";
    const nums = [_]i32{ 4, 5, 6 };
    const xs: []const i32 = &nums;
    const some: ?u32 = 7;
    const none: ?u32 = null;
    const good = half(8);
    const bad = half(3);
    const shape = Shape{ .circle = 2.5 };
    const empty: Shape = .none;
    const p: ?*const i32 = null;
    const err: Boom = error.boom;
    io.print($"{name.len} {xs.len}\n");
    io.print($"{some orelse 0} {none orelse 0} {good catch 0} {bad catch 0} {#tag_name(shape)} {#tag_name(empty)} {p == null} {err == error.boom}\n");
}
