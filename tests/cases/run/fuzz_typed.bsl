// 带类型的模糊测试输入（syntax.md 第 18 节）：参数写了类型时，输入的字节按类型切成值（std.core.diag.fuzz）——
// 定长的从前面取、不够补 0，切片先取长度，最后一个切片拿走剩下的全部；语料在旁边的 fuzz/带类型的输入/
// #test
// #stage0: syntax C++ 版的第 0 级分析不了带类型的输入
// #output: 258 true -1 5 green 42 2/10 [hi]
// #output: ok   带类型的输入[a]
// #output: 0 false 0 0 red 0 0/0 []
// #output: ok   带类型的输入[empty]
// #output: 2 passed, 0 failed
import std.core.io;

const Point = struct { x: i8, y: i8 };
const Color = enum { red, green, blue };

fuzz "带类型的输入" |n: u16, flag: bool, p: Point, c: Color, o: ?u8, ws: []u16, s: []const u8| {
    var sum: u32 = 0;
    for (ws) |w| sum += w;
    io.println($"{n} {flag} {p.x} {p.y} {#tag_name(c)} {o orelse 0} {ws.len}/{sum} [{s}]");
}
