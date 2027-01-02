//*
时间（std.md 第 5 节）：单调时钟的 Instant / Duration（量时间只用它，墙上时间会跳）、日历时间 DateTime（UTC 或者带偏移）。
底下：Windows 的 QueryPerformanceCounter、Linux 的 clock_gettime(CLOCK_MONOTONIC)；墙上时间是 C 的 time()；本地时区的偏移
是 C 的 localtime（按系统的时区设置，含夏令时）。DateTime.parse 认 RFC 3339 / ISO 8601。
按名字的时区：time.zone(a, "America/New_York")（Linux 读 tzdata，Windows 问系统带的 ICU；见下面那一节）。
边界：Duration 相加、乘溢出时饱和到最大值；早的减晚的给 0。
*//

import builtin;
import std.core.io;
import std.core.fmt;
import std.core.mem;
import std.core.num;
import std.core.text.ascii;
import std.core.collections.{List};

@derive(.eq, .order, .hash)
pub const Duration = struct {
    ns: u64 = 0,

    pub const zero = Duration{ .ns = 0 };

    pub fn from_ns(n: u64) Duration {
        return .{ .ns = n };
    }
    @also_called("microseconds", "from_micros")
    pub fn from_us(n: u64) Duration {
        return .{ .ns = n *| 1000 };
    }
    @also_called("milliseconds", "from_millis", "of_millis")
    pub fn from_ms(n: u64) Duration {
        return .{ .ns = n *| 1000000 };
    }
    @also_called("seconds", "from_seconds", "of_seconds")
    pub fn from_secs(n: u64) Duration {
        return .{ .ns = n *| 1000000000 };
    }
    /// 带小数的秒（命令行、配置里写的 0.5），到最近的纳秒（1.001 秒就是 1001 毫秒，不会少一点）；负的、NaN 是 0，太大的是最大值
    @also_called("from_seconds_f64", "from_secs_f")
    pub fn from_secs_f64(x: f64) Duration { return .{ .ns = if (x > 0) #round(x * 1000000000.0) as u64 else 0 }; }
    @also_called("from_mins", "minutes", "mins", "from_min", "of_minutes")
    pub fn from_minutes(n: u64) Duration { return from_secs(n *| 60); }
    @also_called("hours", "from_hour", "from_hrs", "of_hours")
    pub fn from_hours(n: u64) Duration { return from_secs(n *| 3600); }
    /// n 个 24 小时；要照日历走的（跨夏令时还是同一个钟点）用 DateTime.add_days
    pub fn from_days(n: u64) Duration { return from_secs(n *| 86400); }
    @also_called("microseconds", "micros", "as_micros", "as_us", "to_us")
    pub fn us(self: Duration) u64 {
        return self.ns / 1000;
    }
    @also_called("milliseconds", "millis", "as_millis", "to_ms", "as_ms", "total_milliseconds")
    pub fn ms(self: Duration) u64 {
        return self.ns / 1000000;
    }
    @also_called(
        "seconds", "as_secs", "as_seconds", "as_secs_f64", "secs_f64", "total_seconds", "to_seconds", "to_secs"
    )
    pub fn secs(self: Duration) f64 {
        return (self.ns as f64) / 1000000000.0;
    }
    @also_called("mins", "as_minutes", "total_minutes", "to_minutes")
    pub fn minutes(self: Duration) f64 {
        return self.secs() / 60;
    }
    @also_called("as_hours", "total_hours", "to_hours")
    pub fn hours(self: Duration) f64 {
        return self.secs() / 3600;
    }

    /// 几个 24 小时（带小数）；照日历数天数的用 Date 相减
    @also_called("to_days", "as_days", "total_days", "num_days")
    pub fn days(self: Duration) f64 { return self.hours() / 24.0; }
    @also_called("plus")
    pub fn add(self: Duration, o: Duration) Duration {
        return .{ .ns = self.ns +| o.ns };
    }
    pub fn operator+(a: Duration, b: Duration) Duration { return a.add(b); }
    pub fn operator*(a: Duration, n: u64) Duration { return .{ .ns = a.ns *| n }; }
    pub fn operator/(a: Duration, n: u64) Duration { return .{ .ns = a.ns / n }; }
    /// 是几倍：done / total 是走了几成
    pub fn operator/(a: Duration, b: Duration) f64 { return a.ns as f64 / b.ns as f64; }
    /// 不会是负的：小的减大的是 0
    pub fn operator-(a: Duration, b: Duration) Duration { return .{ .ns = a.ns -| b.ns }; }

    /// 从文字读（命令行、配置里写的）：数带着单位，几段接着写也行——"200ms"、"1.5s"、"2m05s"、"1h30m"、"2d"。
    /// 单位是 ns、us（µs）、ms、s、m、h、d；format 写的都读得回。没写单位的（多少什么？）、负的是 error.syntax
    @also_called("from_text", "from_string", "parse_duration")
    pub fn parse(text: []const u8) !Duration {
        var rest = text.trim();
        if (rest.len == 0) return error.syntax;
        var sum: u64 = 0;
        while (rest.len != 0) {
            var n: usize = 0;
            while (n < rest.len and rest[n] >= '0' and rest[n] <= '9') n += 1;
            if (n == 0) return error.syntax;
            const whole = fmt.parse_int(u64, rest[0..n], 10) catch return error.syntax;
            var part: u64 = 0; // 小数点后面，按十亿分之几算（再细的不要了）
            if (n < rest.len and rest[n] == '.') {
                n += 1;
                const from = n;
                var weight: u64 = 100_000_000;
                while (n < rest.len and rest[n] >= '0' and rest[n] <= '9') : (n += 1) {
                    part += (rest[n] - '0') as u64 * weight;
                    weight /= 10;
                }
                if (n == from) return error.syntax;
            }
            var end = n;
            while (end < rest.len and rest[end] != ' ' and !(rest[end] >= '0' and rest[end] <= '9')) end += 1;
            const unit: u64 = switch (rest[n..end]) {
                "ns" => 1,
                "us", "µs", "μs" => 1000,
                "ms" => 1_000_000,
                "s", "sec" => 1_000_000_000,
                "m", "min" => 60_000_000_000,
                "h" => 3_600_000_000_000,
                "d" => 86_400_000_000_000,
                else => return error.syntax,
            };
            sum = sum +| whole *| unit +| (part as u128 * unit / 1_000_000_000) as u64;
            rest = rest[end..].trim_start();
        }
        return .{ .ns = sum };
    }

    pub const json_text = true; // JSON 里是一段文字："300ms"、"2h"

    /// 一点不丢的写法（JSON、配置文件里），parse 读得回：整到哪个单位就用哪个——"2h"、"90s"、"1500ms"
    pub fn write_exact(self: Duration, w: io.Writer) !void {
        const n = self.ns;
        if (n == 0) return w.write("0s");
        for unit, name in [_]u64{ 3_600_000_000_000, 60_000_000_000, 1_000_000_000, 1_000_000, 1000 },
        [_][]const u8{ "h", "m", "s", "ms", "us" }
        { if (n % unit == 0) return w.print($"{n / unit}{name}"); }
        return w.print($"{n}ns");
    }

    /// 给人看的：挑合适的单位、最多三位小数（同 Go、Rust 的 Debug）："1.25s"、"14.6ms"、"320us"、"45ns"，一分钟以上 "2m05s"、"1h02m05s"
    /// {d:.1} 定小数位数（"1.3s"、"14.6ms"；不够的补 0，好对齐），一分钟以上的不看它
    pub fn format(self: Duration, w: io.Writer, spec: fmt.Spec = .{}) !void {
        var buf: [64]u8 = undefined;
        var out = io.FixedWriter.init(&buf);
        try self.shown(out.writer(), if (spec.has_precision) #min(spec.precision, 9) else null);
        var plain = spec;
        plain.has_precision = false;
        return fmt.write_str(w, out.written(), plain);
    }

    /// 排成钟表的样子：$"{left:mm:ss}"、$"{d:H:mm:ss.SSS}"、$"{d:d'天' HH:mm}"（播放器、字幕、倒计时）。字母同日期的；
    /// 写了的最大那个单位不绕回去（一个半小时写成 mm:ss 是 90:00），没写的更小的丢掉
    pub fn format_as(self: Duration, w: io.Writer, comptime pattern: []const u8) !void {
        if (comptime DatePattern.wrong_length(pattern)) |why| #compile_error(why);
        return write_length(w, self, pattern);
    }

    /// 同插值里的 {d:mm:ss}，写成一段文字
    @also_called("to_string", "as_clock", "clock", "hms", "strftime")
    pub fn to_text(
        self: Duration, a: mem.Allocator, @checked(DatePattern.wrong_length) pattern: []const u8
    ) ![]const u8 {
        if (DatePattern.wrong_length(pattern) != null) return error.bad_date_format;
        var out = List(u8).init(a);
        errdefer out.deinit();
        try write_length(out.writer(), self, pattern);
        return out.to_owned_slice();
    }

    fn shown(self: Duration, w: io.Writer, digits: ?u32) !void {
        const n = self.ns;
        if (n >= 60_000_000_000) {
            const s = n / 1_000_000_000;
            if (s >= 3600) return w.print($"{s / 3600}h{s % 3600 / 60:02}m{s % 60:02}s");
            return w.print($"{s / 60}m{s % 60:02}s");
        }
        const unit = if (n >= 1_000_000_000) 1_000_000_000 as u64
            else if (n >= 1_000_000) 1_000_000
            else if (n >= 1000) 1000
            else 1;
        const part = n % unit * 1000 / unit; // 千分之几
        if (digits) |k| try fmt.write_f64(w, n as f64 / unit as f64, .{ .has_precision = true, .precision = k })
        else if (part == 0) try w.print($"{n / unit}")
        else if (part % 100 == 0) try w.print($"{n / unit}.{part / 100}")
        else if (part % 10 == 0) try w.print($"{n / unit}.{part / 10:02}")
        else try w.print($"{n / unit}.{part:03}");
        return w.write(if (unit == 1) "ns" else if (unit == 1000) "us" else if (unit == 1_000_000) "ms" else "s");
    }
};

// 虚拟的时钟（io.SimIo 的 run 里指向模拟的时钟：Instant.now() 读它，看时间的代码在模拟里拿到确定的时间）；平常是空
pub threadlocal var virtual_clock: ?*const u64 = null;
/// 虚拟的时钟是 0 纳秒时墙上是哪一刻（1970 年起的毫秒）：模拟里 DateTime.now_utc()、unix_ms() 也跟着虚拟的时钟走
pub threadlocal var virtual_wall: i64 = 0;

/// 单调时钟上的一刻（只拿来和别的时刻比）：量用了多久（elapsed，一段段地量用 lap）、定个截止时间（Instant.now() + d，left 是还剩多久，
/// is_past 是过了没有）
@also_called("Timer", "Stopwatch", "StopWatch", "Clock", "perf_counter", "PerformanceCounter")
@derive(.eq, .order, .hash)
pub const Instant = struct {
    ns: u64,

    pub fn now() Instant {
        if (virtual_clock) |c| return .{ .ns = c.* };
        return .{ .ns = monotonic_ns() };
    }

    @also_called("plus", "after", "checked_add")
    pub fn add(self: Instant, d: Duration) Instant {
        return .{ .ns = self.ns +| d.ns };
    }
    pub fn operator+(a: Instant, d: Duration) Instant { return a.add(d); }
    /// 早的减晚的是 0，同 since
    pub fn operator-(a: Instant, b: Instant) Duration { return a.since(b); }
    /// 再往前 d 的那一刻
    pub fn operator-(a: Instant, d: Duration) Instant { return .{ .ns = a.ns -| d.ns }; }

    /// 离这一刻还有多久；过了是 0
    @also_called("remaining", "time_left", "until", "remaining_time")
    pub fn left(self: Instant) Duration {
        return self.since(Instant.now());
    }

    @also_called("passed", "expired", "has_passed", "is_expired")
    pub fn is_past(self: Instant) bool {
        return Instant.now() >= self;
    }

    // 从 earlier 到 self 过了多久（earlier 更晚时是 0）
    @also_called("duration_since")
    pub fn since(self: Instant, earlier: Instant) Duration {
        return .{ .ns = if (self.ns > earlier.ns) self.ns - earlier.ns else 0 };
    }
    @also_called("read")
    pub fn elapsed(self: Instant) Duration {
        return Instant.now().since(self);
    }

    /// 一段段地量：给出上一次到现在多久，从现在重新算起
    @also_called("restart", "reset")
    pub fn lap(self: *Instant) Duration {
        const now = Instant.now();
        const d = now.since(self.*);
        self.* = now;
        return d;
    }
};

// UTC 或者带偏移的日历时间；插值里写成 RFC 3339（2000-02-29T12:30:00Z、2000-02-29T20:30:00+08:00）
pub const DateTime = struct {
    pub const json_text = true; // JSON 里是字符串："2026-12-26T09:30:00+08:00"
    pub const json_schema = "{\"type\":\"string\",\"format\":\"date-time\"}";

    year: i32,
    month: u8,
    day: u8,
    hour: u8 = 0, // 只写年月日的是那天零点
    minute: u8 = 0,
    second: u8 = 0,
    offset: i32 = 0, // 比 UTC 早几秒（东八区是 28800）；上面几个是这个偏移下的
    nanos: u32 = 0, // 不满一秒的（纳秒，0～999_999_999）

    /// 哪年哪月哪日几点几分几秒，按 UTC：time.DateTime.of(2026, 12, 31, 20, 30)。没有的时刻 debug 档停下；别人给的字用 parse
    @also_called("init", "new", "create", "make", "ymd_hms")
    pub fn of(year: i32, month: u8, day: u8, hour: u8 = 0, minute: u8 = 0, second: u8 = 0) DateTime {
        if (builtin.mode == .debug) {
            if (!Date.exists(year, month, day) or hour > 23 or minute > 59 or second > 59) #panic("no such time");
        }
        return .{ .year, .month, .day, .hour, .minute, .second };
    }

    /// 现在，到微秒：数据库的时间列也只到微秒，写进去再读出来还相等。只要到秒的接一个 .start_of(.second)
    @also_called("utc_now", "utcnow", "utc")
    pub fn now_utc() DateTime {
        return DateTime.from_unix_us(unix_us());
    }

    // 现在的本地时间，到微秒（偏移按系统的时区设置，含夏令时）
    @also_called("now")
    pub fn now_local() DateTime {
        return DateTime.now_utc().to_local();
    }

    /// Unix 时间（秒）→ 本机时区的日历时间，夏令时照那一刻的
    pub fn from_unix_local(t: i64) DateTime { return DateTime.from_unix(t, local_offset(t)); }

    // Unix 时间（1970-01-01 起的秒，可以是负的）→ 日历时间，offset 是那里比 UTC 早多少秒（Howard Hinnant 的 civil_from_days）
    @also_called("from_timestamp")
    pub fn from_unix(t: i64, offset: i32 = 0) DateTime {
        const local = t + offset;
        const days = num.div_floor(local, 86400);
        const secs = local - days * 86400;
        const z = days + 719468;
        const era = num.div_floor(z, 146097);
        const doe = z - era * 146097;
        const yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
        const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        const mp = (5 * doy + 2) / 153;
        const d = doy - (153 * mp + 2) / 5 + 1;
        const m = if (mp < 10) mp + 3 else mp - 9;
        const y = yoe + era * 400 + (if (m <= 2) 1 else 0) as i64;
        return .{
            .year = y as i32,
            .month = m as u8,
            .day = d as u8,
            .hour = (secs / 3600) as u8,
            .minute = (secs % 3600 / 60) as u8,
            .second = (secs % 60) as u8,
            .offset
        };
    }

    /// 1970 年起的毫秒（JavaScript 的 Date、别的服务给的时间戳）→ UTC 的日历时间
    @also_called("from_timestamp_ms", "from_unix_millis", "from_epoch_ms")
    pub fn from_unix_ms(t: i64) DateTime { return DateTime.from_unix_us(t * 1000); }

    /// 1970 年起的微秒 → UTC 的日历时间
    @also_called("from_timestamp_us", "from_unix_micros", "from_timestamp_micros")
    pub fn from_unix_us(t: i64) DateTime {
        const whole = num.div_floor(t, 1_000_000);
        return DateTime.from_unix(whole).with_nanos((t - whole * 1_000_000) as u32 * 1000);
    }

    /// → 1970 年起的毫秒，不满一毫秒的丢掉
    @also_called("timestamp_ms", "unix_ms", "to_unix_millis", "get_time", "epoch_ms")
    pub fn to_unix_ms(self: DateTime) i64 { return self.to_unix() * 1000 + (self.nanos / 1_000_000) as i64; }

    /// → 1970 年起的微秒
    @also_called("timestamp_us", "to_unix_micros", "timestamp_micros")
    pub fn to_unix_us(self: DateTime) i64 { return self.to_unix() * 1_000_000 + (self.nanos / 1000) as i64; }

    /// 换掉不满一秒的那点
    @also_called("replace_nanosecond", "with_nanosecond", "with_micros")
    pub fn with_nanos(self: DateTime, nanos: u32) DateTime { return .{ ..self, .nanos }; }

    // → Unix 时间，不满一秒的丢掉（days_from_civil，减去偏移）
    @also_called("timestamp", "unix", "to_epoch_second", "epoch_seconds")
    pub fn to_unix(self: DateTime) i64 {
        const y = (self.year as i64) - (if (self.month <= 2) 1 else 0) as i64;
        const era = num.div_floor(y, 400);
        const yoe = y - era * 400;
        const m = self.month as i64;
        const mp = if (m > 2) m - 3 else m + 9;
        const doy = (153 * mp + 2) / 5 + (self.day as i64) - 1;
        const doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
        const days = era * 146097 + doe - 719468;
        return days * 86400
            + (self.hour as i64) * 3600
            + (self.minute as i64) * 60
            + (self.second as i64) - (self.offset as i64);
    }

    // 比的是时刻，不看偏移怎么写：2000-01-01T08:00:00+08:00 == 2000-01-01T00:00:00Z（数据库里比也是这样）
    pub fn operator==(a: DateTime, b: DateTime) bool { return a.nanos == b.nanos and a.to_unix() == b.to_unix(); }
    pub fn operator<(a: DateTime, b: DateTime) bool {
        const x = a.to_unix();
        const y = b.to_unix();
        return x < y or x == y and a.nanos < b.nanos;
    }
    pub fn hash(self: DateTime) u64 {
        return if (self.nanos == 0) #hash(self.to_unix()) else #hash(.{ self.to_unix(), self.nanos });
    }

    /// 晚的减早的，隔了多久。时长没有负的：反过来减是 0，要带正负号的用 seconds_until
    pub fn operator-(later: DateTime, earlier: DateTime) Duration {
        const s = earlier.seconds_until(later);
        if (s < 0) return .{};
        const whole = s as u64 *| 1_000_000_000 +| later.nanos as u64;
        return .{ .ns = whole -| earlier.nanos as u64 };
    }
    /// 往后、往前挪一段，偏移照旧
    pub fn operator+(self: DateTime, d: Duration) DateTime {
        const n = self.nanos as u64 + d.ns % 1_000_000_000;
        return self.add_seconds((d.ns / 1_000_000_000 + n / 1_000_000_000) as i64)
            .with_nanos((n % 1_000_000_000) as u32);
    }
    pub fn operator-(self: DateTime, d: Duration) DateTime {
        const part = (d.ns % 1_000_000_000) as u32;
        const borrow = self.nanos < part;
        return self.add_seconds(-((d.ns / 1_000_000_000) as i64) - (if (borrow) 1 else 0) as i64)
            .with_nanos(if (borrow) self.nanos + 1_000_000_000 - part else self.nanos - part);
    }

    /// 同一天的几点，偏移照旧：now.at(9, 30) 是今天上午九点半（now 是本地的，它也是）
    @also_called("with_time", "set_time", "replace_time", "with_hour")
    pub fn at(self: DateTime, hour: u8 = 0, minute: u8 = 0, second: u8 = 0) DateTime {
        return self.date().at(hour, minute, second, self.offset);
    }

    // 同一个时刻换成别的偏移下的写法
    pub fn in_offset(self: DateTime, offset: i32) DateTime {
        return DateTime.from_unix(self.to_unix(), offset).with_nanos(self.nanos);
    }

    /// 同一个时刻写成本机时区的（文件的修改时间、数据库里存的 UTC 给人看时）
    @also_called("local", "as_local", "to_local_time", "localtime", "local_time", "in_local", "toLocaleString")
    pub fn to_local(self: DateTime) DateTime {
        return DateTime.from_unix_local(self.to_unix()).with_nanos(self.nanos);
    }

    /// 同一个时刻在那个时区的墙上时间（时区用 io.time_zone(a, "Asia/Shanghai") 拿）
    @also_called("to_zone", "astimezone", "with_time_zone", "with_zone", "to_timezone", "in_time_zone", "convert_tz")
    pub fn in_zone(self: DateTime, zone: *const Zone) DateTime {
        return zone.at(self.to_unix()).with_nanos(self.nanos);
    }

    // ---- 加减、差、哪一天（ORM 的查询里同名的方法翻成 SQL 的日期函数）：偏移照旧

    pub fn add_seconds(self: DateTime, n: i64) DateTime {
        return DateTime.from_unix(self.to_unix() + n, self.offset).with_nanos(self.nanos);
    }

    pub fn add_minutes(self: DateTime, n: i64) DateTime {
        return self.add_seconds(n * 60);
    }

    pub fn add_hours(self: DateTime, n: i64) DateTime {
        return self.add_seconds(n * 3600);
    }

    @also_called("plus_days")
    pub fn add_days(self: DateTime, n: i64) DateTime {
        return self.add_seconds(n * 86400);
    }

    /// 加几个月：日子超过那个月的天数时取月底（1 月 31 日加一个月是 2 月 28 / 29 日，同 PostgreSQL、MySQL）
    pub fn add_months(self: DateTime, n: i64) DateTime {
        var d = self;
        const ym = shift_month(self.year, self.month, n);
        d.year = ym.year;
        d.month = ym.month;
        d.day = self.day.min(days_in_month(ym.year, ym.month));
        return d;
    }

    pub fn add_years(self: DateTime, n: i64) DateTime {
        return self.add_months(n * 12);
    }

    /// 到 later 过了几秒，两边都只看整秒（later 在前面时是负的）；要精确的用减：later - earlier
    @also_called("diff")
    pub fn seconds_until(self: DateTime, later: DateTime) i64 {
        return later.to_unix() - self.to_unix();
    }

    /// 去掉比它小的那几样：start_of(.hour) 是这个钟头的整点，start_of(.week) 是这个星期一的零点；偏移照旧
    @also_called(
        "truncate", "trunc", "truncated_to", "truncate_to", "date_trunc", "floor", "start_of_day", "start_of_month",
        "start_of_week",
        "start_of_hour", "start_of_year", "start_of_second", "begin_of"
    )
    pub fn start_of(self: DateTime, unit: enum { second, minute, hour, day, week, month, year }) DateTime {
        var d = self;
        d.nanos = 0;
        if (unit == .second) return d;
        if (unit == .week) d = d.add_days(-(d.weekday() as i64));
        d.second = 0;
        if (unit != .minute) d.minute = 0;
        if (unit != .minute and unit != .hour) d.hour = 0;
        if (unit == .month or unit == .year) d.day = 1;
        if (unit == .year) d.month = 1;
        return d;
    }

    /// 这个偏移下的几点几分
    @also_called("time", "clock", "to_time", "local_time", "to_local_time")
    pub fn time_of_day(self: DateTime) TimeOfDay {
        return .{ .hour = self.hour, .minute = self.minute, .second = self.second, .nanos = self.nanos };
    }

    /// 这个偏移下的那一天
    pub fn date(self: DateTime) Date {
        return .{ .year = self.year, .month = self.month, .day = self.day };
    }

    /// 星期几：星期一是 0（同 Date.weekday）
    @also_called("day_of_week", "isoweekday", "iso_weekday", "get_day")
    pub fn weekday(self: DateTime) u8 {
        return self.date().weekday();
    }

    /// 一年里的第几天（1 月 1 日是 1）
    @also_called("year_day")
    pub fn day_of_year(self: DateTime) u16 {
        return self.date().day_of_year();
    }

    // RFC 3339 / ISO 8601：2024-05-06、2024-05-06T07:08:09、带小数秒（到纳秒，再往后的丢掉）、Z 或者 ±HH:MM（没写当 UTC）；
    // 日期之间的 T 也认空格；偏移写 ±HH:MM 或 ±HH（PG 的）。月日时分秒超范围、格式不对是 error.syntax
    @also_called("from_iso_format")
    pub fn parse(s: []const u8) !DateTime {
        var p = DateParser{ .s };
        var d = DateTime{ .year = 0, .month = 1, .day = 1, .hour = 0, .minute = 0, .second = 0 };
        d.year = (try p.digits(4)) as i32;
        try p.expect('-');
        d.month = (try p.digits(2)) as u8;
        try p.expect('-');
        d.day = (try p.digits(2)) as u8;
        if (!Date.exists(d.year, d.month, d.day)) return error.syntax;
        if (p.done()) return d;
        if (!p.eat('T') and !p.eat('t') and !p.eat(' ')) return error.syntax;
        const t = try p.time_of_day(true);
        d.hour = t.hour;
        d.minute = t.minute;
        d.second = t.second;
        d.nanos = t.nanos;
        if (p.eat('Z') or p.eat('z')) {
            d.offset = 0;
        } else if (!p.done()) {
            const sign: i32 = if (p.eat('+')) 1 else if (p.eat('-')) -1 else return error.syntax;
            const oh = try p.digits(2);
            // 分钟：±HH:MM（RFC 3339），PostgreSQL 的 timestamptz 文本常只有 ±HH（+00），也认；±HHMM（没有冒号）是语法错误
            var om: u64 = 0;
            if (!p.done()) {
                try p.expect(':');
                om = try p.digits(2);
            }
            if (oh > 23 or om > 59) return error.syntax;
            d.offset = sign * ((oh * 3600 + om * 60) as i32);
        }
        if (!p.done()) return error.syntax;
        return d;
    }

    pub fn format(self: DateTime, w: io.Writer) !void {
        try w.print($"{self.year:04}-{self.month:02}-{self.day:02}T{self.hour:02}:{self.minute:02}:{self.second:02}");
        try write_fraction(w, self.nanos);
        if (self.offset == 0) return w.write("Z");
        const a = if (self.offset < 0) -self.offset else self.offset;
        const sign: []const u8 = if (self.offset < 0) "-" else "+";
        return w.print($"{sign}{a / 3600:02}:{a % 3600 / 60:02}");
    }

    /// 按格式写成文字：`try t.to_text(a, "yyyy-MM-dd HH:mm")`、"yyyy年MM月dd日"；写的是它自己的墙上时间（不换时区）。格式见 DatePart
    /// names：月份、星期、上午下午叫什么（"MMMM d, EEEE" 这种格式才用到），默认英文，中文给 &time.chinese
    @also_called("strftime", "to_string")
    pub fn to_text(
        self: DateTime, a: mem.Allocator, @checked(DatePattern.wrong) pattern: []const u8,
        names: *const DateNames = &english
    ) ![]const u8 {
        return text_of(a, self, pattern, true, names);
    }

    /// 写在插值里的格式：$"{t:yyyy-MM-dd HH:mm}"（名字是英文的；要中文的用 to_text）。写错的格式是编译错误
    pub fn format_as(self: DateTime, w: io.Writer, comptime pattern: []const u8) !void {
        if (comptime DatePattern.wrong(pattern)) |why| #compile_error(why);
        return write_text(w, self, pattern, &english);
    }

    /// to_text 倒过来：照格式读，`try DateTime.from_text("12/30/2026 9:05 PM", "MM/dd/yyyy h:mm a")`。对不上、日子不存在、
    /// 星期和日期对不上是 error.syntax；格式写错是 error.bad_date_format。格式里没有的是 1970-01-01 零点；yy 是 1969～2068。
    /// 字母不分大小写；offset 是这个时间比 UTC 早几秒（本地的写 time.local_offset(…)）
    @also_called("strptime", "parse_as", "parse_exact", "parse_with", "parse_from_str", "parse_format")
    pub fn from_text(
        s: []const u8, @checked(DatePattern.wrong) pattern: []const u8, names: *const DateNames = &english,
        offset: i32 = 0
    ) !DateTime {
        return read_text(s, pattern, true, names, offset);
    }
};

/// 日期写成文字的格式（to_text）：yyyy、MM、dd、HH、mm、ss 是年、月、日、时（0–23）、分、秒，都补零；别的字原样写，
/// 只是 ASCII 字母要放在单引号里（yyyy-MM-dd'T'HH:mm:ss；'' 是一个单引号）——写错的字母是错误，不会悄悄原样出来。
/// 给人看的还有（写法同 Java、.NET 的）：yy 两位的年，M、d、H、m、s 不补零，hh、h 是 12 小时的时、a 是上午下午，
/// MMM、MMMM 是月份的短名、全名（Mar、March），EEE、EEEE 是星期的短名、全名（Wed、Wednesday；照 C#、moment 写 ddd、dddd 也认），
/// Z 是时区 +0800（日志、git、邮件头里的），XXX 是 +08:00（UTC 是 Z）；读的时候哪种写法都认。
/// SSS、SSSSSS、SSSSSSSSS 是不满一秒的：毫秒、微秒、纳秒（HH:mm:ss.SSS），多出来的位数丢掉
pub const DatePart = union(enum) {
    year, month, day, hour, minute, second, text: []const u8, // 这几样别处也认（SQL 的日期函数、一格格填的日期框）
    short_year, bare_month, bare_day, bare_hour, bare_minute, bare_second, half_hour, bare_half_hour, half, month_short,
    month_name, weekday_short, weekday_name, zone, zone_colon, milli, micro, nano,

    // 只有 to_text 认的
    fn for_people(self: *const DatePart) bool {
        return self.* not in .{ .year, .month, .day, .hour, .minute, .second } and self.* is not .text;
    }

    fn of_day(self: *const DatePart) bool {
        return self.* in .{
            .hour, .minute, .second, .bare_hour, .bare_minute, .bare_second, .half_hour, .bare_half_hour, .half, .zone,
            .zone_colon, .milli, .micro, .nano
        };
    }
};

/// 月份、星期叫什么：星期从星期一起（同 weekday）
pub const DateNames = struct {
    months: [12][]const u8,
    months_short: [12][]const u8,
    weekdays: [7][]const u8,
    weekdays_short: [7][]const u8,
    halves: [2][]const u8 // 上午、下午
};

pub const english = DateNames{
    .months = .{
        "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November",
        "December"
    },
    .months_short = .{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" },
    .weekdays = .{ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" },
    .weekdays_short = .{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" },
    .halves = .{ "AM", "PM" }
};

pub const chinese = DateNames{
    .months = .{
        "一月", "二月", "三月", "四月", "五月", "六月", "七月", "八月", "九月", "十月", "十一月", "十二月"
    },
    .months_short = .{ "1月", "2月", "3月", "4月", "5月", "6月", "7月", "8月", "9月", "10月", "11月", "12月" },
    .weekdays = .{ "星期一", "星期二", "星期三", "星期四", "星期五", "星期六", "星期日" },
    .weekdays_short = .{ "周一", "周二", "周三", "周四", "周五", "周六", "周日" },
    .halves = .{ "上午", "下午" }
};

const pattern_help = "this isn't a date pattern: 'yyyy-MM-dd HH:mm:ss' and the like (MMM Dec, MMMM December, EEE Thu, h and a 9 PM, Z +0800, XXX +08:00; time.DatePart lists the letters), other letters go in single quotes: 'yyyy-MM-dd''T''HH:mm'";

const length_help = "a Duration is days, hours, minutes and seconds: 'H:mm:ss', 'mm:ss.SSS', \"d'd' HH:mm\" (other letters go in single quotes)";

/// 一段一段拆格式（to_text 用；别处要把同一个格式翻成自己的写法也用它，比如 SQL 的日期函数）
pub const DatePattern = struct {
    rest: []const u8,

    pub fn next(self: *DatePattern) !?DatePart {
        const s = self.rest;
        if (s.len == 0) return null;
        if (s[0] == '\'') { // 引号里的原样；挨着的两个是一个单引号
            var end: usize = 1;
            while (end < s.len and s[end] != '\'') end += 1;
            if (end == s.len) return error.bad_date_format;
            self.rest = s[end + 1 ..];
            return .{ .text = if (end == 1) s[0..1] else s[1..end] };
        }
        if (ascii.is_alpha(s[0])) {
            var n: usize = 1;
            while (n < s.len and s[n] == s[0]) n += 1;
            self.rest = s[n..];
            return switch (s[0..n]) {
                "yyyy" => .year,
                "MM" => .month,
                "dd" => .day,
                "HH" => .hour,
                "mm" => .minute,
                "ss" => .second,
                "yy" => .short_year,
                "M" => .bare_month,
                "MMM" => .month_short,
                "MMMM" => .month_name,
                "d" => .bare_day,
                "EEE", "ddd" => .weekday_short,
                "EEEE", "dddd" => .weekday_name,
                "H" => .bare_hour,
                "hh" => .half_hour,
                "h" => .bare_half_hour,
                "m" => .bare_minute,
                "s" => .bare_second,
                "a" => .half,
                "Z" => .zone,
                "XXX", "zzz" => .zone_colon,
                "SSS" => .milli,
                "SSSSSS" => .micro,
                "SSSSSSSSS" => .nano,
                else => error.bad_date_format,
            };
        }
        var end: usize = 1;
        while (end < s.len and s[end] != '\'' and !ascii.is_alpha(s[end])) end += 1;
        self.rest = s[end..];
        return .{ .text = s[0..end] };
    }

    /// 写给人看的格式哪里不对（DateTime 的；不对的是 null）：to_text、from_text、{t:…} 收到写错的就说它
    pub fn wrong(pattern: []const u8) ?[]const u8 {
        if (valid(pattern, true, true))
            return if (month_as_minute(pattern)) "'mm' is minutes: a month is 'MM'" else null;
        return known_slip(pattern) ?? pattern_help;
    }

    // 常见的写错：认得出来的说怎么改
    fn known_slip(pattern: []const u8) ?[]const u8 {
        var i: usize = 0;
        while (i < pattern.len) {
            const from = i;
            while (i < pattern.len and pattern[i] == 'S') i += 1;
            if (i == from) { i += 1; continue; }
            if (i - from not in .{ 3, 6, 9 })
                return "seconds are 'ss', in small letters; the part under a second is 'SSS' (or SSSSSS, SSSSSSSSS)";
        }
        for x in [_][2][]const u8{
            .{ "%", "it's written with letters, not strftime's '%': 'yyyy-MM-dd HH:mm:ss'" },
            .{ "YY", "a year is 'yyyy', in small letters" }, .{ "DD", "a day is 'dd', in small letters" },
            .{ "A", "AM / PM is 'a', in small letters" }
        } { if (pattern.contains(x[0])) return x[1]; }
        return null;
    }

    // "yyyy-mm-dd"：分钟挨着年、日，前面又不是小时——是把月写成分钟了
    fn month_as_minute(pattern: []const u8) bool {
        var it = DatePattern{ .rest = pattern };
        var last: ?DatePart = null;
        while (it.next() catch null) |p| {
            if (p is .text) continue;
            const of_date = p in .{ .year, .short_year, .day, .bare_day };
            if (last) |q| {
                if (q in .{ .minute, .bare_minute } and of_date) return true;
                if (q in .{ .year, .short_year, .day, .bare_day } and p in .{ .minute, .bare_minute }) return true;
                // 前面是小时的分钟（HH:mm dd/MM）不算
                if (q in .{ .hour, .bare_hour, .half_hour, .bare_half_hour } and p in .{ .minute, .bare_minute }) {
                    last = q;
                    continue;
                }
            }
            last = p;
        }
        return false;
    }

    /// 同 wrong，给没有钟点的 Date 的
    pub fn wrong_date(pattern: []const u8) ?[]const u8 {
        if (valid(pattern, false, true)) return null;
        return wrong(pattern) ?? "a Date has no time of day: a DateTime has";
    }

    /// 同 wrong，给没有日期的 TimeOfDay 的
    pub fn wrong_time(pattern: []const u8) ?[]const u8 {
        if (wrong(pattern)) |why| return why;
        var it = DatePattern{ .rest = pattern };
        while (it.next() catch null) |p| {
            if (p is .text) continue;
            if (!p.of_day() or p in .{ .zone, .zone_colon })
                return "a TimeOfDay is only hours, minutes and seconds: a DateTime has the day";
        }
        return null;
    }

    /// 同 wrong，给时长（Duration）的：天、时、分、秒和不满一秒的
    pub fn wrong_length(pattern: []const u8) ?[]const u8 {
        var it = DatePattern{ .rest = pattern };
        while (true) {
            const p = (it.next() catch return known_slip(pattern) ?? length_help) ?? return null;
            switch (p) {
                .text, .day, .bare_day, .hour, .bare_hour, .minute, .bare_minute, .second, .bare_second, .milli, .micro,
                .nano => {},
                .month, .bare_month => return "minutes are 'mm', in small letters ('MM' is a month)",
                .half_hour, .bare_half_hour, .half => return "a length of time has no morning: hours are 'HH' or 'H'",
                else => return length_help
            }
        }
    }

    /// 格式写得对不对（编译期也能调：comptime 里先查一遍）；has_time：给的是 DateTime，能写时分秒。
    /// for_people：能写给人看的那些（不补零的、名字）；不写只认补零的六样——要翻成 SQL、要一格格填的认不了别的
    pub fn valid(pattern: []const u8, has_time: bool, for_people: bool = false) bool {
        var it = DatePattern{ .rest = pattern };
        while (true) {
            const p = (it.next() catch return false) ?? return true;
            if (!has_time and p.of_day() or !for_people and p.for_people()) return false;
        }
    }
};

fn text_of(
    a: mem.Allocator, d: DateTime, pattern: []const u8, has_time: bool, names: *const DateNames
) ![]const u8 {
    if (!DatePattern.valid(pattern, has_time, true)) return error.bad_date_format;
    var out = List(u8).init(a);
    errdefer out.deinit();
    try write_text(out.writer(), d, pattern, names);
    return out.to_owned_slice();
}

// 时长照格式写：先看写了哪几个单位，大的先拿走，剩下的归小的
fn write_length(w: io.Writer, d: Duration, pattern: []const u8) !void {
    var has = [4]bool{ false, false, false, false }; // 天、时、分、秒
    var it = DatePattern{ .rest = pattern };
    while (try it.next()) |p| {
        switch (p) {
            .day, .bare_day => has[0] = true,
            .hour, .bare_hour => has[1] = true,
            .minute, .bare_minute => has[2] = true,
            .second, .bare_second => has[3] = true,
            else => {}
        }
    }
    var left = d.ns;
    var n: [4]u64 = undefined;
    for *x, unit, on in &n, [_]u64{ 86_400_000_000_000, 3_600_000_000_000, 60_000_000_000, 1_000_000_000 }, has {
        x.* = if (on) left / unit else 0;
        if (on) left %= unit;
    }
    it = .{ .rest = pattern };
    while (try it.next()) |p| {
        switch (p) {
            .day => try w.print($"{n[0]:02}"),
            .bare_day => try w.print($"{n[0]}"),
            .hour => try w.print($"{n[1]:02}"),
            .bare_hour => try w.print($"{n[1]}"),
            .minute => try w.print($"{n[2]:02}"),
            .bare_minute => try w.print($"{n[2]}"),
            .second => try w.print($"{n[3]:02}"),
            .bare_second => try w.print($"{n[3]}"),
            .milli => try w.print($"{left % 1_000_000_000 / 1_000_000:03}"),
            .micro => try w.print($"{left % 1_000_000_000 / 1000:06}"),
            .nano => try w.print($"{left % 1_000_000_000:09}"),
            .text => |t| try w.write(t),
            else => return error.bad_date_format
        }
    }
}

fn write_text(w: io.Writer, d: DateTime, pattern: []const u8, names: *const DateNames) !void {
    var it = DatePattern{ .rest = pattern };
    while (try it.next()) |p| {
        switch (p) {
            .year => {
                const y = #abs(d.year) as u32;
                if (d.year < 0) try w.write("-");
                try w.print($"{y:04}");
            },
            .month => try w.print($"{d.month:02}"),
            .day => try w.print($"{d.day:02}"),
            .hour => try w.print($"{d.hour:02}"),
            .minute => try w.print($"{d.minute:02}"),
            .second => try w.print($"{d.second:02}"),
            .milli => try w.print($"{d.nanos / 1_000_000:03}"),
            .micro => try w.print($"{d.nanos / 1000:06}"),
            .nano => try w.print($"{d.nanos:09}"),
            .short_year => try w.print($"{#abs(d.year) as u32 % 100:02}"),
            .bare_month => try w.print($"{d.month}"),
            .bare_day => try w.print($"{d.day}"),
            .bare_hour => try w.print($"{d.hour}"),
            .bare_minute => try w.print($"{d.minute}"),
            .bare_second => try w.print($"{d.second}"),
            .half_hour => try w.print($"{(d.hour + 11) % 12 + 1:02}"),
            .bare_half_hour => try w.print($"{(d.hour + 11) % 12 + 1}"),
            .half => try w.write(names.halves[if (d.hour < 12) 0 else 1]),
            .month_short => try w.write(names.months_short[d.month - 1]),
            .month_name => try w.write(names.months[d.month - 1]),
            .weekday_short => try w.write(names.weekdays_short[d.weekday()]),
            .weekday_name => try w.write(names.weekdays[d.weekday()]),
            .zone, .zone_colon => {
                const minutes = #abs(d.offset) as u32 / 60;
                if (p is .zone_colon and d.offset == 0) { try w.write("Z"); continue; }
                try w.write(if (d.offset < 0) "-" else "+");
                try w.print($"{minutes / 60:02}{if (p is .zone_colon) ":" else ""}{minutes % 60:02}");
            },
            .text => |t| try w.write(t),
        }
    }
}

// 照格式读
fn read_text(s: []const u8, pattern: []const u8, has_time: bool, names: *const DateNames, offset: i32) !DateTime {
    if (!DatePattern.valid(pattern, has_time, true)) return error.bad_date_format;
    var d = DateTime{ .year = 1970, .month = 1, .day = 1, .hour = 0, .minute = 0, .second = 0, .offset };
    var rest = s;
    var it = DatePattern{ .rest = pattern };
    var half: ?u8 = null; // 0 上午、1 下午
    var twelve = false; // 时是 12 小时的
    var weekday: ?u8 = null;
    while (try it.next()) |p| {
        switch (p) {
            .year => { d.year = (try take_number(&rest, 4, 4)) as i32; },
            .short_year => {
                const y = (try take_number(&rest, 2, 2)) as i32;
                d.year = if (y < 69) 2000 + y else 1900 + y;
            },
            .month => { d.month = try two_digits(&rest, 2); },
            .bare_month => { d.month = try two_digits(&rest, 1); },
            .day => { d.day = try two_digits(&rest, 2); },
            .bare_day => { d.day = try two_digits(&rest, 1); },
            .hour => { d.hour = try two_digits(&rest, 2); },
            .bare_hour => { d.hour = try two_digits(&rest, 1); },
            .half_hour, .bare_half_hour => {
                d.hour = try two_digits(&rest, if (p is .half_hour) 2 else 1);
                twelve = true;
                if (d.hour < 1 or d.hour > 12) return error.syntax;
            },
            .minute => { d.minute = try two_digits(&rest, 2); },
            .bare_minute => { d.minute = try two_digits(&rest, 1); },
            .second => { d.second = try two_digits(&rest, 2); },
            .milli => { d.nanos = (try take_number(&rest, 3, 3)) * 1_000_000; },
            .micro => { d.nanos = (try take_number(&rest, 6, 6)) * 1000; },
            .nano => { d.nanos = try take_number(&rest, 9, 9); },
            .bare_second => { d.second = try two_digits(&rest, 1); },
            .half => { half = try take_name(&rest, &names.halves); },
            .month_short => { d.month = (try take_name(&rest, &names.months_short)) + 1; },
            .month_name => { d.month = (try take_name(&rest, &names.months)) + 1; },
            .weekday_short => { weekday = try take_name(&rest, &names.weekdays_short); },
            .weekday_name => { weekday = try take_name(&rest, &names.weekdays); },
            .zone, .zone_colon => { d.offset = try take_zone(&rest); },
            .text => |t| {
                if (!rest.starts_with(t)) return error.syntax;
                rest = rest[t.len..];
            },
        }
    }
    if (rest.len != 0) return error.syntax;
    if (twelve) d.hour = d.hour % 12 + (if (half == 1) 12 else 0);
    if (!Date.exists(d.year, d.month, d.day)) return error.syntax;
    if (d.hour > 23 or d.minute > 59 or d.second > 59) return error.syntax;
    if (weekday) |w| if (w != d.weekday()) return error.syntax;
    return d;
}

// 从 rest 开头读 least～most 位数字
fn take_number(rest: *[]const u8, least: usize, most: usize) !u32 {
    const s = rest.*;
    var n: usize = 0;
    var v: u32 = 0;
    while (n < most and n < s.len and ascii.is_digit(s[n])) : (n += 1) { v = v * 10 + (s[n] - '0'); }
    if (n < least) return error.syntax;
    rest.* = s[n..];
    return v;
}

// 时区：Z、GMT、UTC、+08:00、+0800、+08，给比 UTC 早几秒
fn take_zone(rest: *[]const u8) !i32 {
    const s = rest.*;
    for name in [_][]const u8{ "GMT", "UTC", "Z" } {
        if (s.len < name.len or !ascii.eql_ignore_case(s[0..name.len], name)) continue;
        rest.* = s[name.len..];
        return 0;
    }
    if (s.len == 0 or s[0] not in .{ '+', '-' }) return error.syntax;
    rest.* = s[1..];
    const hours = try take_number(rest, 2, 2);
    if (rest.*.starts_with(":")) rest.* = rest.*[1..];
    const minutes = if (rest.*.len != 0 and ascii.is_digit(rest.*[0])) try take_number(rest, 2, 2) else 0;
    if (hours > 23 or minutes > 59) return error.syntax;
    return (if (s[0] == '-') -1 else 1) * (hours * 60 + minutes) as i32 * 60;
}

fn two_digits(rest: *[]const u8, least: usize) !u8 { return (try take_number(rest, least, 2)) as u8; }

// rest 开头是哪个名字（ASCII 字母不分大小写）：都像的取最长的（“十月”和“十一月”、1月 和 11月）
fn take_name(rest: *[]const u8, names: []const []const u8) !u8 {
    const s = rest.*;
    var best: ?usize = null;
    for name, i in names, [0..) {
        if (s.len < name.len or !ascii.eql_ignore_case(s[0..name.len], name)) continue;
        if (best == null or name.len > names[best].len) best = i;
    }
    const i = best ?? return error.syntax;
    rest.* = s[names[i].len..];
    return i as u8;
}

// 只有日期（没有时分秒和时区）：数据库的 date 列、生日、账期。format 写成 2024-05-06；parse 只认 YYYY-MM-DD
@derive(.eq, .order, .hash)
pub const Date = struct {
    pub const json_text = true; // JSON 里是字符串："2026-12-31"
    pub const json_schema = "{\"type\":\"string\",\"format\":\"date\"}";
    /// 排在所有写得出来的日子前面、后面的两天（四位的年份）：没有日期的排最前、最后，写 x.date ?? time.Date.min
    pub const min = Date{ .year = 1, .month = 1, .day = 1 };
    pub const max = Date{ .year = 9999, .month = 12, .day = 31 };

    year: i32,
    month: u8,
    day: u8,

    /// 有没有这一天：2 月 30 日没有（of 遇到它停下）
    @also_called("is_valid", "valid")
    pub fn exists(year: i32, month: u8, day: u8) bool {
        return month in [1..12] and day >= 1 and day <= days_in_month(year, month);
    }

    /// 哪年哪月哪日：time.Date.of(2026, 12, 31)。没有的日子（2 月 30 日）debug 档停下；别人给的文字用 parse
    @also_called("init", "new", "ymd", "from_ymd", "create", "make", "at")
    pub fn of(year: i32, month: u8, day: u8) Date {
        if (builtin.mode == .debug) {
            if (!Date.exists(year, month, day)) #panic("no such day");
        }
        return .{ .year, .month, .day };
    }

    // 1970-01-01 起的天数（可以是负的）
    pub fn from_days(days: i64) Date {
        const d = DateTime.from_unix(days * 86400);
        return .{ .year = d.year, .month = d.month, .day = d.day };
    }

    pub fn to_days(self: Date) i64 {
        const t = DateTime{
            .year = self.year,
            .month = self.month,
            .day = self.day,
            .hour = 0,
            .minute = 0,
            .second = 0
        };
        return num.div_floor(t.to_unix(), 86400);
    }

    // 星期几：0 是星期一，6 是星期日
    pub fn weekday(self: Date) u8 {
        const w = (self.to_days() + 3).wrap(7);
        return w as u8;
    }

    pub fn add_days(self: Date, n: i64) Date {
        return Date.from_days(self.to_days() + n);
    }

    /// 加几个月：日子超过那个月的天数时取月底（同 DateTime.add_months）
    pub fn add_months(self: Date, n: i64) Date {
        const ym = shift_month(self.year, self.month, n);
        return .{ .year = ym.year, .month = ym.month, .day = self.day.min(days_in_month(ym.year, ym.month)) };
    }

    pub fn add_years(self: Date, n: i64) Date {
        return self.add_months(n * 12);
    }

    /// 到 later 隔了几天（later 在前面时是负的）；反过来是 later - self
    @also_called("days_between", "days_to", "diff", "diff_days")
    pub fn days_until(self: Date, later: Date) i64 {
        return later.to_days() - self.to_days();
    }

    /// 日期相减是隔了几天、加减一个整数是往后往前几天（同 PostgreSQL 的 date）
    pub fn operator-(later: Date, earlier: Date) i64 { return earlier.days_until(later); }
    pub fn operator+(self: Date, days: i64) Date { return self.add_days(days); }
    pub fn operator-(self: Date, days: i64) Date { return self.add_days(-days); }

    /// 一年里的第几天（1 月 1 日是 1）
    pub fn day_of_year(self: Date) u16 {
        return (self.to_days() - Date{ .year = self.year, .month = 1, .day = 1 }.to_days() + 1) as u16;
    }

    /// 今天（本地的日期，时区照系统的）
    @also_called("now")
    pub fn today() Date {
        return DateTime.now_local().date();
    }

    pub fn today_utc() Date {
        return Date.from_days(num.div_floor(unix(), 86400));
    }

    // 2024-05-06；月日超范围（含 2 月 30 日）、格式不对是 error.syntax
    pub fn parse(s: []const u8) !Date {
        if (s.len != 10) return error.syntax;
        const d = try DateTime.parse(s);
        return .{ .year = d.year, .month = d.month, .day = d.day };
    }

    pub fn format(self: Date, w: io.Writer) !void {
        try w.print($"{self.year:04}-{self.month:02}-{self.day:02}");
    }

    /// 那一天本地时间的几点：d.at_local(9, 30)。偏移照系统的时区在那一刻的算（夏令时前后不一样）
    @also_called("local", "local_time")
    pub fn at_local(self: Date, hour: u8 = 0, minute: u8 = 0, second: u8 = 0) DateTime {
        const guess = self.at(hour, minute, second).to_unix();
        const offset = local_offset(guess - local_offset(guess) as i64);
        return self.at(hour, minute, second, offset);
    }

    /// 那一天的几点：d.at() 是零点，d.at(9, 30) 是上午九点半；offset 是比 UTC 早几秒（0 是 UTC；本地的用 at_local）
    @also_called("at_time", "at_midnight", "at_start_of_day", "and_hms", "combine", "to_date_time")
    pub fn at(self: Date, hour: u8 = 0, minute: u8 = 0, second: u8 = 0, offset: i32 = 0) DateTime {
        return .{ .year = self.year, .month = self.month, .day = self.day, .hour, .minute, .second, .offset };
    }

    /// 按格式写成文字："yyyy/MM/dd"、"yyyy-MM"；格式里有时分秒是错误。格式见 DatePart
    pub fn to_text(
        self: Date, a: mem.Allocator, @checked(DatePattern.wrong_date) pattern: []const u8,
        names: *const DateNames = &english
    ) ![]const u8 {
        return text_of(a, self.at(), pattern, false, names);
    }

    /// 写在插值里的格式：$"{d:yyyy/MM/dd}"、$"{d:MMM d, EEE}"
    pub fn format_as(self: Date, w: io.Writer, comptime pattern: []const u8) !void {
        if (comptime !DatePattern.valid(pattern, false, true))
            #compile_error("this isn't a pattern for a date: 'yyyy-MM-dd', 'MMM d, EEE' and the like (time.DatePart lists the letters; the hour, minute and second are a DateTime's)");
        return write_text(w, self.at(), pattern, &english);
    }

    /// 这个星期一、这个月 1 号、今年 1 月 1 日：d.start_of(.week)
    @also_called(
        "truncate", "trunc", "truncated_to", "date_trunc", "floor", "start_of_month", "start_of_week", "start_of_year",
        "begin_of", "first_of_month"
    )
    pub fn start_of(self: Date, unit: enum { week, month, year }) Date {
        return switch (unit) {
            .week => self.add_days(-(self.weekday() as i64)),
            .month => .{ .year = self.year, .month = self.month, .day = 1 },
            .year => .{ .year = self.year, .month = 1, .day = 1 }
        };
    }

    /// 这个月有几天
    @also_called("days_of_month", "length_of_month", "month_length", "month_days")
    pub fn days_in_month(self: Date) u8 { return days_in_month(self.year, self.month); }

    /// to_text 倒过来：`try Date.from_text("2026年12月30日", "yyyy年MM月dd日")`。规矩同 DateTime.from_text
    @also_called("strptime", "parse_as", "parse_exact", "parse_with", "parse_from_str", "parse_format")
    pub fn from_text(
        s: []const u8, @checked(DatePattern.wrong_date) pattern: []const u8, names: *const DateNames = &english
    ) !Date {
        return (try read_text(s, pattern, false, names, 0)).date();
    }
};

/// 一天里的几点几分，不管哪一天、哪个时区：开门的时间、每天几点提醒、数据库的 TIME 列。
///     const open = try time.TimeOfDay.parse("09:30");
///     if (time.DateTime.now_local().time_of_day() < open) …
///     $"{open + .from_minutes(90):HH:mm}"
/// 能直接比先后、当键；加减过了午夜绕回来
@also_called("LocalTime", "NaiveTime", "TimeOnly", "PlainTime", "Clock", "Time")
@derive(.eq, .hash)
pub const TimeOfDay = struct {
    pub const json_text = true; // JSON 里是字符串："09:30:00"
    pub const json_schema = "{\"type\":\"string\"}";

    hour: u8 = 0, // 0～23
    minute: u8 = 0,
    second: u8 = 0,
    nanos: u32 = 0, // 不满一秒的（纳秒，0～999_999_999）

    const day_ns: u64 = 86_400_000_000_000;

    /// 几点几分：time.TimeOfDay.of(9, 30)。没有的时刻（25 点）debug 档停下；别人给的数先用 parse 那样的查过
    @also_called("init", "new", "hms", "from_hms", "at")
    pub fn of(hour: u8, minute: u8 = 0, second: u8 = 0) TimeOfDay {
        if (builtin.mode == .debug) {
            if (hour > 23 or minute > 59 or second > 59) #panic("no such time of day");
        }
        return .{ .hour, .minute, .second };
    }

    /// 从零点起过了多久
    @also_called("to_duration", "to_nanos", "since_start", "num_seconds_from_midnight")
    pub fn since_midnight(self: TimeOfDay) Duration {
        const s = self.hour as u64 * 3600 + self.minute as u64 * 60 + self.second as u64;
        return .{ .ns = s * 1_000_000_000 + self.nanos as u64 };
    }

    /// 零点过了 d 是几点（一天以上的绕回来）
    @also_called("from_duration", "from_seconds", "from_nanos")
    pub fn from_midnight(d: Duration) TimeOfDay {
        const ns = d.ns % day_ns;
        const s = (ns / 1_000_000_000) as u32;
        return .{
            .hour = (s / 3600) as u8, .minute = (s / 60 % 60) as u8, .second = (s % 60) as u8,
            .nanos = (ns % 1_000_000_000) as u32
        };
    }

    pub fn operator<(a: TimeOfDay, b: TimeOfDay) bool { return a.since_midnight() < b.since_midnight(); }

    /// 往后、往前挪一段，过了午夜绕回来：23:00 + 2 小时是 01:00
    pub fn operator+(self: TimeOfDay, d: Duration) TimeOfDay {
        return .from_midnight(.{ .ns = self.since_midnight().ns + d.ns % day_ns });
    }
    pub fn operator-(self: TimeOfDay, d: Duration) TimeOfDay {
        return .from_midnight(.{ .ns = self.since_midnight().ns + day_ns - d.ns % day_ns });
    }

    /// 从这时到下一个 later 还有多久：09:00 到 17:30 是 8 小时半，23:00 到 01:00 是 2 小时，一样的是 0
    @also_called("to", "time_until", "duration_until", "diff")
    pub fn until(self: TimeOfDay, later: TimeOfDay) Duration {
        return (later - self.since_midnight()).since_midnight();
    }

    /// day 那天的这个时刻；offset 是比 UTC 早几秒（0 是 UTC，本地的用 on_local）
    @also_called("at_date", "on_date", "combine", "to_date_time", "and_date")
    pub fn on(self: TimeOfDay, day: Date, offset: i32 = 0) DateTime {
        return day.at(self.hour, self.minute, self.second, offset).with_nanos(self.nanos);
    }

    /// day 那天本地时间的这个时刻
    pub fn on_local(self: TimeOfDay, day: Date) DateTime {
        return day.at_local(self.hour, self.minute, self.second).with_nanos(self.nanos);
    }

    /// 09:30、09:30:15、09:30:15.250；超范围、格式不对是 error.syntax。别的写法（9:30 PM）用 from_text
    pub fn parse(s: []const u8) !TimeOfDay {
        var p = DateParser{ .s };
        const t = try p.time_of_day(false);
        return if (p.done()) t else error.syntax;
    }

    /// 09:30:15，有小数秒的带上（三、六、九位里够用的最短那种）
    pub fn format(self: TimeOfDay, w: io.Writer) !void {
        try w.print($"{self.hour:02}:{self.minute:02}:{self.second:02}");
        return write_fraction(w, self.nanos);
    }

    /// 按格式写成文字："HH:mm"、"h:mm a"。格式见 DatePart，写了年月日的是错误
    @also_called("strftime", "to_string")
    pub fn to_text(
        self: TimeOfDay, a: mem.Allocator, @checked(DatePattern.wrong_time) pattern: []const u8,
        names: *const DateNames = &english
    ) ![]const u8 {
        if (DatePattern.wrong_time(pattern) != null) return error.bad_date_format;
        return text_of(a, self.on(epoch), pattern, true, names);
    }

    /// 写在插值里的格式：$"{t:HH:mm}"
    pub fn format_as(self: TimeOfDay, w: io.Writer, comptime pattern: []const u8) !void {
        if (comptime DatePattern.wrong_time(pattern)) |why| #compile_error(why);
        return write_text(w, self.on(epoch), pattern, &english);
    }

    /// to_text 倒过来：`try TimeOfDay.from_text("9:05 PM", "h:mm a")`。规矩同 DateTime.from_text
    @also_called("strptime", "parse_as", "parse_exact", "parse_with", "parse_from_str", "parse_format")
    pub fn from_text(
        s: []const u8, @checked(DatePattern.wrong_time) pattern: []const u8, names: *const DateNames = &english
    ) !TimeOfDay {
        if (DatePattern.wrong_time(pattern) != null) return error.bad_date_format;
        return (try read_text(s, pattern, true, names, 0)).time_of_day();
    }
};

const epoch = Date{ .year = 1970, .month = 1, .day = 1 };

// 不满一秒的，有才写：三位、六位、九位里够用的最短的那种
fn write_fraction(w: io.Writer, nanos: u32) !void {
    if (nanos % 1_000_000_000 == 0) return;
    if (nanos % 1_000_000 == 0) return w.print($".{nanos / 1_000_000:03}");
    if (nanos % 1000 == 0) return w.print($".{nanos / 1000:06}");
    return w.print($".{nanos:09}");
}

// 本地时区在时刻 t 的偏移（秒，东边是正的）。POSIX 读 tm_gmtoff，Windows 用 UCRT 的 _localtime64_s / _mkgmtime64。
pub fn local_offset(t: i64) i32 {
    return clock_local_offset(t); // 按系统：clock.windows.bsl、clock.bsl
}

// ---------------------------------------------------------------- 按名字的时区

//*
按 IANA 的名字找时区（Asia/Shanghai、America/New_York、UTC），给出任意时刻的偏移，墙上时间换回时刻时把夏令时跳过的、重复的那一段报出来：

    var ny = try io.time_zone(a, "America/New_York");   // 按名字找在 std.io（读系统的数据）
    // 用完后调用 ny.deinit()，提前返回也要释放。
    const local = ny.at(t);                         // 这个时刻在纽约的墙上时间（带偏移）
    const r = ny.resolve(.{ .year = 2024, .month = 11, .day = 3, .hour = 1, .minute = 30, .second = 0 });
    switch (r.kind) { .unique => …, .ambiguous => r.first / r.second, .skipped => … }

数据（自己定的：两个平台同一个样子——转换的时刻和每段的偏移，查的时候二分）：
- Linux 读 tzdata（TZDIR 或者 /usr/share/zoneinfo 下的 TZif，第 2 版起的 64 位那段）；最后一次转换以后照文件尾部的 POSIX TZ 规则算
- Windows 没有 tzdata 文件：运行时载进系统带的 ICU（icu.dll，Windows 10 1903 起），把 1900～2200 年的转换问出来；2200 年以后按最后一段
*//

pub const Zone = struct {
    a: mem.Allocator,
    times: []i64, // 转换的时刻（Unix 秒，升序）
    offsets: []i32, // offsets[0] 是第一次转换以前的，offsets[i + 1] 是 times[i] 以后的（秒，东边是正的）
    rule: ?Rule = null, // 最后一次转换以后照它算（TZif 尾部的 POSIX TZ 规则）；没有就一直是最后一段

    pub fn deinit(self: *Zone) void {
        mem.free(self.a, self.times);
        mem.free(self.a, self.offsets);
    }

    // 时刻 t（Unix 秒）的偏移（秒，东边是正的）
    pub fn offset_at(self: *const Zone, t: i64) i32 {
        const n = self.times.len;
        if (n == 0 or t >= self.times[n - 1]) {
            if (self.rule) |r| return r.offset_at(t);
            return self.offsets[n];
        }
        return self.offsets[self.times.upper_bound(t)]; // <= t 的转换有几个
    }

    // 时刻 t 在这个时区的墙上时间（带着那时的偏移）
    pub fn at(self: *const Zone, t: i64) DateTime {
        return DateTime.from_unix(t).in_offset(self.offset_at(t));
    }

    /// 这个时区的墙上时间 → Unix 秒。夏令时跳过的那一段往后挪，重复的那一段取早的；要分得清的用 resolve
    @also_called("localize", "from_local", "local_to_unix", "to_utc", "to_instant", "make_time")
    pub fn to_unix(self: *const Zone, local: DateTime) i64 {
        return self.resolve(local).first.to_unix();
    }

    // 这个时区的墙上时间（年月日时分秒；offset 不看）→ 时刻。夏令时开始时跳过的那一段是 skipped（first 按跳过以前的偏移算，
    // 落在跳过以后，同 java.time 往后挪）；结束时重复的那一段是 ambiguous（first 早、second 晚）
    pub fn resolve(self: *const Zone, local: DateTime) Resolved {
        var plain = local;
        plain.offset = 0;
        const guess = plain.to_unix(); // 当 UTC 算的秒
        var found: [3]i64 = undefined;
        var n: usize = 0;
        const tries = [3]i32{ self.offset_at(guess - 86400), self.offset_at(guess), self.offset_at(guess + 86400) };
        for o in tries {
            const t = guess - o;
            if (self.offset_at(t) != o) continue;
            const dup = (n > 0 and found[0] == t) or (n > 1 and found[1] == t); // 最多三个：直接比（写成循环会被向量化、再过一遍 O2 又拆掉）
            if (!dup) {
                found[n] = t;
                n += 1;
            }
        }
        if (n == 0) { // 跳过的：按前一天的偏移（跳过以前的）算
            const t = guess - tries[0];
            const d = self.at(t);
            return .{ .kind = .skipped, .first = d, .second = d };
        }
        if (n >= 2 and found[1] < found[0]) {
            const x = found[0];
            found[0] = found[1];
            found[1] = x;
        }
        const first = self.at(found[0]);
        if (n == 1) return .{ .kind = .unique, .first, .second = first };
        return .{ .kind = .ambiguous, .first, .second = self.at(found[1]) };
    }
};

pub const ResolveKind = enum { unique, ambiguous, skipped };

pub const Resolved = struct {
    kind: ResolveKind,
    first: DateTime,
    second: DateTime,
};

fn be32(d: []const u8, at: usize) u32 {
    return mem.read(u32, d[at .. at + 4].ptr, .big);
}

// 安卓的 tzdata（bionic 的打包格式，/apex/com.android.tzdata/etc/tz/tzdata）里一个区的 TZif：头是 12 字节的版本（"tzdata2024a"）
// 和三个大端的偏移（索引、数据、尾部），索引一项 52 字节——40 字节的名字（补 0）、大端的起点（从数据开头数）、长度、不用的一个字。
// 没有这个区、格式不对是 null（照 bionic 的 libc/tzcode/bionic.cpp）
pub fn android_tzdata_entry(d: []const u8, name: []const u8) ?[]const u8 {
    if (d.len < 24 or d[0..6] != "tzdata" or name.len >= 40) return null;
    const index = be32(d, 12) as usize;
    const data = be32(d, 16) as usize;
    if (index > data or data > d.len) return null;
    var at = index;
    while (at + 52 <= data) : (at += 52) {
        const raw = d[at .. at + 40];
        const n = raw.index_of_byte(0) ?? 40;
        if (raw[0..n] != name) continue;
        const start = data + be32(d, at + 40) as usize;
        const len = be32(d, at + 44) as usize;
        if (start + len > d.len) return null;
        return d[start .. start + len];
    }
    return null;
}

// 解析 TZif：第 2 版起跳过 32 位的那段、读 64 位的，再读尾部的 POSIX TZ 规则
pub fn parse_tzif(a: mem.Allocator, d: []const u8) !Zone {
    if (d.len < 44 or d[0..4] != "TZif") return error.bad_data;
    var at: usize = 0;
    var size: usize = 4; // 时刻几个字节
    if (d[4] >= '2') { // 跳过第 1 版的那段
        const n1 = tzif_body_len(d, 0, 4) ?? return error.bad_data;
        at = 44 + n1;
        if (d.len < at + 44 or d[at .. at + 4] != "TZif") return error.bad_data;
        size = 8;
    }
    const body = tzif_body_len(d, at, size) ?? return error.bad_data;
    const timecnt = be32(d, at + 32) as usize;
    const typecnt = be32(d, at + 36) as usize;
    if (typecnt == 0 or at + 44 + body > d.len) return error.bad_data;
    var p = at + 44;
    const times = mem.alloc(a, i64, timecnt);
    errdefer mem.free(a, times);
    for i in [0..timecnt) {
        if (size == 8) {
            times[i] = #bit_cast(i64, (be32(d, p) as u64) << 32 | (be32(d, p + 4) as u64)); // 带号的（很早的是负的）
        } else {
            times[i] = #bit_cast(i32, be32(d, p)) as i64;
        }
        p += size;
    }
    const idx = d[p .. p + timecnt];
    p += timecnt;
    const types = d[p .. p + typecnt * 6];
    const offsets = mem.alloc(a, i32, timecnt + 1);
    errdefer mem.free(a, offsets);
    offsets[0] = #bit_cast(i32, be32(types, 0)); // 第一次转换以前的按第 0 种（RFC 8536 第 3.2 节）；西边的是负的
    for i in [0..timecnt) {
        const k = idx[i] as usize;
        if (k >= typecnt) return error.bad_data;
        offsets[i + 1] = #bit_cast(i32, be32(types, k * 6));
    }
    var rule: ?Rule = null;
    const end = at + 44 + body;
    if (size == 8 and end < d.len and d[end] == '\n') { // 尾部：\n 规则 \n
        const e = d.line_end(end + 1);
        if (e > end + 1) rule = posix_tz(d[end + 1 .. e]) ?? return error.bad_data;
    }
    return .{ .a, .times, .offsets, .rule };
}

// 头里的六个数算出数据段多长（time_size 是 4 或 8）；越界给 null
fn tzif_body_len(d: []const u8, at: usize, time_size: usize) ?usize {
    if (at + 44 > d.len) return null;
    const isutcnt = be32(d, at + 20) as usize;
    const isstdcnt = be32(d, at + 24) as usize;
    const leapcnt = be32(d, at + 28) as usize;
    const timecnt = be32(d, at + 32) as usize;
    const typecnt = be32(d, at + 36) as usize;
    const charcnt = be32(d, at + 40) as usize;
    if (timecnt > 100000 or typecnt > 256 or charcnt > 100000 or leapcnt > 100000) return null;
    return timecnt * time_size + timecnt + typecnt * 6 + charcnt + leapcnt * (time_size + 4) + isstdcnt + isutcnt;
}

// ---- POSIX TZ 规则（"EST5EDT,M3.2.0,M11.1.0"、"<+0330>-3:30"、"AEST-10AEDT,M10.1.0,M4.1.0/3"）

const RuleDay = struct {
    kind: u8, // 0：Jn（1～365，不算 2 月 29 日）；1：n（0～365，算）；2：Mm.w.d
    month: u8 = 0,
    week: u8 = 0,
    wday: u8 = 0,
    day: u16 = 0,
    time: i32 = 7200, // 当地的那天的第几秒（默认 02:00，可以是负的、超过 24 小时）
};

// POSIX TZ 规则（TZif 的尾部；time.posix_tz 解析）
pub const Rule = struct {
    std_off: i32, // 东边是正的（POSIX 写的是西边是正的，读的时候反过来）
    dst_off: i32,
    has_dst: bool,
    start: RuleDay = .{ .kind = 2 },
    end: RuleDay = .{ .kind = 2 },

    pub fn offset_at(self: Rule, t: i64) i32 {
        if (!self.has_dst) return self.std_off;
        const y = DateTime.from_unix(t + self.std_off).year;
        const start = rule_local(self.start, y) - self.std_off; // 开始的时刻按标准时间写
        const end = rule_local(self.end, y) - self.dst_off; // 结束的时刻按夏令时写
        const dst = if (start < end) t >= start and t < end else t >= start or t < end; // 南半球跨年
        return if (dst) self.dst_off else self.std_off;
    }
};

// 规则里那一天那个时刻，当 UTC 算的秒（再减偏移就是时刻）
fn rule_local(r: RuleDay, y: i32) i64 {
    const jan1 = days_of(y, 1, 1);
    var day: i64 = 0;
    if (r.kind == 0) {
        day = jan1 + (r.day as i64) - 1;
        if (is_leap(y) and r.day >= 60) day += 1;
    } else if (r.kind == 1) {
        day = jan1 + (r.day as i64);
    } else {
        const first = days_of(y, r.month, 1);
        const wd = num.wrap(first + 4, 7); // 1970-01-01 是星期四
        day = first + num.wrap((r.wday as i64) - wd, 7) + ((r.week as i64) - 1) * 7;
        const dim = days_in_month(y, r.month) as i64;
        while (day >= first + dim) day -= 7; // 第 5 周是最后一个
    }
    return day * 86400 + (r.time as i64);
}

fn days_of(y: i32, m: u8, d: u8) i64 {
    const dt = DateTime{ .year = y, .month = m, .day = d, .hour = 0, .minute = 0, .second = 0 };
    return num.div_floor(dt.to_unix(), 86400);
}

fn is_leap(y: i32) bool {
    return (y % 4 == 0 and y % 100 != 0) or y % 400 == 0;
}

const TzParser = struct {
    s: []const u8,
    i: usize = 0,

    fn done(self: *const TzParser) bool {
        return self.i >= self.s.len;
    }

    fn peek(self: *const TzParser) u8 {
        return if (self.i < self.s.len) self.s[self.i] else 0;
    }

    // 名字：<…> 或者三个以上字母
    fn name(self: *TzParser) bool {
        if (self.peek() == '<') {
            while (!self.done() and self.peek() != '>') self.i += 1;
            if (self.done()) return false;
            self.i += 1;
            return true;
        }
        const start = self.i;
        while ((self.peek() >= 'a' and self.peek() <= 'z') or (self.peek() >= 'A' and self.peek() <= 'Z')) self.i += 1;
        return self.i - start >= 3;
    }

    fn num(self: *TzParser) ?i32 {
        if (!ascii.is_digit(self.peek())) return null;
        var v: i32 = 0;
        while (ascii.is_digit(self.peek())) {
            v = v * 10 + ((self.peek() - '0') as i32);
            self.i += 1;
            if (v > 100000) return null;
        }
        return v;
    }

    // [+-]h[:mm[:ss]] → 秒（带号）
    fn hms(self: *TzParser) ?i32 {
        var sign: i32 = 1;
        if (self.peek() == '+' or self.peek() == '-') {
            if (self.peek() == '-') sign = -1;
            self.i += 1;
        }
        var v = (self.num() ?? return null) * 3600;
        if (self.peek() == ':') {
            self.i += 1;
            v += (self.num() ?? return null) * 60;
            if (self.peek() == ':') {
                self.i += 1;
                v += self.num() ?? return null;
            }
        }
        return sign * v;
    }

    fn day(self: *TzParser) ?RuleDay {
        var r = RuleDay{ .kind = 1 };
        if (self.peek() == 'M') {
            self.i += 1;
            r.kind = 2;
            r.month = (self.num() ?? return null) as u8;
            if (self.peek() != '.') return null;
            self.i += 1;
            r.week = (self.num() ?? return null) as u8;
            if (self.peek() != '.') return null;
            self.i += 1;
            r.wday = (self.num() ?? return null) as u8;
            if (r.month < 1 or r.month > 12 or r.week < 1 or r.week > 5 or r.wday > 6) return null;
        } else {
            if (self.peek() == 'J') {
                self.i += 1;
                r.kind = 0;
            }
            r.day = (self.num() ?? return null) as u16;
            if (r.day > 365 or (r.kind == 0 and r.day == 0)) return null;
        }
        if (self.peek() == '/') {
            self.i += 1;
            r.time = self.hms() ?? return null;
        }
        return r;
    }
};

// POSIX 的 TZ 字符串（TZ 环境变量、TZif 的尾部："EST5EDT,M3.2.0,M11.1.0"）；写错的给 null
pub fn posix_tz(s: []const u8) ?Rule {
    var p = TzParser{ .s };
    if (!p.name()) return null;
    const std_off = -(p.hms() ?? return null);
    if (p.done()) return Rule{ .std_off, .dst_off = std_off, .has_dst = false };
    if (!p.name()) return null;
    var dst_off = std_off + 3600;
    if (!p.done() and p.peek() != ',') dst_off = -(p.hms() ?? return null);
    var r = Rule{ .std_off, .dst_off, .has_dst = true };
    if (p.done()) { // 没写规则：同 glibc 默认美国的
        r.start = .{ .kind = 2, .month = 3, .week = 2, .wday = 0 };
        r.end = .{ .kind = 2, .month = 11, .week = 1, .wday = 0 };
        return r;
    }
    if (p.peek() != ',') return null;
    p.i += 1;
    r.start = p.day() ?? return null;
    if (p.peek() != ',') return null;
    p.i += 1;
    r.end = p.day() ?? return null;
    if (!p.done()) return null;
    return r;
}

// 年月往后（往前）挪 n 个月
fn shift_month(y: i32, m: u8, n: i64) struct { year: i32, month: u8 } {
    const total = (y as i64) * 12 + ((m as i64) - 1) + n;
    return .{ .year = num.div_floor(total, 12) as i32, .month = (num.wrap(total, 12) + 1) as u8 };
}

fn days_in_month(y: i32, m: u8) u8 {
    const leap = (y % 4 == 0 and y % 100 != 0) or y % 400 == 0; // 负的年份余数是 0 也照样对
    const days = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    return if (m == 2 and leap) 29 else days[(m - 1) as usize];
}

const DateParser = struct {
    s: []const u8,
    i: usize = 0,

    fn done(self: *const DateParser) bool {
        return self.i >= self.s.len;
    }

    fn peek(self: *const DateParser) u8 {
        return self.s[self.i];
    }

    fn eat(self: *DateParser, c: u8) bool {
        if (self.done() or self.s[self.i] != c) return false;
        self.i += 1;
        return true;
    }

    fn expect(self: *DateParser, c: u8) !void {
        if (!self.eat(c)) return error.syntax;
    }

    fn digits(self: *DateParser, n: usize) !u32 {
        if (self.i + n > self.s.len) return error.syntax;
        var v: u32 = 0;
        for c in self.s[self.i .. self.i + n] {
            if (!ascii.is_digit(c)) return error.syntax;
            v = v * 10 + (c - '0') as u32;
        }
        self.i += n;
        return v;
    }

    // 09:30:15.25；seconds：必须写到秒
    fn time_of_day(self: *DateParser, seconds: bool) !TimeOfDay {
        var t = TimeOfDay{ .hour = (try self.digits(2)) as u8 };
        try self.expect(':');
        t.minute = (try self.digits(2)) as u8;
        if (t.hour > 23 or t.minute > 59) return error.syntax;
        if (!self.eat(':')) return if (seconds) error.syntax else t;
        t.second = (try self.digits(2)) as u8;
        if (t.second > 60) return error.syntax;
        if (t.second == 60) t.second = 59; // 闰秒
        if (!self.eat('.')) return t;
        if (self.done() or !ascii.is_digit(self.peek())) return error.syntax;
        var place: u32 = 100_000_000;
        while (!self.done() and ascii.is_digit(self.peek())) : (self.i += 1) {
            t.nanos += (self.peek() - '0') as u32 * place;
            place /= 10;
        }
        return t;
    }
};

// 系统单调时钟，始终取实际耗时。一般代码用 Instant.now()，让模拟测试可以控制时间。
pub fn monotonic_ns() u64 {
    return clock_monotonic_ns(); // 按系统：clock.windows.bsl、clock.bsl
}

/// 现在的 Unix 时间，秒：令牌的 exp、数据库里存成整数的时间。日历上的用 DateTime.now_local()，量多久用 Instant
@also_called("unix_now", "unix_seconds", "epoch", "time", "timestamp", "now_unix")
pub fn unix() i64 { return num.div_floor(unix_ms(), 1000); }

/// 现在是 1970 年（UTC）起的第几毫秒：和 JavaScript 的 Date.now()、别的服务来往用。会跟着系统改钟往回跳，量花了多久用 Instant
@also_called(
    "now_ms", "epoch_ms", "timestamp_ms", "milli_timestamp", "current_time_millis", "unix_millis", "now_unix_ms"
)
pub fn unix_ms() i64 { return num.div_floor(unix_us(), 1000); }

/// 同 unix_ms，微秒
@also_called("now_us", "epoch_us", "timestamp_us", "micro_timestamp", "unix_micros")
pub fn unix_us() i64 {
    if (virtual_clock) |c| return virtual_wall * 1000 + (c.* / 1000) as i64;
    return clock_unix_us();
}

import std.core.testing;

test "带小数的秒：到最近的纳秒，十进制写的毫秒一个不差；负的、NaN、太大的" {
    const zero: f64 = 0;
    for ms in [0 as u64 .. 20000) { try #expect(Duration.from_secs_f64(ms as f64 / 1000.0).ms() == ms); }
    try #expect(Duration.from_secs_f64(-1.0).ns == 0 and Duration.from_secs_f64(0.0 / zero).ns == 0);
    try #expect(Duration.from_secs_f64(1e30).ns == num.max_of(u64));
}

test "时长排成钟表的样子：最大的单位不绕回去，更小的丢掉，天、毫秒也行；写错的说怎么改" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const d = Duration.from_ms(5_425_678); // 一小时三十分二十五秒六七八
    for x in [_][2][]const u8{
        .{ "HH:mm:ss", "01:30:25" }, .{ "H:mm:ss.SSS", "1:30:25.678" }, .{ "mm:ss", "90:25" }, .{ "s", "5425" },
        .{ "d'天' HH:mm", "0天 01:30" }, .{ "H:ss", "1:1825" }, .{ "HH:mm:ss,SSS", "01:30:25,678" }
    } { try #expect(try d.to_text(a, x[0]) == x[1]); }
    try #expect(fmt.alloc_print(
        a, $"{d:mm:ss} {Duration.from_hours(30):d'd' HH'h'} {d:.1}"
    ) == "90:25 1d 06h 1h30m25s");
    try #expect(DatePattern.wrong_length("HH:MM:ss").!.contains("'mm'")
        and DatePattern.wrong_length("yyyy").!.contains("H:mm:ss"));
    try #expect(DatePattern.wrong_length("h:mm a").!.contains("no morning")
        and DatePattern.wrong_length("HH:mm:SS") != null);
}

test "DateTime.of：年月日时分秒，不写的是零，按 UTC" {
    const t = DateTime.of(2031, 1, 2, 8, 30);
    try #expect($"{t}" == "2031-01-02T08:30:00Z" and DateTime.of(2031, 1, 2) == Date.of(2031, 1, 2).at(0, 0, 0));
}

test "一天里的时刻：读写、比先后、加减过午夜、和日期拼起来、JSON、按格式" {
    const Shop = struct { at: TimeOfDay };
    const a = testing.allocator();
    const open = try TimeOfDay.parse("09:30");
    try #expect(open == TimeOfDay.of(9, 30) and open == TimeOfDay{ .hour = 9, .minute = 30 });
    try #expect((try TimeOfDay.parse("23:59:59.25")).nanos == 250_000_000 and TimeOfDay{} < open);
    for bad in [_][]const u8{ "", "9:30", "24:00", "09:60", "09:30:", "09:30:61", "09:30:15.", "09:30Z", "09" }
    { try #expect_error(error.syntax, TimeOfDay.parse(bad)); }
    var buf: [64]u8 = undefined;
    try #expect((try fmt.buf_print(
        &buf, $"{open} {open:HH:mm} {open + .from_hours(5):h:mm a} {TimeOfDay{ .nanos = 5_000_000 }}"
    ))
        == "09:30:00 09:30 2:30 PM 00:00:00.005");
    const late = TimeOfDay.of(23);
    try #expect(late + .from_hours(2) == .of(1)
        and TimeOfDay.of(1) - .from_hours(2) == late
        and late + .from_hours(49) == .of(0));
    try #expect(late.until(.of(1)) == .from_hours(2)
        and open.until(open).ns == 0
        and open.until(.of(17)) == .from_minutes(450));
    const t = open.on(.{ .year = 2026, .month = 12, .day = 31 }, 28800);
    try #expect(t.day == 31
        and t.hour == 9
        and t.offset == 28800
        and t.time_of_day() == open
        and #hash(t.time_of_day()) == #hash(open));
    try #expect((try TimeOfDay.from_text("9:05 pm", "h:mm a")) == .of(21, 5));
    try #expect_error(error.syntax, TimeOfDay.from_text("9:65 pm", "h:mm a"));
    try #expect(DatePattern.wrong_time("yyyy HH").!.contains("only hours")
        and DatePattern.wrong_time("HH:mm:ss.SSS") == null);
    const text = try json.to_text(a, Shop{ .at = open });
    defer mem.free(a, text);
    try #expect(text == "{\"at\":\"09:30:00\"}" and (try json.parse(Shop, a, text)).at == open);
}

