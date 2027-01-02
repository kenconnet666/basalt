// 带 0 结尾的文字（[:0]const u8、C 的字符串）当编译期的实参：自己的参数、结构体里的一格、反射出来的字段默认值（命令行参数里写
// file: [:0]const u8 = "a.db" 以前编不过，报错还指到标准库里，2027-01-01）
// #output: x q a.db k
// #output: file=a.db n=1
// #output: same true, other false
// #output: 3
import std.core.c;
import std.io;
import std.io.process.cli;

const Options = struct { file: [:0]const u8 = "a.db", n: u32 = 1 };
const z: [:0]const u8 = "q";

fn show(comptime s: [:0]const u8) []const u8 { return s; }
fn whole(comptime o: Options) []const u8 { return o.file; }
fn size(comptime s: [*:0]const u8) usize { return c.span(s).len; }
fn Tagged(comptime tag: [:0]const u8) type { return struct { const name = tag; }; }

pub fn main() void {
    io.println($"{show("x")} {show(z)} {whole(.{})} {whole(.{ .file = "k" })}");
    const o = cli.parse(Options);
    io.println($"file={o.file} n={o.n}");
    io.println($"same {Tagged("a") == Tagged("a")}, other {Tagged("a") == Tagged("b")}");
    io.println($"{size("abc")}");
}
