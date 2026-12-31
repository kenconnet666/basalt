// 日历时间（std.md 第 5 节）：Unix 时间和日历时间互换（含负的、闰年）、带偏移、换偏移、RFC 3339 的解析和格式、本地时间
// #output: 1970-01-01T00:00:00Z 0
// #output: 2000-02-29T12:30:05Z 951827405
// #output: 1969-12-31T23:59:59Z -1
// #output: 2000-02-29T20:30:05+08:00 951827405
// #output: 2000-02-29T07:00:05-05:30 951827405
// #output: parse 2024-05-06T07:08:09+02:00 1714972089
// #output: parse 2024-05-06T00:00:00Z 1714953600
// #output: parse 2024-05-06T07:08:09.123456Z 1714979289
// #output: parse 1999-12-31T23:59:59-01:00 946688399
// #output: bad syntax syntax syntax syntax syntax syntax
// #output: leap 2024-02-29T00:00:00Z 2023 bad
// #output: local ok
// #output: at 2000-02-29T09:30:00+08:00 ok
import std.io;
import std.core.time;

pub fn main() void {
    for t in ([_]i64{ 0, 951827405, -1 }) {
        const d = time.DateTime.from_unix(t);
        io.println($"{d} {d.to_unix()}");
    }
    const utc = time.DateTime.from_unix(951827405);
    const east = utc.in_offset(8 * 3600);
    io.println($"{east} {east.to_unix()}");
    const west = utc.in_offset(-(5 * 3600 + 30 * 60));
    io.println($"{west} {west.to_unix()}");

    for s in ([_][]const u8{ "2024-05-06T07:08:09+02:00", "2024-05-06", "2024-05-06 07:08:09.123456", "1999-12-31T23:59:59-01:00" }) {
        if (time.DateTime.parse(s)) |d| {
            io.println($"parse {d} {d.to_unix()}");
        } else |e| {
            io.println($"parse {s} {#error_name(e)}");
        }
    }
    io.print("bad");
    for s in ([_][]const u8{ "2024-13-01", "2024-02-30", "2024-05-06T25:00:00", "2024-05-06T07:08", "2024-05-06T07:08:09+0200", "2024-05-06x" }) {
        if (time.DateTime.parse(s)) |_| {
            io.print(" ok");
        } else |e| {
            io.print($" {#error_name(e)}");
        }
    }
    io.println("");
    const leap = time.DateTime.parse("2024-02-29") catch unreachable;
    const not_leap: []const u8 = if (time.DateTime.parse("2023-02-29")) |_| "ok" else |_| "bad";
    io.println($"leap {leap} 2023 {not_leap}");

    // 本地时间：偏移在 ±14 小时以内、按 15 分钟对齐，和 UTC 是同一个时刻
    const now = time.DateTime.now_utc();
    const local = time.DateTime.now_local();
    const off = time.local_offset(now.to_unix());
    const same = local.to_unix() - now.to_unix() < 5 and now.to_unix() - local.to_unix() < 5;
    const sane = off >= -14 * 3600 and off <= 14 * 3600 and off % 900 == 0 and local.offset == off;
    io.println($"local {if (same and sane) "ok" else "bad"}");
    // 同一天的几点：偏移照旧；那一天本地的几点：同 now_local 算出来的
    const morning = east.at(9, 30);
    const here = local.date().at_local(local.hour, local.minute, local.second);
    io.println($"at {morning} {if (here.to_unix() == local.to_unix()) "ok" else "bad"}");
}