test "不满一秒的：读写、加减、比大小、换时区都带着；格式 SSS / SSSSSS" {
    const a = testing.allocator();
    const t = try DateTime.parse("2026-12-31T23:59:59.75+08:00");
    try #expect(t.nanos == 750_000_000 and t.to_unix_ms() % 1000 == 750);
    var buf: [64]u8 = undefined;
    const cases = [_].{ []const u8, []const u8 }{
        .{ "2026-01-02T03:04:05Z", "2026-01-02T03:04:05Z" }, .{ "2026-01-02 03:04:05.5", "2026-01-02T03:04:05.500Z" },
        .{ "2026-01-02T03:04:05.000001Z", "2026-01-02T03:04:05.000001Z" },
        .{ "2026-01-02T03:04:05.1234567891Z", "2026-01-02T03:04:05.123456789Z" },
        .{ "2026-01-02T03:04:05.000Z", "2026-01-02T03:04:05Z" }
    };
    for c in cases { try #expect((try fmt.buf_print(&buf, $"{try DateTime.parse(c.0)}")) == c.1); }
    const next = t + .from_ms(300);
    try #expect(next.year == 2027 and next.second == 0 and next.nanos == 50_000_000 and next.offset == 28800);
    try #expect(next - .from_ms(300) == t and (next - t).ns == 300_000_000 and (t - next).ns == 0);
    try #expect(t < next and !(next < t) and t != next and t == t.in_offset(0) and #hash(t) == #hash(t.in_offset(0)));
    try #expect(t.with_nanos(1) < t
        and t.start_of(.second).nanos == 0
        and t.start_of(.minute).nanos == 0
        and t.add_months(1).nanos == t.nanos);
    const back = DateTime.from_unix_us(-1);
    try #expect(back.year == 1969
        and back.second == 59
        and back.nanos == 999_999_000
        and back.to_unix_us() == -1
        and back.to_unix_ms() == -1);
    const said = try t.to_text(a, "HH:mm:ss.SSS / SSSSSS");
    defer mem.free(a, said);
    try #expect(said == "23:59:59.750 / 750000");
    try #expect((try DateTime.from_text("07:08:09.012345", "HH:mm:ss.SSSSSS")).nanos == 12_345_000);
    try #expect(DatePattern.wrong("HH:mm:SS").!.contains("small letters") and DatePattern.wrong("ss.SSS") == null);
    const now = DateTime.now_utc();
    try #expect(now.nanos % 1000 == 0 and #abs(now.to_unix_ms() - unix_ms()) < 5000);
}
import std.core.fmt.json;

