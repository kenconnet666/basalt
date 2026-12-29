// 没有类型的 .{ .a, .b }；别的语言看一眼值的写法
import std.io;

const Act = enum { cut, paste };

fn show(xs: []const Act) void { io.println($"{xs.len}"); }

pub fn main() void {
    const xs = &.{ .cut, .paste }; // #error(S006): nothing here says which enum '.cut' is a member of: write the type, 'const xs: []const E = &.{ .cut, … }'
    show(xs);
    const ys: []const Act = &.{ .cut, .paste };
    show(ys);
    const cut: u32 = 1;
    const paste: u32 = 2;
    const both = .{ .cut, .paste }; // 都是看得见的变量：字段的简写
    io.println($"{both.cut + both.paste}");
    #dbg(both); // #error(S001): to look at a value print it, 'io.println($"{x:?}")' (import std.io)
}
