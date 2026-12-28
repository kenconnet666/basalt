// 没写 $ 的文本里又有引号：说少了 $，不是一串“少逗号”
import std.io;

fn name(s: []const u8) []const u8 { return s; }

pub fn main() void {
    io.println("hello {name("ann")}!"); // #error(P001): text with values in it starts with a '$'
}
