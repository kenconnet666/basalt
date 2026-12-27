// {:?} 打位标志：选了哪几位，照字面量写（2026-12-26；以前是编译错误，结构体里有位标志的也打不了）
// #output: .{ .bold, .underline } .{}
// #output: Text{ .style = .{ .italic }, .size = 12 }
import std.io;

@flags
const Flags = enum(u8) { bold, italic, underline };

const Text = struct { style: Flags, size: u32 };

pub fn main() void {
    const none: Flags = .{};
    const two: Flags = .{ .bold, .underline };
    io.println($"{two:?} {none:?}");
    io.println($"{Text{ .style = .{.italic}, .size = 12 }:?}");
}