test "照格式读：to_text 倒过来；对不上、日子不存在、星期不对都是 syntax" {
    const a = testing.allocator();
    const t = try DateTime.from_text("20261230T093005", "yyyyMMdd'T'HHmmss");
    try #expect(t == DateTime{ .year = 2026, .month = 12, .day = 30, .hour = 9, .minute = 30, .second = 5 });
    try #expect((try DateTime.from_text("12/3/2026 9:05 pm", "M/d/yyyy h:mm a")).hour == 21);
    try #expect((try DateTime.from_text("12:00 AM", "hh:mm a")).hour == 0);
    try #expect((try Date.from_text("Wed, 30 Dec 26", "EEE, dd MMM yy")) == Date{
        .year = 2026,
        .month = 12,
        .day = 30
    });
    try #expect((try Date.from_text("2026年十二月30日 星期三", "yyyy年MMMMd日 EEEE", &chinese)).month == 12);
    for pattern in [_][]const u8{ "yyyy-MM-dd HH:mm:ss", "yy年M月d日 a h点m分s秒", "EEEE, MMMM d, yyyy HH:mm:ss" } {
        const text = try t.to_text(a, pattern);
        defer mem.free(a, text);
        try #expect((try DateTime.from_text(text, pattern)) == t);
    }
    // 时区：日志（nginx）、邮件头、git 里的几种写法，写回去一样
    const log = try DateTime.from_text("31/Dec/2026:00:11:22 +0800", "dd/MMM/yyyy:HH:mm:ss Z");
    try #expect(log.offset == 28800 and log.to_unix() == 1798647082);
    for text, pattern in [_][]const u8{
        "31/Dec/2026:00:11:22 +0800", "Thu, 31 Dec 2026 00:11:22 -0330", "2026-12-31 00:11 +05:45", "2026-12-31 00:11Z"
    }, [_][]const u8{
        "dd/MMM/yyyy:HH:mm:ss Z", "EEE, d MMM yyyy HH:mm:ss Z", "yyyy-MM-dd HH:mm XXX", "yyyy-MM-dd HH:mmXXX"
    } {
        const again = try (try DateTime.from_text(text, pattern)).to_text(a, pattern);
        defer mem.free(a, again);
        try #expect(again == text);
    }
    try #expect((try DateTime.from_text("00:11 GMT", "HH:mm Z", &english, 3600)).offset == 0);
    try #expect_error(error.syntax, DateTime.from_text("00:11 +25", "HH:mm Z"));
    try #expect(DatePattern.wrong("yyyy-MM-ddTHH:mm") != null and DatePattern.wrong("yyyy-MM-dd'T'HH:mm") == null);
    try #expect(DatePattern.wrong_date("HH:mm").!.contains("DateTime"));
    try #expect_error(error.syntax, Date.from_text("2026-02-30", "yyyy-MM-dd"));
    try #expect_error(error.syntax, Date.from_text("2026-12-3", "yyyy-MM-dd"));
    try #expect_error(error.syntax, Date.from_text("2026-12-30x", "yyyy-MM-dd"));
    try #expect_error(error.syntax, Date.from_text("Thu 2026-12-30", "EEE yyyy-MM-dd"));
    try #expect_error(error.bad_date_format, Date.from_text("10:00", "HH:mm"));
}

