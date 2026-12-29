// 照 TypeScript 的习惯写的一段撞到的（2026-12-29）：遍历一张元组写的表、在原地排序的后面接着点
import std.core.mem;
import std.io;

const commands = .{
    .{ "add", |a: i64, b: i64| => a + b },
    .{ "mul", |a: i64, b: i64| => a * b },
};

pub fn main() void {
    const a = mem.c_allocator();
    for x in commands { io.println(x.0); } // #error(S002): 'for x in comptime commands' (a constant one)
    for .{ name, f } in comptime commands { io.println($"{name} {f(6, 7)}"); }
    var words = [_][]const u8{ "b", "a" };
    const line = words[0..].sort().join(a, ", "); // #error(S012): 'sort' gives nothing back (it changes 'words[0..]' itself)
    io.println(line);
}
