// 参数写 @like(T)：交给它的 .{ … } 照 T 的同名字段定类型，只带写了的那几个字段
// #output: age: ?u8 = 7; name: []const u8 = "bo"
// #output: mode: Mode = .off; age: ?u8 = null
// #output: at: .{ .x: i32 } = .{ .x = 1 }; home: .{ .y: i32 } = .{ .y = 2 }
// #output: at: At = At{ .x = 1, .y = 0 }
// #output: name: [2]u8 = [104, 105]
import std.io;

const Mode = enum { on, off };
const At = struct { x: i32, y: i32 = 0 };
const User = struct { name: []const u8, age: ?u8, mode: Mode, at: At, home: ?At = null };

fn Table(T: type) type {
    return struct {
        pub fn set(_: Self, @like(T) sets: $S) void {
            for f, i in #fields(S), [0..) { io.print($"{if (i == 0) "" else "; "}{f.name}: {f.type} = {#field(sets, f.name):?}"); }
            io.println("");
        }
    };
}

pub fn main() void {
    const t = Table(User){};
    t.set(.{ .age = 7, .name = "bo" });
    t.set(.{ .mode = .off, .age = null });
    t.set(.{ .at = .{ .x = 1 }, .home = .{ .y = 2 } }); // 套着的也只带写了的
    t.set(.{ .at = At{ .x = 1 } });
    const own = .{ .name = [2]u8{ 104, 105 } }; // 变量是什么类型就是什么类型
    t.set(own);
}