test "毫秒的时间戳：1970 年以前的往前取整；现在的和按秒的对得上" {
    try #expect(DateTime.from_unix_ms(1_735_689_600_999) == DateTime.from_unix(1_735_689_600).with_nanos(999_000_000));
    const there = DateTime.from_unix(1_735_689_600, -8 * 3600); // 同一刻，西八区的写法
    try #expect(there.to_unix() == 1_735_689_600 and there.day == 31 and there.hour == 16 and there.offset == -28800);
    try #expect(DateTime.from_unix_ms(-1) == DateTime.from_unix(-1).with_nanos(999_000_000));
    try #expect(DateTime.from_unix(-5).to_unix_ms() == -5000);
    const now = unix_ms();
    try #expect(now > 1_735_689_600_000 and #abs(now / 1000 - DateTime.now_utc().to_unix()) <= 1);
}

test "时长直接打印：挑合适的单位，小数最多三位、末尾的 0 不写" {
    const a = testing.allocator();
    const Case = struct { ns: u64, want: []const u8 };
    for x in [_]Case{
        .{ .ns = 0, .want = "0ns" },
        .{ .ns = 45, .want = "45ns" },
        .{ .ns = 320_000, .want = "320us" },
        .{ .ns = 14_600_000, .want = "14.6ms" },
        .{ .ns = 1_250_000_000, .want = "1.25s" },
        .{ .ns = 2_005_000_000, .want = "2.005s" },
        .{ .ns = 125_000_000_000, .want = "2m05s" },
        .{ .ns = 3_725_000_000_000, .want = "1h02m05s" }
    } {
        const got = fmt.alloc_print(a, $"{Duration.from_ns(x.ns)}");
        defer mem.free(a, got);
        try #expect(got == x.want);
    }
}

