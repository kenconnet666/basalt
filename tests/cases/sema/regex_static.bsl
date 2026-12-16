// regex.compile_static（std.md 第 5 节）：写法在编译期就编，写错是编译错误，指到字面量里出错的那个字节
import std.core.mem;
import std.heap;
import std.core.regex;

pub fn main() anyerror!void {
    var ok = regex.compile_static(heap.gpa(), "[a-z]+") catch |err| return err;
    ok.deinit();
    var bad = regex.compile_static(heap.gpa(), "ab(c") catch |err| return err; // #error(S029): regex: bad pattern here
    bad.deinit();
}
