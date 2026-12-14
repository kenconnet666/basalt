// 时钟（time.bsl 用的）：Windows 上调 UCRT、Win32（别的系统的在 clock.bsl）

// 本地时区在时刻 t 的偏移（秒）：UCRT 的 _localtime64_s 拆成本地的年月日时分秒，_mkgmtime64 当 UTC 拼回去，差就是偏移
pub fn clock_local_offset(t: i64) i32 {
    var tm = Tm{};
    if (_localtime64_s(&tm, &t) != 0) return 0;
    return (_mkgmtime64(&tm) - t) as i32;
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

// 墙上时间（1970 年起的秒）：UCRT 的 time（64 位）
pub fn clock_unix_seconds() i64 {
    return time(null);
}

// C 的 struct tm：UCRT 的就是前 9 个 int（后面两个字段多留的位置，不用）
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
extern fn _localtime64_s(tm: *Tm, t: *const i64) i32; // UCRT 导出的（localtime_s 是头文件里的内联包装）
extern fn _mkgmtime64(tm: *Tm) i64;
extern fn QueryPerformanceCounter(c: *i64) i32;
extern fn QueryPerformanceFrequency(f: *i64) i32;
extern fn time(t: ?*i64) i64;