test "日期格式写错：常见的几样说得准" {
    for x in [_][2][]const u8{
        .{ "yyyy-mm-dd", "'mm' is minutes" }, .{ "dd/mm/yyyy", "'mm' is minutes" }, .{ "mm/dd/yy", "'mm' is minutes" },
        .{ "YYYY-MM-DD", "a year is 'yyyy'" }, .{ "yyyy-MM-DD", "a day is 'dd'" }, .{ "%Y-%m-%d", "strftime" },
        .{ "h:mm A", "'a'" }, .{ "yyyy-MM-dd q", "this isn't a date pattern" }
    } { try #expect((DatePattern.wrong(x[0]) ?? "").contains(x[1])); }
    for ok in [_][]const u8{
        "yyyy-MM-dd HH:mm:ss", "HH:mm dd/MM/yyyy", "mm:ss", "h:mm a", "d MMM, HH:mm", "yyyy-MM-dd'T'HH:mmXXX"
    } { try #expect(DatePattern.wrong(ok) == null); }
    try #expect((DatePattern.wrong_date("yyyy-mm-dd") ?? "").contains("'mm' is minutes")
        and (DatePattern.wrong_date("yyyy-MM-dd HH") ?? "").contains("no time of day"));
}

test "时长定小数位数、补宽度；除以几、除以时长" {
    var buf: [128]u8 = undefined;
    const d = Duration.from_ms(1256);
    try #expect((try fmt.buf_print(
        &buf, $"{d:.1}|{d:.0}|{d:.4}|{d:>8}|{d:<8.1}|"
    )) == "1.3s|1s|1.2560s|  1.256s|1.3s    |");
    try #expect((try fmt.buf_print(&buf, $"{Duration.from_secs(125):.2}")) == "2m05s");
    try #expect(d / 4 == Duration.from_ms(314) and d / Duration.from_ms(628) == 2.0);
    const at = Instant{ .ns = 5_000 };
    try #expect(at - Duration.from_us(2) == Instant{ .ns = 3_000 }
        and at - Instant{ .ns = 1_000 } == Duration.from_us(4));
}

