// 时钟（time.bsl 用的）：Windows 以外经运行时（runtime/ 里的 C：按 64 位的 time_t 调 localtime_r / timegm、clock_gettime；
// 32 位的 glibc 上 time_t 默认还是 32 位，所以不直接调 C 库）。Windows 的在 clock.windows.bsl

// 本地时区在时刻 t 的偏移（秒，东边是正的）
pub fn clock_local_offset(t: i64) i32 {
    return bs_local_offset(t);
}

// 单调时钟（纳秒）
pub fn clock_monotonic_ns() u64 {
    return bs_monotonic_ns();
}

// 墙上时间（1970 年起的秒）
pub fn clock_unix_seconds() i64 {
    return bs_unix_time();
}

extern fn bs_local_offset(t: i64) i32;
extern fn bs_monotonic_ns() u64;
extern fn bs_unix_time() i64;
