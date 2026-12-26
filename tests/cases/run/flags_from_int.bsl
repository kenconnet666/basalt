// 整数转回位标志：成员的组合都行（运行时、编译期、常量）；定义以外的位照常停
// #checks
// #output: true false true 5
// #output: 0 7 3
// #exit: 101
import std.io;

@flags
const Mode = enum(u8) { read, write, exec };

const all = comptime 7 as Mode;

fn from(x: u32) Mode { return x as Mode; }

pub fn main() void {
    var n: u32 = 5;
    _ = &n;
    const m = from(n);
    io.println($"{m.read} {m.write} {m.exec} {m as u8}");
    const three = 3 as Mode;
    io.println($"{from(0) as u8} {all as u8} {three as u8}");
    n = 9;
    if (from(n).read) io.println("unreachable");
}
