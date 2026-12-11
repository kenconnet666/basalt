// regex.compile_static（std.md 第 5 节）：写法在编译期就编，写错是编译错误，指到字面量里出错的那个字节
import std.core.mem;
import std.core.regex;

pub fn main() !void {
    var ok = try regex.compile_static(mem.gpa(), "[a-z]+");
    ok.deinit();
    var bad = try regex.compile_static(mem.gpa(), "ab(c"); // #error(S029): regex: bad pattern here
    bad.deinit();
}
