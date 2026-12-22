//! 时间：clock_gettime、time、nanosleep，本地时间（localtime_r：TZif 文件和 POSIX 的 TZ 规则串，见下面“本地时间”）。
//! clock_gettime 走 vDSO 的 __vdso_clock_gettime（aarch64 是 __kernel_clock_gettime；不进内核；入口时按 auxv 的 AT_SYSINFO_EHDR 找，找不到退回系统调用）。

import .sys.{Lock, Phdr, call, check, int, s, p, set_errno};
import .arch;
import .abi;
import .file.{open, close, read};
import .mem.{malloc};
import .process.{getenv};

pub export fn clock_gettime(id: i32, ts: *[2]i64) i32 {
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
// 动态段里的 DT_HASH / DT_SYMTAB / DT_STRTAB，按名字找；不查符号版本：x86_64 的只有 LINUX_2.6、aarch64 的只有 LINUX_2.6.39 这一版）

var vdso_clock_gettime: usize = 0;

// vDSO 的 ELF 头、符号：32 位的程序拿到的是 ELF32 的（字段宽度不同，符号的字段次序也不同）
const Ehdr = struct {
    ident: [16]u8,
    kind: u16,
    machine: u16,
    version: u32,
    entry: usize,
    phoff: usize,
    shoff: usize,
    flags: u32,
    ehsize: u16,
    phentsize: u16,
    phnum: u16,
    shentsize: u16,
    shnum: u16,
    shstrndx: u16
};
const Sym = if (#size_of(usize) == 4) Sym32 else Sym64;
const Sym64 = struct { name: u32, info: u8, other: u8, shndx: u16, value: u64, size: u64 };
const Sym32 = struct { name: u32, value: u32, size: u32, info: u8, other: u8, shndx: u16 };

pub fn init_vdso(base: usize) void {
    if (base == 0) return;
    const eh = #ptr_from_int(*const Ehdr, base);
    const ph: [*]const Phdr = #ptr_from_int([*]const Phdr, base + eh.phoff as usize);
    var bias: usize = 0;
    var dynamic: usize = 0;
    var have_load = false;
    for i in [0 .. (eh.phnum as usize)) {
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
    const dyn: [*]const [2]usize = #ptr_from_int([*]const [2]usize, base + dynamic); // d_tag、d_val：各一个字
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
    const want = arch.vdso_clock_gettime;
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
    return int(check(abi.nanosleep(#int_from_ptr(req), p(rem))));
}

// 32 位的 std 按 musl 的 time64 名字调（time_t 是 64 位的那套）：同上面的（这里的 timespec、time_t 本来就是 64 位的）；64 位上没人调
export fn __clock_gettime64(id: i32, ts: *[2]i64) i32 {
    return clock_gettime(id, ts);
}

export fn __time64(out: ?*i64) i64 {
    return time(out);
}

export fn __nanosleep_time64(req: *const [2]i64, rem: ?*anyopaque) i32 {
    return nanosleep(req, rem);
}

export fn usleep(us: u32) i32 {
    const req = [2]i64{ (us / 1000000) as i64, ((us % 1000000) * 1000) as i64 };
    return nanosleep(&req, null);
}

// ---------------------------------------------------------------- 本地时间
// 时区从哪来（同 glibc）：TZ 没设读 /etc/localtime；TZ 是“:文件”或者 /usr/share/zoneinfo 下有这个名字的文件时读文件（TZif，RFC 8536），
// 不然按 POSIX 的 TZ 规则串（“EST5EDT,M3.2.0/2,M11.1.0/2”）。TZif 最后一个跳变以后按文件结尾的规则串算（只带到某年的“瘦”数据）。

// struct tm（std 的 LocalTime）：九个 int、long 的 gmtoff（64 位上前面补 4 字节）、zone（64 位 56 字节、gmtoff 在 40；32 位 44、在 36）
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

const Table = struct {
    count: usize = 0, // 跳变的个数
    times: [*]const u8 = undefined, // 跳变的时刻（大端的 i64）
    index: [*]const u8 = undefined, // 每个跳变以后的类型
    types: [*]const u8 = undefined, // 类型：大端的 i32 偏移、是不是夏令时、缩写的下标（6 字节一个）
    type_count: usize = 0,
    names: [*]const u8 = undefined, // 缩写（0 结尾的一串）
    name_count: usize = 0,
};

// POSIX 的规则里一个切换日：Jn（1..365，不数 2 月 29）、n（0..365）、Mm.w.d（m 月第 w 个星期 d，w = 5 是最后一个）；secs 是当地的钟点
const Change = struct { kind: u8 = 0, day: i64 = 0, month: i64 = 0, week: i64 = 0, secs: i64 = 7200 };

const Rule = struct {
    std_off: i64 = 0, // 东边为正（UTC + 它 = 当地）
    dst_off: i64 = 0,
    has_dst: bool = false,
    start: Change = .{},
    end: Change = .{},
    std_name: [16]u8 = undefined, // 0 结尾
    dst_name: [16]u8 = undefined,
};

var zone_lock: Lock = .{};
var zone_ready = false;
var table: Table = .{};
var rule: ?Rule = null;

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

fn zstr(z: [*:0]const u8) []const u8 {
    var n: usize = 0;
    while (z[n] != 0) n += 1;
    return z[0..n];
}

fn load_zone() void {
    table = .{};
    rule = null;
    const tz = if (getenv("TZ")) |v| zstr(v) else "";
    if (getenv("TZ") == null) {
        _ = load_file("/etc/localtime");
        return;
    }
    var name = tz;
    const explicit_file = name.len > 0 and name[0] == ':';
    if (explicit_file) name = name[1..];
    if (name.len == 0) return; // 空的：UTC
    var path_buf: [512]u8 = undefined;
    var n: usize = 0;
    if (name[0] != '/') {
        for c in "/usr/share/zoneinfo/" { path_buf[n] = c; n += 1; }
    }
    if (n + name.len + 1 > path_buf.len) return;
    for c in name { path_buf[n] = c; n += 1; }
    path_buf[n] = 0;
    if (load_file(#ptr_from_int([*:0]const u8, #int_from_ptr(&path_buf)))) return;
    if (!explicit_file) rule = parse_rule(name);
}

// TZif：第 2 版起读后面 64 位的那块和结尾的规则串
fn load_file(path: [*:0]const u8) bool {
    const data = read_file(path) ?? return false;
    if (data.len < 44 or data[0] != 'T' or data[1] != 'Z' or data[2] != 'i' or data[3] != 'f') return false;
    if (data[4] == 0) return false; // 只有第 1 版的文件（很老了）
    const h1 = data.ptr + 20;
    const v1 = be32(h1 + 12) as usize * 5
        + be32(h1 + 16) as usize * 6
        + be32(h1 + 20) as usize
        + be32(h1 + 8) as usize * 8
        + be32(h1) as usize
        + be32(h1 + 4) as usize;
    const at = 44 + v1;
    if (at + 44 > data.len) return false;
    const c = data.ptr + at + 20;
    const isut = be32(c) as usize;
    const isstd = be32(c + 4) as usize;
    const leaps = be32(c + 8) as usize;
    const count = be32(c + 12) as usize;
    const types = be32(c + 16) as usize;
    const chars = be32(c + 20) as usize;
    const body = at + 44;
    const end = body + count * 9 + types * 6 + chars + leaps * 12 + isstd + isut;
    if (end > data.len or types == 0) return false;
    table = .{
        .count,
        .times = data.ptr + body,
        .index = data.ptr + body + count * 8,
        .types = data.ptr + body + count * 9,
        .type_count = types,
        .names = data.ptr + body + count * 9 + types * 6,
        .name_count = chars,
    };
    // 结尾：“\n规则串\n”
    if (end + 2 <= data.len and data[end] == '\n') {
        var stop = end + 1;
        while (stop < data.len and data[stop] != '\n') stop += 1;
        if (stop > end + 1) rule = parse_rule(data[(end + 1) .. stop]);
    }
    return true;
}

// ---------------------------------------------------------------- POSIX 的 TZ 规则串

const Parser = struct {
    text: []const u8,
    at: usize = 0,

    fn peek(self: *Parser) u8 {
        return if (self.at < self.text.len) self.text[self.at] else 0;
    }

    fn eat(self: *Parser, c: u8) bool {
        if (self.peek() != c) return false;
        self.at += 1;
        return true;
    }

    fn number(self: *Parser) ?i64 {
        var v: i64 = 0;
        const start = self.at;
        while (self.peek() >= '0' and self.peek() <= '9') {
            v = v * 10 + (self.peek() - '0') as i64;
            self.at += 1;
        }
        return if (self.at == start) null else v;
    }

    // 名字：至少三个字母，或者 <…> 里的（可以有数字和正负号）
    fn name(self: *Parser, out: *[16]u8) bool {
        var n: usize = 0;
        if (self.eat('<')) {
            while (self.peek() != '>' and self.peek() != 0) {
                if (n + 1 < out.len) out[n] = self.peek();
                n += 1;
                self.at += 1;
            }
            if (!self.eat('>')) return false;
        } else {
            while ((self.peek() >= 'a' and self.peek() <= 'z') or (self.peek() >= 'A' and self.peek() <= 'Z')) {
                if (n + 1 < out.len) out[n] = self.peek();
                n += 1;
                self.at += 1;
            }
        }
        out[#min(n, out.len - 1)] = 0;
        return n >= 3;
    }

    // [+|-]hh[:mm[:ss]] → 秒
    fn clock(self: *Parser) ?i64 {
        var sign: i64 = 1;
        if (self.eat('-')) sign = -1 else _ = self.eat('+');
        var v = (self.number() ?? return null) * 3600;
        if (self.eat(':')) {
            v += (self.number() ?? return null) * 60;
            if (self.eat(':')) v += self.number() ?? return null;
        }
        return sign * v;
    }

    fn change(self: *Parser) ?Change {
        var c = Change{};
        if (self.eat('J')) {
            c.kind = 0;
            c.day = self.number() ?? return null;
        } else if (self.eat('M')) {
            c.kind = 2;
            c.month = self.number() ?? return null;
            if (!self.eat('.')) return null;
            c.week = self.number() ?? return null;
            if (!self.eat('.')) return null;
            c.day = self.number() ?? return null;
        } else {
            c.kind = 1;
            c.day = self.number() ?? return null;
        }
        if (self.eat('/')) c.secs = self.clock() ?? return null;
        return c;
    }
};

fn parse_rule(text: []const u8) ?Rule {
    var r = Rule{};
    var ps = Parser{ .text };
    if (!ps.name(&r.std_name)) return null;
    r.std_off = -(ps.clock() ?? return null); // 串里西边为正
    if (ps.at == text.len) return r;
    if (!ps.name(&r.dst_name)) return null;
    r.has_dst = true;
    r.dst_off = r.std_off + 3600;
    if (ps.peek() != ',' and ps.peek() != 0) r.dst_off = -(ps.clock() ?? return null);
    if (!ps.eat(',')) { // 没写切换日：同 glibc 用美国的规则
        r.start = .{ .kind = 2, .month = 3, .week = 2, .day = 0 };
        r.end = .{ .kind = 2, .month = 11, .week = 1, .day = 0 };
        return r;
    }
    r.start = ps.change() ?? return null;
    if (!ps.eat(',')) return null;
    r.end = ps.change() ?? return null;
    return r;
}

// 向下取整的除法和余数（余数和除数同号）
fn div_floor(a: i64, b: i64) i64 {
    const q = a / b;
    return if ((a % b != 0) and ((a < 0) != (b < 0))) q - 1 else q;
}

fn mod_floor(a: i64, b: i64) i64 {
    return a - div_floor(a, b) * b;
}

fn leap(y: i64) bool {
    return (mod_floor(y, 4) == 0 and mod_floor(y, 100) != 0) or mod_floor(y, 400) == 0;
}

// 切换日在 year 年的当地时刻（从 1970 起的秒，按当地的钟）
fn change_at(c: Change, year: i64) i64 {
    var days: i64 = 0;
    switch (c.kind) {
        0 => days = days_from_civil(year, 1, 1) + c.day - 1 + (if (leap(year) and c.day >= 60) 1 else 0),
        1 => days = days_from_civil(year, 1, 1) + c.day,
        else => {
            const first = days_from_civil(year, c.month, 1);
            const dow = mod_floor(first + 4, 7); // 1970-01-01 是星期四
            var day = 1 + mod_floor(c.day - dow, 7) + (c.week - 1) * 7;
            const lens = [_]i64{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
            const len = lens[(c.month - 1) as usize] + (if (c.month == 2 and leap(year)) 1 else 0);
            while (day > len) day -= 7;
            days = first + day - 1;
        },
    }
    return days * 86400 + c.secs;
}

// t 时刻用规则里的哪一个：（偏移、是不是夏令时）
fn rule_at(r: *const Rule, t: i64) struct { off: i64, dst: bool } {
    if (!r.has_dst) return .{ .off = r.std_off, .dst = false };
    const year = year_of(t + r.std_off);
    const start = change_at(r.start, year) - r.std_off; // 开始时按标准时间的钟
    const end = change_at(r.end, year) - r.dst_off; // 结束时按夏令时的钟
    const dst = if (start < end) (t >= start and t < end) else (t < end or t >= start); // 南半球：跨年
    return .{ .off = if (dst) r.dst_off else r.std_off, .dst = dst };
}

// 从 1970-01-01 起的天数 → 年月日（Howard Hinnant 的 civil_from_days / days_from_civil）
fn days_from_civil(y0: i64, m: i64, d: i64) i64 {
    const y = if (m <= 2) y0 - 1 else y0;
    const era = (if (y >= 0) y else y - 399) / 400;
    const yoe = y - era * 400;
    const doy = (153 * (if (m > 2) m - 3 else m + 9) + 2) / 5 + d - 1;
    const doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + doe - 719468;
}

const Civil = struct { year: i64, month: i64, day: i64, days: i64, secs: i64 };

fn civil(local: i64) Civil {
    const days = div_floor(local, 86400);
    const secs = local - days * 86400;
    const z = days + 719468;
    const era = (if (z >= 0) z else z - 146096) / 146097;
    const doe = z - era * 146097;
    const yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp = (5 * doy + 2) / 153;
    const d = doy - (153 * mp + 2) / 5 + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    return .{ .year = yoe + era * 400 + (if (m <= 2) 1 else 0), .month = m, .day = d, .days = days, .secs = secs };
}

fn year_of(local: i64) i64 {
    return civil(local).year;
}

fn fill(t: i64, off: i64, dst: bool, name: [*:0]const u8, tm: *Tm) void {
    const c = civil(t + off);
    tm.* = .{
        .sec = #trunc(i32, c.secs % 60),
        .min = #trunc(i32, (c.secs / 60) % 60),
        .hour = #trunc(i32, c.secs / 3600),
        .mday = #trunc(i32, c.day),
        .mon = #trunc(i32, c.month - 1),
        .year = #trunc(i32, c.year - 1900),
        .wday = #trunc(i32, mod_floor(c.days + 4, 7)),
        .yday = #trunc(i32, c.days - days_from_civil(c.year, 1, 1)),
        .isdst = if (dst) 1 else 0,
        .gmtoff = off as isize,
        .zone = name,
    };
}

// 表里 t 时刻的类型（最后一个跳变以后、有规则串时 null：按规则算）
fn type_at(t: i64) ?usize {
    if (table.type_count == 0) return null;
    if (table.count == 0) return if (rule != null) null else 0;
    if (t < be64(table.times)) return 0;
    var lo: usize = 0;
    var hi: usize = table.count; // 找最后一个 <= t 的
    while (hi - lo > 1) {
        const mid = (lo + hi) / 2;
        if (be64(table.times + mid * 8) <= t) lo = mid else hi = mid;
    }
    if (lo == table.count - 1 and rule != null) return null;
    const k = table.index[lo] as usize;
    return if (k < table.type_count) k else null;
}

export fn localtime_r(t: *const i64, tm: *Tm) ?*Tm {
    zone_lock.lock();
    defer zone_lock.unlock();
    if (!zone_ready) {
        load_zone();
        zone_ready = true;
    }
    if (type_at(t.*)) |k| {
        const e = table.types + k * 6;
        const ni = e[5] as usize;
        const name: [*:0]const u8 = if (ni < table.name_count) #ptr_from_int(
            [*:0]const u8, #int_from_ptr(table.names + ni)
        )
            else "";
        fill(t.*, #bit_cast(i32, be32(e)) as i64, e[4] != 0, name, tm);
    } else if (rule) |*r| {
        const at = rule_at(r, t.*);
        const name = if (at.dst) &r.dst_name else &r.std_name;
        fill(t.*, at.off, at.dst, #ptr_from_int([*:0]const u8, #int_from_ptr(name)), tm);
    } else {
        fill(t.*, 0, false, "UTC", tm);
    }
    return tm;
}

// 32 位的 std 调的 time64 名字（同上面的 __clock_gettime64）
export fn __localtime64_r(t: *const i64, tm: *Tm) ?*Tm {
    return localtime_r(t, tm);
}

// 下次 localtime_r 重新按 TZ 读（TZ 改了以后调）
export fn tzset() void {
    zone_lock.lock();
    zone_ready = false;
    zone_lock.unlock();
}

export fn gmtime_r(t: *const i64, tm: *Tm) ?*Tm {
    fill(t.*, 0, false, "GMT", tm);
    return tm;
}