test "时长从文字读：几段接着写、小数、打出来的读得回；没单位的、写错的不要" {
    const ns: Fn([]const u8) !u64 = |s| => (try Duration.parse(s)).ns;
    try #expect(try ns("200ms") == 200_000_000
        and try ns("1.5s") == 1_500_000_000
        and try ns(" 1h30m ") == 5400_000_000_000);
    try #expect(try ns("2m05s") == 125_000_000_000 and try ns("1m 5s") == 65_000_000_000 and try ns("0.25us") == 250);
    try #expect(try ns("3µs") == 3000 and try ns("2d") == 172_800_000_000_000 and try ns("0s") == 0);
    var buf: [40]u8 = undefined;
    for n in [_]u64{ 45, 320_000, 14_600_000, 1_250_000_000, 125_000_000_000, 3_725_000_000_000 } {
        try #expect(try ns(try fmt.buf_print(&buf, $"{Duration.from_ns(n)}")) == n);
    }
    for s in .{ "", "5", "-1s", "1.s", "s", "3 fortnights", "1s2", ".5s" } {
        try #expect_error(error.syntax, Duration.parse(s));
    }
}

test "时长在 JSON 里是文字：写的一点不丢，读得回；写错了的说清在哪、要什么" {
    const a = testing.allocator();
    const Job = struct { every: Duration, wait: ?Duration = null };
    const all = [_]Duration{
        .from_ms(300), .from_ms(1500), .from_secs(90), .from_secs(7200), .{ .ns = 1_234_567 }, .{ .ns = 0 }
    };
    for d in all {
        const text = try json.to_text(a, Job{ .every = d });
        defer mem.free(a, text);
        try #expect((try json.parse(Job, a, text)).every == d);
    }
    const text = try json.to_text(a, Job{ .every = .from_ms(1500), .wait = .from_secs(7200) });
    defer mem.free(a, text);
    try #expect(text == "{\"every\":\"1500ms\",\"wait\":\"2h\"}");
    try #expect_error(error.wrong_type, json.parse(Job, a, "{\"every\": 3}"));
    try #expect_error(error.invalid_string, json.parse(Job, a, "{\"every\": \"3 parsecs\"}"));
}

