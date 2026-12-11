//*
时间（std.md 第 5 节）：单调时钟的 Instant / Duration（量时间只用它，墙上时间会跳）、日历时间 DateTime（UTC 或者带偏移）。
底下：Windows 的 QueryPerformanceCounter、Linux 的 clock_gettime(CLOCK_MONOTONIC)；墙上时间是 C 的 time()；本地时区的偏移
是 C 的 localtime（按系统的时区设置，含夏令时）。DateTime.parse 认 RFC 3339 / ISO 8601。
边界：Duration 相加、乘溢出时饱和到最大值；早的减晚的给 0。还没做：按名字查时区（Asia/Shanghai，要读 tzdata）。
*//

import builtin;
import std.core.io;
import std.core.fmt;

pub const Duration = struct {
    ns: u64,

    pub fn from_ns(n: u64) Duration {
        return .{ .ns = n };
    }
    pub fn from_ms(n: u64) Duration {
        return .{ .ns = n *| 1000000 };
    }
    pub fn from_secs(n: u64) Duration {
        return .{ .ns = n *| 1000000000 };
    }
    pub fn us(self: Duration) u64 {
        return self.ns / 1000;
    }
    pub fn ms(self: Duration) u64 {
        return self.ns / 1000000;
    }
    pub fn secs(self: Duration) f64 {
        return (self.ns as f64) / 1000000000.0;
    }
    pub fn add(self: Duration, o: Duration) Duration {
        return .{ .ns = self.ns +| o.ns };
    }
};

// 单调时钟的一个时刻（只拿来和别的时刻比）
pub const Instant = struct {
    ns: u64,

    pub fn now() Instant {
        return .{ .ns = mono_ns() };
    }
    // 从 earlier 到 self 过了多久（earlier 更晚时是 0）
    pub fn since(self: Instant, earlier: Instant) Duration {
        return .{ .ns = if (self.ns > earlier.ns) self.ns - earlier.ns else 0 };
    }
    pub fn elapsed(self: Instant) Duration {
        return Instant.now().since(self);
    }
};

// UTC 或者带偏移的日历时间；插值里写成 RFC 3339（2000-02-29T12:30:00Z、2000-02-29T20:30:00+08:00）
pub const DateTime = struct {
    year: i32,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
    offset: i32 = 0, // 比 UTC 早几秒（东八区是 28800）；上面几个是这个偏移下的

    pub fn now_utc() DateTime {
        return DateTime.from_unix(time(null));
    }

    // 现在的本地时间（偏移按系统的时区设置，含夏令时）
    pub fn now_local() DateTime {
        const t = time(null);
        return DateTime.from_unix(t).in_offset(local_offset(t));
    }

    // Unix 时间（1970-01-01 起的秒，可以是负的）→ UTC 的日历时间（Howard Hinnant 的 civil_from_days）
    pub fn from_unix(t: i64) DateTime {
        const days = floor_div(t, 86400);
        const secs = t - days * 86400;
        const z = days + 719468;
        const era = floor_div(z, 146097);
        const doe = z - era * 146097;
        const yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
        const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        const mp = (5 * doy + 2) / 153;
        const d = doy - (153 * mp + 2) / 5 + 1;
        const m = if (mp < 10) mp + 3 else mp - 9;
        const y = yoe + era * 400 + (if (m <= 2) 1 else 0) as i64;
        return .{ .year = y as i32, .month = m as u8, .day = d as u8, .hour = (secs / 3600) as u8, .minute = (secs % 3600 / 60) as u8, .second = (secs % 60) as u8 };
    }

    // → Unix 时间（days_from_civil，减去偏移）
    pub fn to_unix(self: DateTime) i64 {
        const y = (self.year as i64) - (if (self.month <= 2) 1 else 0) as i64;
        const era = floor_div(y, 400);
        const yoe = y - era * 400;
        const m = self.month as i64;
        const mp = if (m > 2) m - 3 else m + 9;
        const doy = (153 * mp + 2) / 5 + (self.day as i64) - 1;
        const doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
        const days = era * 146097 + doe - 719468;
        return days * 86400 + (self.hour as i64) * 3600 + (self.minute as i64) * 60 + (self.second as i64) - (self.offset as i64);
    }

    // 同一个时刻换成别的偏移下的写法
    pub fn in_offset(self: DateTime, offset: i32) DateTime {
        var d = DateTime.from_unix(self.to_unix() + offset);
        d.offset = offset;
        return d;
    }

    // RFC 3339 / ISO 8601：2024-05-06、2024-05-06T07:08:09、带小数秒（丢掉）、Z 或者 ±HH:MM（没写当 UTC）；
    // 日期之间的 T 也认空格。月日时分秒超范围、格式不对是 error.syntax
    pub fn parse(s: []const u8) ParseError!DateTime {
        var p = DateParser{ .s = s };
        var d = DateTime{ .year = 0, .month = 1, .day = 1, .hour = 0, .minute = 0, .second = 0 };
        d.year = (try p.digits(4)) as i32;
        try p.expect('-');
        d.month = (try p.digits(2)) as u8;
        try p.expect('-');
        d.day = (try p.digits(2)) as u8;
        if (d.month < 1 or d.month > 12 or d.day < 1 or d.day > days_in_month(d.year, d.month)) return error.syntax;
        if (p.done()) return d;
        if (!p.eat('T') and !p.eat('t') and !p.eat(' ')) return error.syntax;
        d.hour = (try p.digits(2)) as u8;
        try p.expect(':');
        d.minute = (try p.digits(2)) as u8;
        try p.expect(':');
        d.second = (try p.digits(2)) as u8;
        if (d.hour > 23 or d.minute > 59 or d.second > 60) return error.syntax; // 60：闰秒
        if (d.second == 60) d.second = 59;
        if (p.eat('.')) {
            if (p.done() or !is_digit(p.peek())) return error.syntax;
            while (!p.done() and is_digit(p.peek())) p.i += 1;
        }
        if (p.eat('Z') or p.eat('z')) {
            d.offset = 0;
        } else if (!p.done()) {
            const sign: i32 = if (p.eat('+')) 1 else if (p.eat('-')) -1 else return error.syntax;
            const oh = try p.digits(2);
            try p.expect(':');
            const om = try p.digits(2);
            if (oh > 23 or om > 59) return error.syntax;
            d.offset = sign * ((oh * 3600 + om * 60) as i32);
        }
        if (!p.done()) return error.syntax;
        return d;
    }

    pub fn format(self: DateTime, w: io.Writer, spec: fmt.Spec) io.Error!void {
        _ = spec;
        try w.print($"{self.year:04}-{self.month:02}-{self.day:02}T{self.hour:02}:{self.minute:02}:{self.second:02}");
        if (self.offset == 0) return w.write("Z");
        const a = if (self.offset < 0) -self.offset else self.offset;
        const sign: []const u8 = if (self.offset < 0) "-" else "+";
        return w.print($"{sign}{a / 3600:02}:{a % 3600 / 60:02}");
    }
};

