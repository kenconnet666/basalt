//*
时间（std.md 第 5 节）：单调时钟的 Instant / Duration（量时间只用它，墙上时间会跳）、UTC 的日历时间 DateTime。
底下：Windows 的 QueryPerformanceCounter、Linux 的 clock_gettime(CLOCK_MONOTONIC)；墙上时间是 C 的 time()。
边界：Duration 相加、乘溢出时饱和到最大值；早的减晚的给 0。还没做：本地时间和时区、解析日期。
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

// UTC 的日历时间；插值里写成 ISO 8601（2000-02-29T12:30:00Z）
pub const DateTime = struct {
    year: i32,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,

    pub fn now_utc() DateTime {
        return DateTime.from_unix(time(null));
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

    pub fn format(self: DateTime, w: io.Writer, spec: fmt.Spec) io.Error!void {
        _ = spec;
        return w.print($"{self.year:04}-{self.month:02}-{self.day:02}T{self.hour:02}:{self.minute:02}:{self.second:02}Z");
    }
};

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
