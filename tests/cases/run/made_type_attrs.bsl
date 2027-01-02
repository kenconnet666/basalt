// 照一个类型的字段、成员造的新类型：字段上库定义的属性跟着过去（以前 #Union、#Enum 造的丢了，2027-01-01）
// #output: a 1 b 0
// #output: small 2 large 0
// #output: text 3 none 0
import std.io;

const Rank = struct { n: u32 };
const Row = struct { @Rank(.{ .n = 1 }) a: u32, b: u8 };
const Size = enum { @Rank(.{ .n = 2 }) small, large };
const Say = union(enum) { @Rank(.{ .n = 3 }) text: []const u8, none };

fn Again(T: type) type {
    const fs = #fields(T);
    return switch (#type_kind(T)) { .struct_ => #Struct(&fs), .enum_ => #Enum(&fs), else => #Union(&fs) };
}

fn show(T: type) void {
    for f, i in #fields(T), [0..) {
        if (i != 0) io.print(" ");
        io.print($"{f.name} {if (comptime #attr(f, Rank)) |r| r.n else 0}");
    }
    io.println("");
}

pub fn main() void {
    show(Again(Row));
    show(Again(Size));
    show(Again(Say));
}
