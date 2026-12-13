//*
时间（std.md 第 5 节）：单调时钟的 Instant / Duration（量时间只用它，墙上时间会跳）、日历时间 DateTime（UTC 或者带偏移）。
底下：Windows 的 QueryPerformanceCounter、Linux 的 clock_gettime(CLOCK_MONOTONIC)；墙上时间是 C 的 time()；本地时区的偏移
是 C 的 localtime（按系统的时区设置，含夏令时）。DateTime.parse 认 RFC 3339 / ISO 8601。
按名字的时区：time.zone(a, "America/New_York")（Linux 读 tzdata，Windows 问系统带的 ICU；见下面那一节）。
边界：Duration 相加、乘溢出时饱和到最大值；早的减晚的给 0。
*//

import builtin;
import std.core.io;
import std.core.io.process;
import std.core.fmt;
import std.core.posix;
import std.core.mem;
import std.core.c as clib; // 动态库（Windows 的 ICU）；c 这个名字参数在用
import std.core.collections;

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

// 虚拟的时钟（io.SimIo 的 run 里指向模拟的时钟：Instant.now() 读它，看时间的代码在模拟里拿到确定的时间）；平常是空
pub threadlocal var virtual_clock: ?*const u64 = null;

// 单调时钟的一个时刻（只拿来和别的时刻比）
pub const Instant = struct {
    ns: u64,

    pub fn now() Instant {
        if (virtual_clock) |c| return .{ .ns = c.* };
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
        var p = DateParser{ .s };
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

// ---------------------------------------------------------------- 按名字的时区

//*
按 IANA 的名字找时区（Asia/Shanghai、America/New_York、UTC），给出任意时刻的偏移，墙上时间换回时刻时把夏令时跳过的、重复的那一段报出来：

    var ny = try time.zone(a, "America/New_York");
    defer ny.deinit();
    const local = ny.at(t);                         // 这个时刻在纽约的墙上时间（带偏移）
    const r = ny.resolve(.{ .year = 2024, .month = 11, .day = 3, .hour = 1, .minute = 30, .second = 0 });
    switch (r.kind) { .unique => …, .ambiguous => r.first / r.second, .skipped => … }

数据（自己定的：两个平台同一个样子——转换的时刻和每段的偏移，查的时候二分）：
- Linux 读 tzdata（TZDIR 或者 /usr/share/zoneinfo 下的 TZif，第 2 版起的 64 位那段）；最后一次转换以后照文件尾部的 POSIX TZ 规则算
- Windows 没有 tzdata 文件：运行时载进系统带的 ICU（icu.dll，Windows 10 1903 起），把 1900～2200 年的转换问出来；2200 年以后按最后一段
*//

pub const ZoneError = error{ not_found, bad_data, out_of_memory };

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
        var lo: usize = 0; // 结束时是 <= t 的转换的个数
        var hi: usize = n;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (self.times[mid] <= t) lo = mid + 1 else hi = mid;
        }
        return self.offsets[lo];
    }

    // 时刻 t 在这个时区的墙上时间（带着那时的偏移）
    pub fn at(self: *const Zone, t: i64) DateTime {
        return DateTime.from_unix(t).in_offset(self.offset_at(t));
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
        for (tries) |o| {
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

// 按名字找时区（IANA 的名字；找不到、名字不对是 not_found，数据坏了是 bad_data）
pub fn zone(a: mem.Allocator, name: []const u8) ZoneError!Zone {
    if (!zone_name_ok(name)) return error.not_found;
    if (builtin.os == .windows) {
        return zone_icu(a, name);
    } else {
        return zone_tzif(a, name);
    }
}

// 只认字母、数字和 / _ - +，不许 ..、不许 / 开头（名字拼进路径）
fn zone_name_ok(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or name[0] == '/' or name[0] == '.') return false;
    for (name, 0..) |ch, i| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '/' or ch == '_' or ch == '-' or ch == '+';
        if (!ok) return false;
        if (ch == '/' and i + 1 < name.len and name[i + 1] == '.') return false;
    }
    return true;
}

// ---- Linux：TZif（RFC 8536）

fn zone_tzif(a: mem.Allocator, name: []const u8) ZoneError!Zone {
    const dir = (process.env_var(a, "TZDIR") catch return error.out_of_memory) orelse (mem.dupe(a, u8, "/usr/share/zoneinfo") catch return error.out_of_memory);
    defer mem.free(a, dir);
    const path = fmt.alloc_print(a, $"{dir}/{name}") catch return error.out_of_memory;
    defer mem.free(a, path);
    const data = io.read_file(io.blocking(), a, path) catch return error.not_found;
    defer mem.free(a, data);
    return parse_tzif(a, data);
}

