// 调试信息测试用（tests/debug/debug.py）：照枚举的成员排的——EnumArray 写成员的名字、按成员取，EnumSet 列里头的成员，@flags 的组合是 .read | .run；断在最后一行看
import std.io;
import std.core.collections.{EnumArray, EnumSet};

const Side = enum { left, right };
const Port = enum { http = 80, https = 443 };
@flags
const Mode = enum(u8) { read, write, run };
const Cell = struct { n: u32, name: []const u8 };

pub fn main() void {
    var t = EnumArray(Side, u32).init(.{ .left = 1, .right = 2 });
    t[.left] += 4;
    const ports = EnumArray(Port, Cell).init(.{ .http = .{ .n = 1, .name = "a" }, .https = .{ .n = 2, .name = "b" } });
    var on: EnumSet(Side) = .{};
    const none = on;
    on.set(.right, true);
    const mode: Mode = .read | .run;
    const way: Side = .right;
    io.println($"{t[way]} {ports[.https].n} {on.count()} {none.count()} {mode:?}");
}
