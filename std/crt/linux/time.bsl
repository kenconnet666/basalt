//! 时间：clock_gettime、time、nanosleep，本地时间（localtime_r：读 TZif，RFC 8536；TZ 没设读 /etc/localtime，
//! 设了读 /usr/share/zoneinfo/<TZ>，都读不了按 UTC）。最后一个跳变以后用最后那个时区（文件结尾的 POSIX TZ 规则还没做：
//! 只带到某年的“瘦”数据在那以后的夏令时会差一小时，plan.md 记着）。
//! clock_gettime 走 vDSO 的 __vdso_clock_gettime（不进内核；入口时按 auxv 的 AT_SYSINFO_EHDR 找，找不到退回系统调用）。

import .sys.{Lock, Phdr, call, int, s, p, set_errno};
import .file.{open, close, read};
import .mem.{malloc};
import .process.{getenv};

export fn clock_gettime(id: i32, ts: *[2]i64) i32 {
    if (vdso_clock_gettime != 0) {
        const f = #ptr_from_int(*fn (i32, *[2]i64) i32, vdso_clock_gettime);
        const r = f(id, ts);
        if (r == 0) return 0;
        set_errno(-r); // vDSO 返回 -errno
        return -1;
    }
    return int(call(.clock_gettime, s(id), #int_from_ptr(ts), 0));
}

// ---------------------------------------------------------------- vDSO（照 musl 的 vdso.c：程序头找 PT_LOAD 的偏移和 PT_DYNAMIC，
// 动态段里的 DT_HASH / DT_SYMTAB / DT_STRTAB，按名字找；不查符号版本：x86_64 的内核只有 LINUX_2.6 这一版）

var vdso_clock_gettime: usize = 0;

const Ehdr = struct { ident: [16]u8, kind: u16, machine: u16, version: u32, entry: u64, phoff: u64, shoff: u64, flags: u32, ehsize: u16, phentsize: u16, phnum: u16, shentsize: u16, shnum: u16, shstrndx: u16 };
const Sym = struct { name: u32, info: u8, other: u8, shndx: u16, value: u64, size: u64 };

pub fn init_vdso(base: usize) void {
    if (base == 0) return;
    const eh = #ptr_from_int(*const Ehdr, base);
    const ph: [*]const Phdr = #ptr_from_int([*]const Phdr, base + eh.phoff as usize);
    var bias: usize = 0;
    var dynamic: usize = 0;
    var have_load = false;
    for i in [0..(eh.phnum as usize)) {
        if (ph[i].kind == 1 and !have_load) { // PT_LOAD：映射的地址 - 链接地址
            bias = base + ph[i].offset as usize - ph[i].vaddr as usize;
            have_load = true;
        }
        if (ph[i].kind == 2) dynamic = ph[i].offset as usize; // PT_DYNAMIC
    }
    if (!have_load or dynamic == 0) return;
    var hash: usize = 0;
    var symtab: usize = 0;
    var strtab: usize = 0;
    const dyn: [*]const [2]u64 = #ptr_from_int([*]const [2]u64, base + dynamic);
    var i: usize = 0;
    while (dyn[i][0] != 0) : (i += 1) {
        const at = bias + dyn[i][1] as usize;
        switch (dyn[i][0]) {
            4 => hash = at, // DT_HASH
            5 => strtab = at, // DT_STRTAB
            6 => symtab = at, // DT_SYMTAB
            else => {},
        }
    }
    if (hash == 0 or symtab == 0 or strtab == 0) return;
    const count = #ptr_from_int(*const u32, hash + 4).* as usize; // nchain：符号的个数
    const syms: [*]const Sym = #ptr_from_int([*]const Sym, symtab);
    const want = "__vdso_clock_gettime";
    for k in [0..count) {
        const sym = syms[k];
        if (sym.shndx == 0 or (sym.info & 0xf) != 2) continue; // 定义了的函数（STT_FUNC）
        const name: [*]const u8 = #ptr_from_int([*]const u8, strtab + sym.name as usize);
        var j: usize = 0;
        while (j < want.len and name[j] == want[j]) j += 1;
        if (j == want.len and name[j] == 0) {
            vdso_clock_gettime = bias + sym.value as usize;
            return;
        }
    }
}

export fn time(out: ?*i64) i64 {
    var ts: [2]i64 = .{ 0, 0 };
    _ = clock_gettime(0, &ts);
    if (out) |o| o.* = ts[0];
    return ts[0];
}

export fn nanosleep(req: *const [2]i64, rem: ?*anyopaque) i32 {
    return int(call(.nanosleep, #int_from_ptr(req), p(rem), 0));
}

export fn usleep(us: u32) i32 {
    const req = [2]i64{ (us / 1000000) as i64, ((us % 1000000) * 1000) as i64 };
    return nanosleep(&req, null);
}

// ---------------------------------------------------------------- 本地时间

// glibc 的 struct tm（x86_64：56 字节，gmtoff 在 40）
const Tm = struct { sec: i32, min: i32, hour: i32, mday: i32, mon: i32, year: i32, wday: i32, yday: i32, isdst: i32, pad: i32 = 0, gmtoff: i64, zone: [*:0]const u8 };

const Zone = struct {
    count: usize = 0, // 跳变的个数
    times: [*]const u8 = undefined, // 跳变的时刻（大端的 i64）
    index: [*]const u8 = undefined, // 每个跳变以后的类型
    types: [*]const u8 = undefined, // 类型：大端的 i32 偏移、是不是夏令时、缩写的下标（6 字节一个）
    type_count: usize = 0,
    names: [*]const u8 = undefined, // 缩写（0 结尾的一串）
    name_count: usize = 0,
};

var zone_lock: Lock = .{};
var zone_ready = false;
var zone: Zone = .{};

fn be32(b: [*]const u8) u32 {
    return (b[0] as u32) << 24 | (b[1] as u32) << 16 | (b[2] as u32) << 8 | b[3] as u32;
}

fn be64(b: [*]const u8) i64 {
    return #bit_cast(i64, (be32(b) as u64) << 32 | be32(b + 4) as u64);
}

// 整个文件读进来（时区文件都是几 KB）
fn read_file(path: [*:0]const u8) ?[]const u8 {
    const fd = open(path, 0x80000, 0); // O_CLOEXEC
    if (fd < 0) return null;
    defer _ = close(fd);
    const cap: usize = 1 << 20;
    const buf = malloc(cap) ?? return null;
    var n: usize = 0;
    while (n < cap) {
        const r = read(fd, buf + n, cap - n);
        if (r <= 0) break;
        n += r as usize;
    }
    return buf[0..n];
}

fn load_zone() void {
    var path_buf: [256]u8 = undefined;
    var path: [*:0]const u8 = "/etc/localtime";
    if (getenv("TZ")) |tz| {
        var name: [*:0]const u8 = tz;
        if (name[0] == ':') name = #ptr_from_int([*:0]const u8, #int_from_ptr(name) + 1);
        if (name[0] == '/') {
            path = name;
        } else {
            const prefix = "/usr/share/zoneinfo/";
            var n: usize = 0;
            for c in prefix { path_buf[n] = c; n += 1; }
            var i: usize = 0;
            while (name[i] != 0 and n + 1 < path_buf.len) : (i += 1) {
                path_buf[n] = name[i];
                n += 1;
            }
            path_buf[n] = 0;
            path = #ptr_from_int([*:0]const u8, #int_from_ptr(&path_buf));
        }
    }
    const data = read_file(path) ?? return;
    if (data.len < 44 or data[0] != 'T' or data[1] != 'Z' or data[2] != 'i' or data[3] != 'f') return;
    var at: usize = 0;
    var wide = false;
    if (data[4] != 0) { // 第 2 版起：跳过 32 位的那块，读后面 64 位的
        const c = data.ptr + 20;
        const v1 = be32(c + 12) as usize * 5 + be32(c + 16) as usize * 6 + be32(c + 20) as usize + be32(c + 8) as usize * 8 + be32(c) as usize + be32(c + 4) as usize;
        at = 44 + v1;
        wide = true;
        if (at + 44 > data.len) return;
    }
    const c = data.ptr + at + 20;
    const isut = be32(c) as usize;
    const isstd = be32(c + 4) as usize;
    const leaps = be32(c + 8) as usize;
    const count = be32(c + 12) as usize;
    const types = be32(c + 16) as usize;
    const chars = be32(c + 20) as usize;
    const tw: usize = if (wide) 8 else 4;
    const body = at + 44;
    const need = body + count * tw + count + types * 6 + chars + leaps * (tw + 4) + isstd + isut;
    if (need > data.len or types == 0) return;
    if (!wide) return; // 只有第 1 版的文件（很老了）：按 UTC
    zone = .{
        .count,
        .times = data.ptr + body,
        .index = data.ptr + body + count * 8,
        .types = data.ptr + body + count * 9,
        .type_count = types,
        .names = data.ptr + body + count * 9 + types * 6,
        .name_count = chars,
    };
}

// 时刻 t 用的类型
fn type_at(t: i64) ?usize {
    if (zone.type_count == 0) return null;
    if (zone.count == 0 or t < be64(zone.times)) return 0;
    var lo: usize = 0;
    var hi: usize = zone.count; // 找最后一个 <= t 的
    while (hi - lo > 1) {
        const mid = (lo + hi) / 2;
        if (be64(zone.times + mid * 8) <= t) lo = mid else hi = mid;
    }
    const k = zone.index[lo] as usize;
    return if (k < zone.type_count) k else null;
}

// 从 1970-01-01 起的天数 → 年月日（Howard Hinnant 的 civil_from_days）
fn days_from_civil(y0: i64, m: i64, d: i64) i64 {
    const y = if (m <= 2) y0 - 1 else y0;
    const era = (if (y >= 0) y else y - 399) / 400;
    const yoe = y - era * 400;
    const doy = (153 * (if (m > 2) m - 3 else m + 9) + 2) / 5 + d - 1;
    const doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + doe - 719468;
}

fn fill(t: i64, off: i64, dst: bool, name: [*:0]const u8, tm: *Tm) void {
    const local = t + off;
    var day = local / 86400;
    var secs = local % 86400;
    if (secs < 0) {
        secs += 86400;
        day -= 1;
    }
    const z = day + 719468;
    const era = (if (z >= 0) z else z - 146096) / 146097;
    const doe = z - era * 146097;
    const yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp = (5 * doy + 2) / 153;
    const d = doy - (153 * mp + 2) / 5 + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + (if (m <= 2) 1 else 0);
    var wday = (day + 4) % 7;
    if (wday < 0) wday += 7;
    tm.* = .{
        .sec = #trunc(i32, secs % 60),
        .min = #trunc(i32, (secs / 60) % 60),
        .hour = #trunc(i32, secs / 3600),
        .mday = #trunc(i32, d),
        .mon = #trunc(i32, m - 1),
        .year = #trunc(i32, y - 1900),
        .wday = #trunc(i32, wday),
        .yday = #trunc(i32, day - days_from_civil(y, 1, 1)),
        .isdst = if (dst) 1 else 0,
        .gmtoff = off,
        .zone = name,
    };
}

export fn localtime_r(t: *const i64, tm: *Tm) ?*Tm {
    zone_lock.lock();
    if (!zone_ready) {
        load_zone();
        zone_ready = true;
    }
    zone_lock.unlock();
    if (type_at(t.*)) |k| {
        const e = zone.types + k * 6;
        const off = #bit_cast(i32, be32(e)) as i64;
        const ni = e[5] as usize;
        const name: [*:0]const u8 = if (ni < zone.name_count) #ptr_from_int([*:0]const u8, #int_from_ptr(zone.names + ni)) else "";
        fill(t.*, off, e[4] != 0, name, tm);
    } else {
        fill(t.*, 0, false, "UTC", tm);
    }
    return tm;
}

// 下次 localtime_r 重新按 TZ 读（TZ 改了以后调）
export fn tzset() void {
    zone_lock.lock();
    zone_ready = false;
    zone = .{};
    zone_lock.unlock();
}

export fn gmtime_r(t: *const i64, tm: *Tm) ?*Tm {
    fill(t.*, 0, false, "GMT", tm);
    return tm;
}
