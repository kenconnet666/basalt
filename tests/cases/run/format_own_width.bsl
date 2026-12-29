// #output: |(3)汉   |   (3)汉|**(3)汉**|(3)汉|(3)汉  |
// #output: |bb      |       a| D{ .x = 1 }|   (3)汉|
// #output: |      1.5s|    1970-01-01T00:00:00Z|
// 自己写了 format（不收 spec）的、@derive(.format) 的：宽度、补什么、对齐由库来补（以前悄悄不理）；汉字算两列
import std.core.time;
import std.io;

const Kind = enum { a, bb };

const P = struct {
    x: i32,

    pub fn format(self: P, w: io.Writer) !void { try w.print($"({self.x})汉"); }
};

@derive(.format)
const D = struct { x: i32 };

pub fn main() void {
    const p = P{ .x = 3 };
    const n: usize = 7;
    io.println($"|{p:<8}|{p:>8}|{p:*^9}|{p:3}|{p:{n}}|");
    io.println($"|{Kind.bb:<8}|{Kind.a:>8}|{D{ .x = 1 }:>12}|{&p:>8}|");
    io.println($"|{time.Duration.from_ms(1500):>10}|{time.DateTime.from_unix(0):>24}|");
}
