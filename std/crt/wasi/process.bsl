//! 不链 C 库的 wasm32-wasi 程序的时间、环境变量、随机数和别的（同 linux/time.bsl、process.bsl、thread.bsl）。
//! WASI preview1 没有时区、信号、线程、动态库：本地时间就是 UTC，信号的处理登记了也不会来，线程起不来（EAGAIN），dlopen 给 null。

import .wasi;
import .sys.{fail, check, malloc, environment};
import .file.{sleep_ns};

// ---------------------------------------------------------------- 时间（时钟号直接是 WASI 的：0 是 REALTIME、1 是 MONOTONIC）

export fn clock_gettime(id: i32, ts: *[2]i64) i32 {
    var t: u64 = 0;
    const e = wasi.clock_time_get(#bit_cast(u32, id), 1, &t);
    if (e != 0) return fail(e);
    ts[0] = #bit_cast(i64, t / 1000000000);
    ts[1] = #bit_cast(i64, t % 1000000000);
    return 0;
}

export fn time(out: ?*i64) i64 {
    var ts = [2]i64{ 0, 0 };
    _ = clock_gettime(0, &ts);
    if (out) |o| o.* = ts[0];
    return ts[0];
}

export fn nanosleep(req: *const [2]i64, rem: ?*[2]i64) i32 {
    if (rem) |r| r.* = .{ 0, 0 };
    if (req[0] < 0 or req[1] < 0 or req[1] >= 1000000000) return fail(wasi.errno_inval);
    return check(sleep_ns(#bit_cast(u64, req[0]) * 1000000000 + #bit_cast(u64, req[1])));
}

export fn usleep(us: u32) i32 {
    return check(sleep_ns(us as u64 * 1000));
}

export fn sched_yield() i32 {
    return check(wasi.sched_yield_wasi());
}

// struct tm（std 的 LocalTime：32 位上 44 字节，gmtoff 在 36）
const Tm = struct {
    sec: i32,
    min: i32,
    hour: i32,
    mday: i32,
    mon: i32,
    year: i32,
    wday: i32,
    yday: i32,
    isdst: i32,
    gmtoff: isize,
    zone: [*:0]const u8
};

fn div_floor(a: i64, b: i64) i64 {
    const q = a / b;
    return if ((a % b != 0) and ((a < 0) != (b < 0))) q - 1 else q;
}

fn mod_floor(a: i64, b: i64) i64 {
    return a - div_floor(a, b) * b;
}

// UTC 的日历（同 linux/time.bsl 的 civil：Howard Hinnant 的 days → 年月日）
export fn gmtime_r(t: *const i64, tm: *Tm) ?*Tm {
    const secs = t.*;
    var days = div_floor(secs, 86400);
    const rem = secs - days * 86400;
    const wday = mod_floor(days + 4, 7);
    days += 719468;
    const era = div_floor(days, 146097);
    const doe = days - era * 146097;
    const yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp = (5 * doy + 2) / 153;
    const d = doy - (153 * mp + 2) / 5 + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + (if (m <= 2) 1 else 0);
    const leap = (mod_floor(y, 4) == 0 and mod_floor(y, 100) != 0) or mod_floor(y, 400) == 0;
    const starts = [12]i64{ 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 };
    tm.* = .{
        .sec = #trunc(i32, mod_floor(rem, 60)),
        .min = #trunc(i32, mod_floor(rem / 60, 60)),
        .hour = #trunc(i32, rem / 3600),
        .mday = #trunc(i32, d),
        .mon = #trunc(i32, m - 1),
        .year = #trunc(i32, y - 1900),
        .wday = #trunc(i32, wday),
        .yday = #trunc(i32, starts[(m - 1) as usize] + d - 1 + (if (leap and m > 2) 1 else 0)),
        .isdst = 0,
        .gmtoff = 0,
        .zone = "UTC",
    };
    return tm;
}

export fn localtime_r(t: *const i64, tm: *Tm) ?*Tm {
    return gmtime_r(t, tm);
}

export fn tzset() void {}

// ---------------------------------------------------------------- 环境变量（启动时 sys.init_args 填好的 environ）

fn name_len(entry: [*:0]const u8, name: [*:0]const u8) ?usize {
    var i: usize = 0;
    while (name[i] != 0) : (i += 1) {
        if (entry[i] != name[i]) return null;
    }
    return if (entry[i] == '=') i else null;
}

export fn getenv(name: [*:0]const u8) ?[*:0]u8 {
    const env = environment ?? return null;
    var k: usize = 0;
    while (env[k]) |e| : (k += 1) {
        if (name_len(e, name)) |n| return #ptr_from_int([*:0]u8, #int_from_ptr(e) + n + 1);
    }
    return null;
}

// 新的 environ 数组：去掉 name 的那项，value 不是 null 时加上 "name=value"
fn replace(name: [*:0]const u8, value: ?[*:0]const u8) i32 {
    var count: usize = 0;
    if (environment) |env| {
        while (env[count] != null) count += 1;
    }
    const list = #ptr_from_int([*]?[*:0]u8, #int_from_ptr(malloc((count + 2) * #size_of(usize)) ?? return fail(48)));
    var n: usize = 0;
    if (environment) |env| {
        for i in [0..count) {
            const e = env[i].!;
            if (name_len(e, name) == null) {
                list[n] = e;
                n += 1;
            }
        }
    }
    if (value) |v| {
        var a: usize = 0;
        while (name[a] != 0) a += 1;
        var b: usize = 0;
        while (v[b] != 0) b += 1;
        const s = malloc(a + b + 2) ?? return fail(48);
        for i in [0..a) { s[i] = name[i]; }
        s[a] = '=';
        for i in [0..b) { s[a + 1 + i] = v[i]; }
        s[a + 1 + b] = 0;
        list[n] = #ptr_from_int([*:0]u8, #int_from_ptr(s));
        n += 1;
    }
    list[n] = null;
    environment = list; // 旧的数组不放：别处可能还拿着（同 musl 不回收）
    return 0;
}

export fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: i32) i32 {
    if (name[0] == 0) return fail(wasi.errno_inval);
    if (overwrite == 0 and getenv(name) != null) return 0;
    return replace(name, value);
}

export fn unsetenv(name: [*:0]const u8) i32 {
    return replace(name, null);
}

// ---------------------------------------------------------------- 随机数

export fn getrandom(buf: [*]u8, len: usize, flags: u32) isize {
    _ = flags;
    const e = wasi.random_get(buf, len);
    return if (e != 0) fail(e) else #bit_cast(isize, len);
}

export fn getentropy(buf: [*]u8, len: usize) i32 {
    return check(wasi.random_get(buf, len));
}

// ---------------------------------------------------------------- 信号、进程（WASI 没有：登记了不会来）

export fn sigaction(sig: i32, act: ?*const anyopaque, old: ?*anyopaque) i32 {
    _ = .{ sig, act };
    if (old) |o| {
        const b: [*]u8 = #ptr_from_int([*]u8, #int_from_ptr(o));
        for i in [0..140) { b[i] = 0; } // struct sigaction（wasm32：handler、128 字节的掩码、flags、restorer）：SIG_DFL
    }
    return 0;
}

export fn sigaltstack(next: ?*const anyopaque, prev: ?*anyopaque) i32 {
    _ = .{ next, prev };
    return 0;
}

export fn raise(sig: i32) i32 {
    wasi.proc_exit(128 + #bit_cast(u32, sig));
}

export fn abort() noreturn {
    #trap();
}

export fn getpid() i32 {
    return 1;
}

export fn getpagesize() i32 {
    return 65536;
}

// _SC_PAGESIZE（30）、_SC_NPROCESSORS_CONF / ONLN（83、84）：wasi-libc（musl）的号
export fn sysconf(name: i32) isize {
    return switch (name) {
        30 => 65536,
        83, 84 => 1,
        else => fail(wasi.errno_inval),
    };
}

// ---------------------------------------------------------------- 线程（WASI preview1 没有：起不来，自己是唯一的那个）

export fn pthread_create(out: *usize, attr: ?*const anyopaque, start: *const anyopaque, arg: ?*anyopaque) i32 {
    _ = .{ out, attr, start, arg };
    return 6; // EAGAIN
}

export fn pthread_join(t: usize, ret: ?*?*anyopaque) i32 {
    _ = .{ t, ret };
    return 28; // EINVAL
}

export fn pthread_detach(t: usize) i32 {
    _ = t;
    return 28;
}

export fn pthread_self() usize {
    return 1;
}

export fn pthread_attr_init(attr: *anyopaque) i32 {
    _ = attr;
    return 0;
}

export fn pthread_attr_destroy(attr: *anyopaque) i32 {
    _ = attr;
    return 0;
}

export fn pthread_attr_setstacksize(attr: *anyopaque, size: usize) i32 {
    _ = .{ attr, size };
    return 0;
}

// ---------------------------------------------------------------- 动态库（没有）

export fn dlopen(path: ?[*:0]const u8, flags: i32) ?*anyopaque {
    _ = .{ path, flags };
    return null;
}

export fn dlsym(lib: ?*anyopaque, name: [*:0]const u8) ?*anyopaque {
    _ = .{ lib, name };
    return null;
}

export fn dlclose(lib: ?*anyopaque) i32 {
    _ = lib;
    return 0;
}

export fn dlerror() ?[*:0]const u8 {
    return "dynamic libraries aren't supported on WASI";
}
