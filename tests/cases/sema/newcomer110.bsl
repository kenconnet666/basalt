// 字幕、播放器、倒计时这类摆弄时长的小工具里撞到的（2027-01-01）：时长排成 01:02:03、减到零为止、写错的格式
import std.io;
import std.core.time.{Date, Duration};

pub fn main() void {
    const d = Duration.from_secs_f64(3723.5);
    io.println($"{d:H:mm:ss} {d:mm:ss.SSS} {d:d'd' HH:mm}");
    io.println($"{d:HH:MM:ss}"); // #error(S029): minutes are 'mm', in small letters ('MM' is a month)
    io.println($"{d:h:mm a}"); // #error(S029): a length of time has no morning: hours are 'HH' or 'H'
    io.println($"{d:mm:ss.S}"); // #error(S029): the part under a second is 'SSS'
    io.println($"{d:yyyy}"); // #error(S029): a Duration is days, hours, minutes and seconds: 'H:mm:ss'
    const left = d -| .from_secs(5000); // #error(S012): Duration has no 'operator-|', only 'operator-': write '-'
    io.println($"{left}");
    const a = Date.of(2027, 2, 1);
    for day in [a..a.add_months(1)) { io.println($"{day}"); } // #error(S002): count the steps and add, 'for n in [0..a.add_months(1) - a) { const x = a + n; … }'
    const last: ?Date = null;
    if (last < a) io.println("never"); // #error(S002): can't compare ?Date with '<': it may be null, say what to use then, '(last ?? …)'
    io.println($"{a - last}"); // #error(S002): can't work out ?Date with '-': it may be null, say what to use then, '(last ?? …)'
    io.println($"{.{ 1 as u32, io.stdout() } < .{ 1 as u32, io.stdout() }}"); // #error(S002): element 1 (Writer) has no <
}
