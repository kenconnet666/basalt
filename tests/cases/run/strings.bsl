// 字符串的 == / != 比内容（syntax.md 第 8 节）：长度一样再按字节比；[]u8、*[N]u8 和 []const u8 能比
// #output: same true false
// #output: empty true
// #output: prefix false
// #output: either true false
// #release
// #o2-again: skip memcmp 在第一遍 O2 的末尾才展开成读内存，栈上的数组要第二遍才折成常量（LLVM 管线的先后，clang 编同样的 C 一样）
import std.io;

fn starts(s: []const u8, p: []const u8) bool {
    return s.len >= p.len and s[0..p.len] == p;
}

pub fn main() void {
    const word: []const u8 = "abc";
    var buf: [3]u8 = .{ 'a', 'b', 'c' };
    io.println($"same {word == &buf} {word != "abc"}");
    const none: []const u8 = "";
    io.println($"empty {none == word[0..0]}");
    io.println($"prefix {starts("ab", "abc")}");
    const own: []u8 = &buf; // 能写的切片和 if 给的字面量比：只是比，不管写不写得了
    io.println($"either {own == (if (none.len == 0) "abc" else "b")} {own != (if (none.len == 0) "abc" else "b")}");
    buf[0] = 'x';
}
