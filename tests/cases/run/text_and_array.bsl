// 字节的数组和文字直接 ==、!=：数组和文字各自都按内容比，混着的也是（2026-12-29 自己定的）；别的元素的切片照旧用 eql
// #output: true false true
// #output: true true
// #output: same|other
import std.io;

fn tail() [2]u8 { return .{ '\r', '\n' }; }

const magic = [_]u8{ 'B', 'S', 'L' };

pub fn main() void {
    var end: [2]u8 = undefined;
    end = .{ '\r', '\n' };
    const text: []const u8 = "\r\n";
    io.println($"{end == "\r\n"} {end != text} {"\r\n" == end}");
    io.println($"{tail() == "\r\n"} {comptime magic == "BSL"}");
    var head: [4]u8 = .{ 'R', 'I', 'F', 'F' };
    io.print($"{if (head == "RIFF") "same" else "other"}|");
    head[3] = 'X';
    io.println(if (head == "RIFF") "same" else "other");
}
