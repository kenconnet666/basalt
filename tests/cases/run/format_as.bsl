// #output: 2026-12-30 09:05
// #output: 30/12/26 9:05 AM
// #output: Wed, Dec 30
// #output: 2026年12月30日
// #output: at 09:05 and 2026/12
// #output: 37.5°C 99.5°F
// #output: 2026-12-28 2026-12-01 2026-01-01 31 29
// #output: 2
// #release
// 插值里冒号后面写类型自己认的格式：{t:yyyy-MM-dd}（类型写了 format_as(self, w, comptime pattern)）；日期的 start_of、days_in_month
import std.core.fmt;
import std.core.mem;
import std.core.time.{Date, DateTime};
import std.io;

const Heat = struct {
    c: f64,

    pub fn format_as(self: *const Heat, w: io.Writer, comptime pattern: []const u8) !void {
        if (comptime pattern == "C") return w.print($"{self.c}°C");
        if (comptime pattern == "F") return w.print($"{self.c * 9 / 5 + 32}°F");
        #compile_error("write :C or :F");
    }
};

pub fn main() !void {
    const t = DateTime{ .year = 2026, .month = 12, .day = 30, .hour = 9, .minute = 5, .second = 7 };
    io.println($"{t:yyyy-MM-dd HH:mm}");
    io.println($"{t:dd/MM/yy h:mm a}");
    io.println($"{t.date():EEE, MMM d}");
    io.println($"{t.date():yyyy年MM月dd日}");
    const p = &t;
    const s = fmt.alloc_print(mem.c_allocator(), $"at {p:HH:mm} and {t.date():yyyy/MM}");
    defer mem.free(mem.c_allocator(), s);
    io.println(s);
    const h = Heat{ .c = 37.5 };
    io.println($"{h:C} {h:F}");
    const d = t.date();
    io.println($"{d.start_of(.week)} {d.start_of(.month)} {d.start_of(.year)} {d.days_in_month()} {Date.of(2028, 2, 1).days_in_month()}");
    io.println($"{d - d.start_of(.week)}");
}
