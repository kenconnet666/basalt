// #only: linux
// #release
// #output: time64 ok
// 只更改本测试进程的 TZ。明确规则避免依赖系统装了哪些时区数据。
import std.io;
import std.io.process;
import std.thread;
import std.core.c;
import std.core.time;

extern fn tzset() void;

pub fn main() anyerror!void {
    if (#size_of(c.Timespec) != 16 or #offset_of(c.Timespec, "nsec") != 8) #panic("timespec layout");
    process.set_env("TZ", "EST5EDT,M3.2.0/2,M11.1.0/2") catch |err| return err;
    tzset();
    // 2040-01-01 和 2040-04-01，后者若截为 32 位会落到另一个季节。
    if (time.local_offset(2208988800) != -18000 or time.local_offset(2216851200) != -14400) #panic("time after 2038");
    process.set_env("TZ", "NPT-5:45") catch |err| return err;
    tzset();
    if (time.local_offset(-2208988800) != 20700 or time.local_offset(2147483648) != 20700) #panic("timezone offset");

    const start = time.monotonic_ns();
    thread.sleep(.from_ms(2));
    const middle = time.monotonic_ns();
    const fs = io.blocking();
    fs.sleep(.from_ms(2)) catch |err| return err;
    const end = time.monotonic_ns();
    if (start == 0 or middle < start + 1000000 or end < middle + 1000000) #panic("clock did not advance");
    io.println("time64 ok");
}