fn be32(d: []const u8, at: usize) u32 {
    return ((d[at] as u32) << 24) | ((d[at + 1] as u32) << 16) | ((d[at + 2] as u32) << 8) | (d[at + 3] as u32);
}

// 解析 TZif：第 2 版起跳过 32 位的那段、读 64 位的，再读尾部的 POSIX TZ 规则
pub fn parse_tzif(a: mem.Allocator, d: []const u8) ZoneError!Zone {
    if (d.len < 44 or d[0..4] != "TZif") return error.bad_data;
    var at: usize = 0;
    var size: usize = 4; // 时刻几个字节
    if (d[4] >= '2') { // 跳过第 1 版的那段
        const n1 = tzif_body_len(d, 0, 4) orelse return error.bad_data;
        at = 44 + n1;
        if (d.len < at + 44 or d[at .. at + 4] != "TZif") return error.bad_data;
        size = 8;
    }
    const body = tzif_body_len(d, at, size) orelse return error.bad_data;
    const timecnt = be32(d, at + 32) as usize;
    const typecnt = be32(d, at + 36) as usize;
    if (typecnt == 0 or at + 44 + body > d.len) return error.bad_data;
    var p = at + 44;
    const times = mem.alloc(a, i64, timecnt) catch return error.out_of_memory;
    errdefer mem.free(a, times);
    for (0..timecnt) |i| {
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
    const offsets = mem.alloc(a, i32, timecnt + 1) catch return error.out_of_memory;
    errdefer mem.free(a, offsets);
    offsets[0] = #bit_cast(i32, be32(types, 0)); // 第一次转换以前的按第 0 种（RFC 8536 第 3.2 节）；西边的是负的
    for (0..timecnt) |i| {
        const k = idx[i] as usize;
        if (k >= typecnt) return error.bad_data;
        offsets[i + 1] = #bit_cast(i32, be32(types, k * 6));
    }
    var rule: ?Rule = null;
    const end = at + 44 + body;
    if (size == 8 and end < d.len and d[end] == '\n') { // 尾部：\n 规则 \n
        var e = end + 1;
        while (e < d.len and d[e] != '\n') e += 1;
        if (e > end + 1) rule = posix_tz(d[end + 1 .. e]) orelse return error.bad_data;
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
        const wd = floor_mod(first + 4, 7); // 1970-01-01 是星期四
        day = first + floor_mod((r.wday as i64) - wd, 7) + ((r.week as i64) - 1) * 7;
        const dim = days_in_month(y, r.month) as i64;
        while (day >= first + dim) day -= 7; // 第 5 周是最后一个
    }
    return day * 86400 + (r.time as i64);
}

fn days_of(y: i32, m: u8, d: u8) i64 {
    const dt = DateTime{ .year = y, .month = m, .day = d, .hour = 0, .minute = 0, .second = 0 };
    return floor_div(dt.to_unix(), 86400);
}

fn is_leap(y: i32) bool {
    return (y % 4 == 0 and y % 100 != 0) or y % 400 == 0;
}

fn floor_mod(a: i64, b: i64) i64 {
    return a - floor_div(a, b) * b;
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
        if (!is_digit(self.peek())) return null;
        var v: i32 = 0;
        while (is_digit(self.peek())) {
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
        var v = (self.num() orelse return null) * 3600;
        if (self.peek() == ':') {
            self.i += 1;
            v += (self.num() orelse return null) * 60;
            if (self.peek() == ':') {
                self.i += 1;
                v += self.num() orelse return null;
            }
        }
        return sign * v;
    }

    fn day(self: *TzParser) ?RuleDay {
        var r = RuleDay{ .kind = 1 };
        if (self.peek() == 'M') {
            self.i += 1;
            r.kind = 2;
            r.month = (self.num() orelse return null) as u8;
            if (self.peek() != '.') return null;
            self.i += 1;
            r.week = (self.num() orelse return null) as u8;
            if (self.peek() != '.') return null;
            self.i += 1;
            r.wday = (self.num() orelse return null) as u8;
            if (r.month < 1 or r.month > 12 or r.week < 1 or r.week > 5 or r.wday > 6) return null;
        } else {
            if (self.peek() == 'J') {
                self.i += 1;
                r.kind = 0;
            }
            r.day = (self.num() orelse return null) as u16;
            if (r.day > 365 or (r.kind == 0 and r.day == 0)) return null;
        }
        if (self.peek() == '/') {
            self.i += 1;
            r.time = self.hms() orelse return null;
        }
        return r;
    }
};

// POSIX 的 TZ 字符串（TZ 环境变量、TZif 的尾部："EST5EDT,M3.2.0,M11.1.0"）；写错的给 null
pub fn posix_tz(s: []const u8) ?Rule {
    var p = TzParser{ .s };
    if (!p.name()) return null;
    const std_off = -(p.hms() orelse return null);
    if (p.done()) return Rule{ .std_off, .dst_off = std_off, .has_dst = false };
    if (!p.name()) return null;
    var dst_off = std_off + 3600;
    if (!p.done() and p.peek() != ',') dst_off = -(p.hms() orelse return null);
    var r = Rule{ .std_off, .dst_off, .has_dst = true };
    if (p.done()) { // 没写规则：同 glibc 默认美国的
        r.start = .{ .kind = 2, .month = 3, .week = 2, .wday = 0 };
        r.end = .{ .kind = 2, .month = 11, .week = 1, .wday = 0 };
        return r;
    }
    if (p.peek() != ',') return null;
    p.i += 1;
    r.start = p.day() orelse return null;
    if (p.peek() != ',') return null;
    p.i += 1;
    r.end = p.day() orelse return null;
    if (!p.done()) return null;
    return r;
}

// ---- Windows：系统带的 ICU（icu.dll），运行时载进来

fn zone_icu(a: mem.Allocator, name: []const u8) ZoneError!Zone {
    var lib = clib.Library.open("icu.dll") catch return error.not_found;
    defer lib.deinit();
    const canonical = lib.symbol(*fn ([*]const u16, i32, [*]u16, i32, ?*i8, *i32) i32, "ucal_getCanonicalTimeZoneID") orelse return error.not_found;
    const open = lib.symbol(*fn ([*]const u16, i32, ?[*:0]const u8, i32, *i32) ?*anyopaque, "ucal_open") orelse return error.not_found;
    const close = lib.symbol(*fn (*anyopaque) void, "ucal_close") orelse return error.not_found;
    const set_millis = lib.symbol(*fn (*anyopaque, f64, *i32) void, "ucal_setMillis") orelse return error.not_found;
    const get = lib.symbol(*fn (*anyopaque, i32, *i32) i32, "ucal_get") orelse return error.not_found;
    const next = lib.symbol(*fn (*anyopaque, i32, *f64, *i32) i8, "ucal_getTimeZoneTransitionDate") orelse return error.not_found;
    var wname: [65]u16 = undefined;
    for (name, 0..) |ch, i| wname[i] = ch as u16; // 名字只有 ASCII（zone_name_ok 查过）
    wname[name.len] = 0;
    var status: i32 = 0;
    var canon: [128]u16 = undefined;
    _ = canonical(&wname, name.len as i32, &canon, canon.len as i32, null, &status);
    if (status > 0) return error.not_found; // U_ILLEGAL_ARGUMENT_ERROR：没有这个时区
    const cal = open(&wname, name.len as i32, null, 1, &status) orelse return error.not_found; // UCAL_GREGORIAN
    defer close(cal);
    if (status > 0) return error.not_found;
    const first: f64 = -2208988800000.0; // 1900-01-01
    const last: f64 = 7258118400000.0; // 2200-01-01
    var times: collections.List(i64) = .{};
    defer times.deinit(a);
    var offs: collections.List(i32) = .{};
    defer offs.deinit(a);
    set_millis(cal, first, &status);
    offs.push(a, (get(cal, 15, &status) + get(cal, 16, &status)) / 1000) catch return error.out_of_memory; // ZONE_OFFSET + DST_OFFSET（毫秒）
    var when: f64 = 0;
    while (times.items.len < 20000) {
        if (next(cal, 0, &when, &status) == 0 or status > 0 or when >= last) break; // UCAL_TZ_TRANSITION_NEXT
        set_millis(cal, when, &status);
        times.push(a, #floor(when / 1000.0) as i64) catch return error.out_of_memory;
        offs.push(a, (get(cal, 15, &status) + get(cal, 16, &status)) / 1000) catch return error.out_of_memory;
    }
    if (status > 0) return error.bad_data;
    const ts = times.to_owned_slice(a) catch return error.out_of_memory;
    errdefer mem.free(a, ts);
    const os = offs.to_owned_slice(a) catch return error.out_of_memory;
    return .{ .a, .times = ts, .offsets = os };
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
        _ = clock_gettime(posix.clock_monotonic, &ts);
        return (ts.sec as u64) * 1000000000 + (ts.nsec as u64);
    }
}

const Timespec = struct { sec: i64, nsec: i64 };
extern fn QueryPerformanceCounter(c: *i64) i32;
extern fn QueryPerformanceFrequency(f: *i64) i32;
extern fn clock_gettime(id: i32, ts: *Timespec) i32;
extern fn time(t: ?*i64) i64;
