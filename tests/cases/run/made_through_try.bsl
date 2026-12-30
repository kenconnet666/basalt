// #output: 5 7 | 9 0 | 3 error: odd
// .make(…) 隔着 try、catch 也落在要的类型上：字段、实参、返回值
import std.io;
import std.core.fmt;

@derive(.eq)
const Even = struct {
    n: u32,

    pub fn parse(s: []const u8) !Even { return .{ .n = try fmt.parse_int(u32, s) }; }
    pub fn strict(s: []const u8) !Even {
        const e = try Even.parse(s);
        return if (e.n % 2 == 0) e else error.odd;
    }
};
const Pair = struct { a: Even, b: Even };

fn both(x: []const u8, y: []const u8) !Pair { return .{ .a = try .parse(x), .b = try .parse(y) }; }
fn sum(x: Even, y: Even) u32 { return x.n + y.n; }

pub fn main() !void {
    const p = try both("5", "7");
    io.print($"{p.a.n} {p.b.n} | ");
    const q: Even = Even.parse("x") catch .{ .n = 0 };
    io.print($"{sum(try .parse("4"), .parse("5") catch .{ .n = 1 })} {q.n} | ");
    var r: Even = try .parse("3");
    io.print($"{r.n} ");
    if (r != try .parse("3") or (Even.parse("8") catch .{ .n = 1 }) == .parse("1") catch return) io.print("no ");
    r = .strict("9") catch |e| { io.println($"error: {e}"); return; };
}