test "时间能比先后：时刻不看偏移，日期、时长照字段" {
    const z = DateTime{ .year = 2000, .month = 1, .day = 1, .hour = 0, .minute = 0, .second = 0 };
    const east = z.in_offset(28800);
    try #expect(east.hour == 8
        and east == z
        and east.hash() == z.hash()
        and z < z.add_seconds(1)
        and z.add_days(-1) <= z);
    const d = Date{ .year = 2024, .month = 5, .day = 6 };
    try #expect(d < Date{ .year = 2024, .month = 6, .day = 1 }
        and d > Date{ .year = 2023, .month = 12, .day = 31 }
        and d >= d);
    try #expect(Duration.from_ms(5) < Duration.from_secs(1) and Duration.from_ms(1000) == Duration.from_secs(1));
}

test "模拟时间只影响 Instant，运行器仍能读取系统时钟" {
    const saved = virtual_clock;
    defer virtual_clock = saved;
    const fake: u64 = 0xffffffffffffffff;
    virtual_clock = &fake;
    try #expect(Instant.now().ns == fake);
    try #expect(monotonic_ns() != fake);
}

test "截止时间：加上一段、还剩多久、过了没有" {
    const saved = virtual_clock;
    defer virtual_clock = saved;
    var now: u64 = 1_000;
    virtual_clock = &now;
    const end = Instant.now() + Duration.from_ns(500);
    try #expect(end.left().ns == 500 and !end.is_past() and end > Instant.now());
    now = 1_500;
    try #expect(end.left().ns == 0 and end.is_past() and (end - Instant{ .ns = 1_100 }).ns == 400);
}

