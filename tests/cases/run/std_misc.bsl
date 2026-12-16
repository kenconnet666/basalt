// std 的小模块（std.md 第 5 节）：time（单调时钟、UTC 日历）、log（写到标准错误）、c（C 字符串互转、C 的类型）
// #output: dates 1970-01-01T00:00:00Z 2000-02-29T12:30:05Z 1969-12-31T23:59:59Z
// #output: mono ok now ok
// #output: dur 1500 1.5 1500000
// #output: c abc 3 4
// #output: text 7 cps, width 9, bad at 3, lower hello, eq true, enc 4 f0
import std.io;
import std.core.mem;
import std.core.time;
import std.diag.log;
import std.core.c;
import std.core.text;

extern fn strlen(s: [*]const u8) usize;

pub fn main() anyerror!void {
    const d0 = time.DateTime.from_unix(0);
    const d1 = time.DateTime.from_unix(951827405);
    const d2 = time.DateTime.from_unix(-1);
    io.println($"dates {d0} {d1} {d2}");
    const t0 = time.Instant.now();
    var x: u64 = 0;
    for i in [0..100000) { x +%= i; }
    const el = t0.elapsed();
    const now = time.DateTime.now_utc();
    const mono: []const u8 = if (el.ns < 60000000000) "ok" else "bad";
    const wall: []const u8 = if (now.year >= 2024) "ok" else "bad";
    io.println($"mono {mono} now {wall}");
    const d = time.Duration.from_ms(1500);
    io.println($"dur {d.ms()} {d.secs():.1} {d.us()}");
    log.info($"x = {x}");
    log.debug($"not shown");
    const a = mem.c_allocator();
    const z = c.dupe_z(a, "abc") catch |err| return err;
    const back = c.span(z.ptr);
    const n: c.c_int = 4;
    io.println($"c {back} {strlen(z.ptr)} {n}");
    const s = "a中文e\u{301}😀!"; // a、中、文、e、组合的重音、emoji、!
    const bad = [_]u8{ 'a', 'b', 'c', 0xFF, 'd' };
    const low = "HeLLo".to_lower_ascii(a) catch |err| { c.free_z(a, z); return err; };
    var buf: [4]u8 = undefined;
    const k = text.encode(0x1F600, &buf);
    const at = text.first_invalid(&bad) orelse 99;
    io.println($"text {text.count(s)} cps, width {text.width(s)}, bad at {at}, lower {low}, eq {text.ascii.eql_ignore_case("ABC", "abc")}, enc {k} {buf[0]:x}");
    mem.free(a, low);
    c.free_z(a, z);
}
