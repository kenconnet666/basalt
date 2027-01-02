// 照会用的人写真程序撞出来的（2027-01-01）：说 Redis 协议的内存数据库
import std.heap;
import std.io;

pub fn main() !void {
    const fs = io.blocking();
    const inf = 1.0 / 0.0; // #error(S007): division by zero: what that would give is written 'math.inf' (import std.core.math)
    const low = -1.0 / 0.0; // #error(S007): '-math.inf'
    const none = 0.0 / 0.0; // #error(S007): 'math.nan'
    const f = try fs.append("a.log"); // #error(S012): Io has no method 'append': here it's written 'fs.open(path, .{ .append = true, .create = true })
    var g = try fs.open("a.log");
    _ = g.stream(fs); // #error(S012): did you mean 'reader'?
    const c = try io.TcpStream.connect(fs, io.Address.localhost(1));
    var s = c.stream(fs);
    try s.write_all("x"); // #error(S012): did you mean 'write'?
    io.println($"{inf} {low} {none} {f}");
}
