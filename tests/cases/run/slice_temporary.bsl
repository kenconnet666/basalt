// #output: abcd bc 4 | lo w 3 | a/b c | true true -1 | 1 2 | lo 2
// 切一个临时的数组（f()[0..]，只读，同 &f()）；xs[p .. p + 4].* 拷成数组：从哪开始运行时才知道，多长写着（下标是窄的整数也行）
import std.io;

fn name() [4]u8 { return "abcd".*; }

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn four(self: *Reader) [4]u8 {
        defer self.pos += 4;
        return self.bytes[self.pos .. self.pos + 4].*;
    }
};

fn count(s: []const u8) usize { return s.len; }

pub fn main() void {
    const s: []const u8 = "hello world";
    io.print($"{name()[0..]} {name()[1..3]} {count(name()[0..])} | ");
    var r = Reader{ .bytes = s, .pos = 3 };
    const got = r.four();
    io.print($"{got[0..]} {got[0..].index_of("w").!} | ");
    const cut = "a/b/c".split_last("/").!;
    io.print($"{cut.head} {cut.tail} | ");
    io.print($"{s[0..5].compare(s[6..]) < 0} {s.compare("abc") > 0} {s.compare("help")} | ");
    // 每圈一份临时的：上一圈切出来的不留着
    var sum: usize = 0;
    for i in [0 as u8 .. 3) { sum += pair(i)[0..][1]; }
    io.print($"{pair(0)[0..].len - 1} {sum - 1} | ");
    var room = "hello".*;
    const at: u16 = r.pos as u16 - 4; // 3
    room[at .. at + 2].* = .{ 'l', 'o' };
    const two = room[at .. at + 2].*;
    io.println($"{two[0..]} {two.len}");
}

fn pair(i: u8) [2]u8 { return .{ i, i }; }
