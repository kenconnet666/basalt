// 按名字的时区（std.md 第 5 节，time.zone）：Linux 读 tzdata（TZif + 尾部的 POSIX 规则），Windows 问系统带的 ICU；
// 偏移、夏令时的切换点、南半球、很远的将来；墙上时间换回时刻时夏令时开始跳过的、结束时重复的那一段报出来；名字不对的找不到
// #output: shanghai 2024-01-01T08:00:00+08:00
// #output: new_york -18000 -14400 2100 -14400
// #output: switch -18000 -14400 at 2024-03-10T03:00:00-04:00
// #output: sydney 39600 36000 london 3600 utc 0
// #output: fall ambiguous 2024-11-03T01:30:00-04:00 2024-11-03T01:30:00-05:00
// #output: spring skipped 2024-03-10T03:30:00-04:00
// #output: plain unique 2024-05-05T10:00:00+08:00
// #output: missing not_found not_found
// #output: posix -18000 -14400 | 34200 37800 | 12600
import std.io;
import std.core.mem;
import std.core.time;

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var sh = io.time_zone(a, "Asia/Shanghai") catch |err| return err;
    io.println($"shanghai {sh.at(1704067200)}");

    var ny = io.time_zone(a, "America/New_York") catch |err| { sh.deinit(); return err; };
    io.println($"new_york {ny.offset_at(1705320000)} {ny.offset_at(1719835200)} 2100 {ny.offset_at(4118126400)}");
    io.println($"switch {ny.offset_at(1710054000 - 1)} {ny.offset_at(1710054000)} at {ny.at(1710054000)}");

    var syd = io.time_zone(a, "Australia/Sydney") catch |err| { ny.deinit(); sh.deinit(); return err; };
    var lon = io.time_zone(a, "Europe/London") catch |err| { syd.deinit(); ny.deinit(); sh.deinit(); return err; };
    var utc = io.time_zone(a, "UTC") catch |err| { lon.deinit(); syd.deinit(); ny.deinit(); sh.deinit(); return err; };
    io.println($"sydney {syd.offset_at(1705320000)} {syd.offset_at(1719835200)} london {lon.offset_at(1717200000)} utc {utc.offset_at(1717200000)}");

    // 墙上时间 → 时刻：秋天 01:30 有两个，春天 02:30 没有（往后挪到 03:30），平常的一个
    const fall = ny.resolve(.{ .year = 2024, .month = 11, .day = 3, .hour = 1, .minute = 30, .second = 0 });
    io.println($"fall {fall.kind} {fall.first} {fall.second}");
    const spring = ny.resolve(.{ .year = 2024, .month = 3, .day = 10, .hour = 2, .minute = 30, .second = 0 });
    io.println($"spring {spring.kind} {spring.first}");
    const plain = sh.resolve(.{ .year = 2024, .month = 5, .day = 5, .hour = 10, .minute = 0, .second = 0 });
    io.println($"plain {plain.kind} {plain.first}");

    var m1: []const u8 = undefined;
    if (io.time_zone(a, "Nowhere/Nope")) |z| {
        var zz = z;
        zz.deinit();
        m1 = "found";
    } else |e| m1 = #error_name(e);
    var m2: []const u8 = undefined;
    if (io.time_zone(a, "../etc/passwd")) |z| {
        var zz = z;
        zz.deinit();
        m2 = "found";
    } else |e| m2 = #error_name(e);
    io.println($"missing {m1} {m2}");

    // POSIX TZ 规则本身（TZif 的尾部）：美东、南澳（半小时、南半球）、伊朗（<+0330>，没有夏令时）
    const us = time.posix_tz("EST5EDT,M3.2.0,M11.1.0").?;
    const au = time.posix_tz("ACST-9:30ACDT,M10.1.0,M4.1.0/3").?;
    const ir = time.posix_tz("<+0330>-3:30").?;
    io.println($"posix {us.offset_at(1705320000)} {us.offset_at(1719835200)} | {au.offset_at(1719835200)} {au.offset_at(1705320000)} | {ir.offset_at(1705320000)}");
    utc.deinit();
    lon.deinit();
    syd.deinit();
    ny.deinit();
    sh.deinit();
}
