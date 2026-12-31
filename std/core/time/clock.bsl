// POSIX 时钟由 std.core.time 直接调用系统接口。32 位 Linux 的 glibc 和 musl 使用 time64 符号。
// 读单调时钟保留 C 库的 vDSO 快速路径。Windows 使用 clock.windows.bsl。
import builtin;
import std.core.c.{Timespec};

const time64 = #size_of(usize) == 4 and builtin.os == .linux;
const monotonic: i32 = if (builtin.os == .macos) 6 else 1;

// POSIX 的 struct tm：前九个 int 是日历字段，偏移为 C long，随后是时区名称指针。
const LocalTime = struct {
    calendar: [9]i32,
    gmtoff: isize,
    zone: ?[*:0]const u8,
};

pub fn clock_local_offset(t: i64) i32 {
    return bs_local_offset(t);
}

pub fn clock_monotonic_ns() u64 {
    return bs_monotonic_ns();
}

// 墙上时间（1970 年起的微秒）
pub fn clock_unix_us() i64 {
    var ts: Timespec = .{};
    const rc = if (time64) __clock_gettime64(0, &ts) else clock_gettime(0, &ts); // CLOCK_REALTIME
    return if (rc != 0) 0 else ts.sec * 1_000_000 + ts.nsec / 1000;
}

export fn bs_local_offset(t: i64) i32 {
    const wide = #size_of(usize) == 8;
    if (#size_of(LocalTime) != (if (wide) 56 else 44) or #offset_of(LocalTime, "gmtoff") != (if (wide) 40 else 36)) {
        #compile_error("unexpected localtime_r layout");
    }
    var tm: LocalTime = undefined;
    const result = if (time64) __localtime64_r(&t, &tm) else localtime_r(&t, &tm);
    if (result == null) return 0;
    return tm.gmtoff as i32;
}

export fn bs_monotonic_ns() u64 {
    if (#size_of(Timespec) != 16 or #offset_of(Timespec, "nsec") != 8)
        #compile_error("unexpected time64 timespec layout");
    var ts: Timespec = .{};
    const rc = if (time64) __clock_gettime64(monotonic, &ts) else clock_gettime(monotonic, &ts);
    if (rc != 0) return 0;
    return (ts.sec as u64) * 1000000000 + (ts.nsec as u64);
}

export fn bs_unix_time() i64 {
    return if (time64) __time64(null) else time(null);
}

extern fn time(out: ?*i64) i64;
extern fn __time64(out: ?*i64) i64;
extern fn clock_gettime(id: i32, ts: *Timespec) i32;
extern fn __clock_gettime64(id: i32, ts: *Timespec) i32;
extern fn localtime_r(t: *const i64, tm: *LocalTime) ?*LocalTime;
extern fn __localtime64_r(t: *const i64, tm: *LocalTime) ?*LocalTime;
