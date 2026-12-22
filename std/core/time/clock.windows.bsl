// 时钟（time.bsl 用的）：Windows 上只调 Win32（别的系统的在 clock.bsl）

const unix_epoch: i64 = 116444736000000000; // 1970-01-01 的 FILETIME（1601 年起的 100 纳秒数）

// 本地时区在时刻 t 的偏移（秒）：t 换成 UTC 的 SYSTEMTIME，按当前时区（含那一刻的夏令时）换成本地的，两个都换回 FILETIME 相减
pub fn clock_local_offset(t: i64) i32 {
    const ft = #bit_cast(u64, t * 10000000 + unix_epoch);
    var utc: SystemTime = .{};
    var local: SystemTime = .{};
    if (FileTimeToSystemTime(&ft, &utc) == 0 or SystemTimeToTzSpecificLocalTime(null, &utc, &local) == 0) return 0;
    var back: u64 = 0;
    if (SystemTimeToFileTime(&local, &back) == 0) return 0;
    return ((#bit_cast(i64, back) - #bit_cast(i64, ft)) / 10000000) as i32;
}

// 单调时钟（纳秒）：QueryPerformanceCounter，拆成整秒和余下的，乘不溢出
pub fn clock_monotonic_ns() u64 {
    var c: i64 = 0;
    var f: i64 = 0;
    _ = QueryPerformanceCounter(&c);
    _ = QueryPerformanceFrequency(&f);
    const cu = c as u64;
    const fu = f as u64;
    return (cu / fu) * 1000000000 + (cu % fu) * 1000000000 / fu;
}

// 墙上时间（1970 年起的秒）
pub fn clock_unix_seconds() i64 {
    var ft: u64 = 0;
    GetSystemTimePreciseAsFileTime(&ft);
    return (#bit_cast(i64, ft) - unix_epoch) / 10000000;
}

// SYSTEMTIME：8 个 u16
const SystemTime = struct {
    year: u16 = 0,
    month: u16 = 0,
    weekday: u16 = 0,
    day: u16 = 0,
    hour: u16 = 0,
    minute: u16 = 0,
    second: u16 = 0,
    ms: u16 = 0
};
extern fn FileTimeToSystemTime(ft: *const u64, st: *SystemTime) i32;
extern fn SystemTimeToFileTime(st: *const SystemTime, ft: *u64) i32;
extern fn SystemTimeToTzSpecificLocalTime(tz: ?*const anyopaque, utc: *const SystemTime, local: *SystemTime) i32;
extern fn GetSystemTimePreciseAsFileTime(ft: *u64) void;
extern fn QueryPerformanceCounter(c: *i64) i32;
extern fn QueryPerformanceFrequency(f: *i64) i32;