test "安卓的 tzdata：按名字找到那一段 TZif，没有的、格式不对的是 null" {
    var d: [12 + 12 + 2 * 52 + 8]u8 = #zero([12 + 12 + 2 * 52 + 8]u8);
    mem.copy(d[0..11], "tzdata2024a");
    const index: u32 = 24;
    const data: u32 = 24 + 2 * 52;
    mem.write(u32, d[12..].ptr, index, .big);
    mem.write(u32, d[16..].ptr, data, .big);
    mem.write(u32, d[20..].ptr, data + 8, .big);
    mem.copy(d[24..37], "Asia/Shanghai");
    mem.write(u32, d[64..].ptr, 0, .big); // 起点 0、长度 4
    mem.write(u32, d[68..].ptr, 4, .big);
    mem.copy(d[76..92], "America/New_York");
    mem.write(u32, d[116..].ptr, 4, .big); // 起点 4、长度 4
    mem.write(u32, d[120..].ptr, 4, .big);
    mem.copy(d[data .. data + 8], "TZifTZif");
    try #expect(android_tzdata_entry(&d, "Asia/Shanghai").! == "TZif"
        and android_tzdata_entry(&d, "America/New_York").! == "TZif");
    try #expect(android_tzdata_entry(&d, "Europe/Paris") == null
        and android_tzdata_entry("not tzdata at all, not tzdata", "UTC") == null);
}

fn parse_fails(r: $R) bool {
    _ = r catch return true;
    return false;
}

test "Date：解析、格式、天数往返、星期、加天数" {
    const d = try Date.parse("2024-02-29");
    try #expect(d.year == 2024 and d.month == 2 and d.day == 29);
    try #expect(Date.from_days(d.to_days()).day == 29 and Date.from_days(0).year == 1970);
    try #expect(d.weekday() == 3); // 2024-02-29 是星期四
    const next = d.add_days(1);
    try #expect(next.month == 3 and next.day == 1);
    try #expect(Date.from_days(-1).year == 1969 and Date.from_days(-1).month == 12 and Date.from_days(-1).day == 31);
    try #expect(parse_fails(Date.parse("2023-02-29"))
        and parse_fails(Date.parse("2024-5-6"))
        and parse_fails(Date.parse("2024-05-06T01:02:03")));
    var buf: [16]u8 = undefined;
    try #expect((try fmt.buf_print(&buf, $"{d}")) == "2024-02-29");
}

test "DateTime.parse：时区偏移 ±HH:MM、±HH（±HHMM 不认）" {
    const a = try DateTime.parse("2026-12-20 10:00:00+00");
    try #expect(a.offset == 0 and a.hour == 10);
    const b = try DateTime.parse("2026-12-20T10:00:00+05:30");
    try #expect(b.offset == 5 * 3600 + 30 * 60);
    try #expect(parse_fails(DateTime.parse("2026-12-20T10:00:00+0530")));
    const c = try DateTime.parse("2026-12-20T10:00:00-08:00");
    try #expect(c.offset == -8 * 3600);
    try #expect(parse_fails(DateTime.parse("2026-12-20T10:00:00+8")));
}

test "日期按格式写成文字：补零、引号里的原样、写错的字母是错误" {
    const a = testing.allocator();
    const t = DateTime{ .year = 987, .month = 3, .day = 4, .hour = 5, .minute = 6, .second = 7 };
    const cases = [_][2][]const u8{
        .{ "yyyy-MM-dd HH:mm:ss", "0987-03-04 05:06:07" },
        .{ "yyyyMMddHH", "0987030405" },
        .{ "yyyy年MM月dd日 HH时", "0987年03月04日 05时" },
        .{ "yyyy-MM-dd'T'HH:mm", "0987-03-04T05:06" }, .{ "''yyyy'o''clock'", "'0987oclock" }, .{ "", "" },
    };
    for c in cases {
        const s = try t.to_text(a, c[0]);
        defer mem.free(a, s);
        try #expect(s == c[1]);
    }
    const d = Date{ .year = 2026, .month = 12, .day = 22 };
    const s = try d.to_text(a, "yyyy/MM/dd");
    defer mem.free(a, s);
    try #expect(s == "2026/12/22");
    const bad = [_][]const u8{ "%Y-%m", "y", "MMMMM", "yyyy-MM-ddTHH", "'open" };
    for b in bad {
        if (t.to_text(a, b)) |_| try #expect(false) else |e| try #expect(e == error.bad_date_format);
    }
    var typed: []const u8 = "yyyy HH"; // 运行时才知道的
    typed = typed.trim();
    if (d.to_text(a, typed)) |_| try #expect(false) else |e| try #expect(e == error.bad_date_format);
    try #expect(!DatePattern.valid("HH", false) and comptime DatePattern.valid("yyyy-MM", false));
}

test "日期按格式写成文字：不补零的、12 小时的、月份和星期的名字，中英文；翻成别处写法的那几样照旧只认补零的" {
    const a = testing.allocator();
    const t = DateTime{ .year = 2026, .month = 3, .day = 4, .hour = 15, .minute = 6, .second = 7 }; // 星期三
    const cases = [_]struct { pattern: []const u8, names: *const DateNames, want: []const u8 }{
        .{ .pattern = "EEEE, MMMM d, yyyy", .names = &english, .want = "Wednesday, March 4, 2026" },
        .{ .pattern = "EEE MMM dd h:mm a", .names = &english, .want = "Wed Mar 04 3:06 PM" },
        .{ .pattern = "yyyy年M月d日 EEEE ahh:mm", .names = &chinese, .want = "2026年3月4日 星期三 下午03:06" },
        .{ .pattern = "M/d/yy H:m:s", .names = &chinese, .want = "3/4/26 15:6:7" },
        .{ .pattern = "MMMM EEE", .names = &chinese, .want = "三月 周三" },
        .{ .pattern = "ddd, dd MMM yyyy", .names = &english, .want = "Wed, 04 Mar 2026" },
        .{ .pattern = "dddd", .names = &chinese, .want = "星期三" }
    };
    for x in cases {
        const s = try t.to_text(a, x.pattern, x.names);
        defer mem.free(a, s);
        try #expect(s == x.want);
    }
    for x in [_][2]u8{ .{ 0, 12 }, .{ 12, 12 }, .{ 13, 1 }, .{ 11, 11 } } {
        const s = try (DateTime{ ..t, .hour = x[0] }).to_text(a, "h");
        defer mem.free(a, s);
        try #expect(try fmt.parse_int(u8, s, 10) == x[1]);
    }
    try #expect(!DatePattern.valid("yyyy-M", false) and DatePattern.valid("yyyy-M", false, true));
    try #expect(!DatePattern.valid("h", false, true));
}

test "日期的加减：月底取月底、跨年；差；星期；一年里第几天" {
    const t = try DateTime.parse("2026-01-31T03:04:05Z");
    const m = t.add_months(1);
    try #expect(m.month == 2 and m.day == 28 and m.hour == 3);
    try #expect(t.add_years(1).year == 2027);
    try #expect(t.add_hours(5).add_minutes(30).hour == 8);
    try #expect(t.seconds_until(t.add_minutes(90)) == 5400);
    try #expect(t.day_of_year() == 31 and t.weekday() == 5);
    const d = Date{ .year = 2024, .month = 3, .day = 31 };
    try #expect(d.add_months(-1).day == 29 and d.add_months(-1).month == 2);
    try #expect(d.add_months(-15).year == 2022 and d.add_months(-15).month == 12);
    try #expect(d.days_until(Date{ .year = 2024, .month = 4, .day = 2 }) == 2);
    try #expect(d.day_of_year() == 91);
}

test "取整：这个钟头、这一天、这个星期一、这个月、这一年的开头；偏移照旧" {
    const d = try DateTime.parse("2024-03-06T17:48:59+08:00"); // 星期三
    try #expect(d.start_of(.minute) == try .parse("2024-03-06T17:48:00+08:00"));
    try #expect(d.start_of(.hour) == try .parse("2024-03-06T17:00:00+08:00"));
    try #expect(d.start_of(.day) == try .parse("2024-03-06T00:00:00+08:00") and d.start_of(.day).offset == d.offset);
    try #expect(d.start_of(.week) == try .parse("2024-03-04T00:00:00+08:00"));
    try #expect(d.start_of(.month) == try .parse("2024-03-01T00:00:00+08:00"));
    try #expect(d.start_of(.year) == try .parse("2024-01-01T00:00:00+08:00"));
    const sunday = try DateTime.parse("2024-03-03T00:00:00Z");
    try #expect(sunday.start_of(.week) == try .parse("2024-02-26T00:00:00Z")); // 跨月
}

test "一天里的几点：没写是零点；给了偏移是那个时区的" {
    const d = Date{ .year = 2026, .month = 12, .day = 29 };
    try #expect(d.at() == try DateTime.parse("2026-12-29T00:00:00Z"));
    try #expect(d.at(9, 30) == try DateTime.parse("2026-12-29T09:30:00Z"));
    try #expect(d.at(8, 0, 0, 8 * 3600) == d.at() and d.at(23, 59, 59).date() == d);
}
