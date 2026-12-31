// Zig 的 @"名字"、C# 的 @"字符串"：说这里怎么写，只报一处
import std.io;

const Said = struct {
    `error`: []const u8 = "", @"if": i32 = 0, // #error(L002): goes in backticks, '`error`'
};

pub fn main() void {
    const x = Said{ .@"error" = "no", .if = 1 }; // #error(L002): after a '.' a keyword is an ordinary name
    const dir = @"C:\\dir"; // #error(L002): a string has no '@' in front
    io.println($"{x.error} {x.if} {dir}");
}
