// 还没轮到赋值的变量显示 undefined；[20]u8 这样的写全十六进制，装着字的缓冲写文字；没填好的日期照字段写
import std.core.time;
import std.io;

const Id = struct { bytes: [20]u8 };
const Commit = struct { id: Id, name: [16]u8, when: time.DateTime, tag: [3]u8 };

fn parse(first: u8) Commit {
    var c = Commit{ .id = undefined, .name = #zero([16]u8), .when = undefined, .tag = .{ 1, 2, 3 } };
    for *b, i in &c.id.bytes, [0 as u8 ..) { b.* = first +% i * 11; }
    c.name[0..5].* = "alpha".*;
    var later: []const u8 = undefined;
    var count: u64 = undefined;
    later = if (c.id.bytes[0] == first) "set" else "no"; // 停在这：later、count 还没有值
    count = later.len as u64;
    c.when = time.DateTime.from_unix(1800000000);
    io.println($"{count} {c.when}");
    return c;
}

pub fn main() void {
    const c = parse(0x5c);
    io.println($"{c.id.bytes[1]}");
}
