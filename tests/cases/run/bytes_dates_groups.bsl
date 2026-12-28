// 照直觉写二进制的文件头、日志分析撞到的（2026-12-27）：文字正好那么长的直接当定长的字节、结构体和字节互转、
// 日期相减、时长相加、匹配的第几组直接取、往字节列表里直接写带值的文字、JSON 里键不固定的对象是 HashMap、
// 按一组字符切开、一段数的字节、泛型类型的方法拿 a < b 当默认值
// #output: BM 14 7
// #output: P K
// #output: 2h30m00s 2.5 150
// #output: 2026-12-27T10:45:02Z 2026-12-27T07:45:02Z 0ns
// #output: 1.5s 0ns
// #output: 361 -361 2027-01-04 2026-12-31
// #output: /api/users 12.5 [] true
// #output: n = 3, --- ok
// #output: {"cpu":4,"memory":512} 516
// #output: a||b|c|| 12 1 9
// #output: end
// #output: cd 5 true
import std.core.collections.{HashMap, List};
import std.core.json;
import std.core.mem;
import std.core.regex;
import std.core.time.{Date, DateTime, Duration};
import std.heap;
import std.io;

@layout(.packed)
const Header = struct { magic: [2]u8 = "BM", size: u32, reserved: u32 = 0, offset: u32 = 54 };

const sig: [2]u8 = "PK".*;

fn Pick(T: type) type {
    return struct {
        fn of(_: *const Self, xs: []const T, first: *fn (*const T, *const T) bool = |a, b| => a.* < b.*) T {
            var top = &xs[0];
            for *x in xs { if (first(x, top)) top = x; }
            return top.*;
        }
    };
}

pub fn main() !void {
    const a = heap.gpa();
    const h = Header{ .size = 7 };
    const raw = mem.as_bytes(&h);
    const back = mem.from_bytes(Header, raw);
    io.println($"{back.magic[0..]} {raw.len} {back.size}");
    io.println($"{sig[0..1]} {sig[1..2]}");
    const from = try DateTime.parse("2026-12-27T08:15:02Z");
    const to = try DateTime.parse("2026-12-27T10:45:02Z");
    const took = to - from;
    io.println($"{took} {took.hours()} {took.minutes()}");
    io.println($"{from + took} {from - Duration.from_secs(1800)} {from - to}");
    io.println($"{Duration.from_ms(500) + Duration.from_secs(1)} {Duration.from_ms(1) - Duration.from_secs(1)}");
    const first = Date{ .year = 2026, .month = 1, .day = 1 };
    const last = Date{ .year = 2026, .month = 12, .day = 28 };
    io.println($"{last - first} {first - last} {last + 7} {first - 1 + 365}");
    var re = try regex.compile(a, "path=(\\S+) took=([\\d.]+)ms( slow)?");
    defer re.deinit();
    const m = re.find("GET path=/api/users took=12.5ms") ?? return error.no_match;
    io.println($"{m[1]} {m[2]} [{m[3]}] {m.get(3) == null}");
    var out = List(u8).init(a);
    defer out.deinit();
    out.print($"n = {3}, ");
    out.push_n('-', 3);
    out.print($" {"ok"}");
    io.println(out.items);
    const Limits = HashMap([]const u8, i64);
    const limits = try json.parse(Limits, a, "{ \"memory\": 512, \"cpu\": 4 }");
    defer json.free(Limits, a, limits);
    var total: i64 = 0;
    for e in limits { total += e.value; }
    try json.write(io.stdout(), limits);
    io.println($" {total}");
    var parts = "a, b.c ".split_any(" ,.");
    while (parts.next()) |w| { io.print($"{w}|"); }
    const xs = [_]f32{ 1, 9, 4 };
    const up = Pick(f32){};
    io.println($" {mem.as_bytes(xs[0..]).len} {up.of(&xs)} {up.of(&xs, |p, q| => p.* > q.*)}");
    const w = io.stdout();
    for c in [_]u8{ 'e', 'n', 'd', '\n' } { try w.write_byte(c); }
    var some = List(u8).from(a, "abcd");
    defer some.deinit();
    some.remove_range(0, 2);
    io.println($"{some.items} {"a.b.c.d".index_of_from(".", 4) ?? 0} {"abc".index_of_from("a", 1) == null}");
}
