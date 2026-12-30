// 模拟里日期跟着虚拟的时钟走：等到明天早上只是一眨眼；夏令时的墙上时间换成时刻；整数取余落在 [0, b)
// #output: 2026-03-07T23:59:30Z
// #output: 2026-03-08T07:30:00Z in New York 2026-03-08T02:30:00-04:00? it's 03:30
// #output: 55 -5 0
// #not: wasm32（没有时区的数据）
import std.core.mem;
import std.core.time.{DateTime, Duration};
import std.io;

fn night(fs: io.Io) !void {
    io.println($"{DateTime.now_utc()}");
    const a = mem.c_allocator();
    var ny = try io.time_zone(a, "America/New_York");
    defer ny.deinit();
    // 三月八日两点跳到三点：两点半往后挪一个小时
    const at = ny.to_unix(.{ .year = 2026, .month = 3, .day = 8, .hour = 2, .minute = 30 });
    try fs.sleep(Duration.from_secs((at - DateTime.now_utc().to_unix()) as u64));
    const now = ny.at(DateTime.now_utc().to_unix());
    io.println($"{DateTime.now_utc()} in New York 2026-03-08T02:30:00-04:00? it's {now.hour:02}:{now.minute}");
}

pub fn main() !void {
    var sim = io.SimIo.init(mem.c_allocator(), .{ .start_at = .{ .year = 2026, .month = 3, .day = 7, .hour = 23, .minute = 59, .second = 30 } });
    defer sim.deinit();
    try sim.run(night, .{sim.io()});
    const n: i32 = -5;
    io.println($"{n.wrap(60)} {n % 60} {(120 as i32).wrap(60)}");
}