pub const ParseError = error{syntax};

// 本地时区在时刻 t 的偏移（秒，东边是正的）：C 的 localtime 拆成本地的年月日时分秒，再当 UTC 拼回去，差就是偏移
// （不用 glibc 才有的 tm_gmtoff；Windows 是 UCRT 的 _localtime64_s / _mkgmtime64）
pub fn local_offset(t: i64) i32 {
    var tm = Tm{};
    if (builtin.os == .windows) {
        if (_localtime64_s(&tm, &t) != 0) return 0;
        return (_mkgmtime64(&tm) - t) as i32;
    } else {
        if (localtime_r(&t, &tm) == null) return 0;
        return (timegm(&tm) - t) as i32;
    }
}

fn days_in_month(y: i32, m: u8) u8 {
    const leap = (y % 4 == 0 and y % 100 != 0) or y % 400 == 0; // 负的年份余数是 0 也照样对
    const days = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    return if (m == 2 and leap) 29 else days[(m - 1) as usize];
}

fn is_digit(c: u8) bool {
    return c >= '0' and c <= '9';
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

    fn expect(self: *DateParser, c: u8) ParseError!void {
        if (!self.eat(c)) return error.syntax;
    }

    fn digits(self: *DateParser, n: usize) ParseError!u32 {
        if (self.i + n > self.s.len) return error.syntax;
        var v: u32 = 0;
        for (self.s[self.i .. self.i + n]) |c| {
            if (!is_digit(c)) return error.syntax;
            v = v * 10 + (c - '0') as u32;
        }
        self.i += n;
        return v;
    }
};

// C 的 struct tm：前 9 个 int 两边一样；glibc 后面还有 tm_gmtoff、tm_zone（留着位置，不用）
const Tm = struct {
    sec: i32 = 0,
    min: i32 = 0,
    hour: i32 = 0,
    mday: i32 = 0,
    mon: i32 = 0,
    year: i32 = 0,
    wday: i32 = 0,
    yday: i32 = 0,
    isdst: i32 = 0,
    gmtoff: i64 = 0,
    zone: ?*const u8 = null,
};
extern fn localtime_r(t: *const i64, tm: *Tm) ?*Tm;
extern fn timegm(tm: *Tm) i64;
extern fn _localtime64_s(tm: *Tm, t: *const i64) i32; // UCRT 导出的（localtime_s 是头文件里的内联包装）
extern fn _mkgmtime64(tm: *Tm) i64;

fn floor_div(a: i64, b: i64) i64 {
    const q = a / b;
    return if (a % b != 0 and (a < 0) != (b < 0)) q - 1 else q;
}

fn mono_ns() u64 {
    if (builtin.os == .windows) {
        var c: i64 = 0;
        var f: i64 = 0;
        _ = QueryPerformanceCounter(&c);
        _ = QueryPerformanceFrequency(&f);
        const cu = c as u64;
        const fu = f as u64;
        return (cu / fu) * 1000000000 + (cu % fu) * 1000000000 / fu; // 拆成整秒和余下的，乘不溢出
    } else {
        var ts: Timespec = .{ .sec = 0, .nsec = 0 };
        _ = clock_gettime(1, &ts); // CLOCK_MONOTONIC
        return (ts.sec as u64) * 1000000000 + (ts.nsec as u64);
    }
}

const Timespec = struct { sec: i64, nsec: i64 };
extern fn QueryPerformanceCounter(c: *i64) i32;
extern fn QueryPerformanceFrequency(f: *i64) i32;
extern fn clock_gettime(id: i32, ts: *Timespec) i32;
extern fn time(t: ?*i64) i64;
