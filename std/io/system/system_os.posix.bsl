// 系统信息的 Linux（和安卓）部分（system.bsl 用）：全从 /proc 读，只有盘的大小要问系统
import std.core.c;
import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.core.time.{Duration};
import std.sys;
import std.sys.posix;
import ..index as io;

pub fn os_memory() !Memory {
    var room: [8192]u8 = undefined;
    const s = try read("/proc/meminfo", &room);
    const total = line_of(s, "MemTotal:") ?? return error.unexpected;
    return .{ .total = total * 1024, .free = (line_of(s, "MemAvailable:") ?? line_of(s, "MemFree:") ?? 0) * 1024 };
}

// MemTotal:       65771436 kB
fn line_of(s: []const u8, name: []const u8) ?u64 {
    var it = s.lines();
    while (it.next()) |line| { if (line.strip_prefix(name)) |x| return number(x.trim().before(" ")); }
    return null;
}

pub fn os_cpu_time() !CpuTime {
    var room: [8192]u8 = undefined;
    // cpu  user nice system idle iowait irq softirq steal …：头一行是所有核加起来的
    var it = (try read("/proc/stat", &room)).before("\n").split_whitespace();
    _ = it.next();
    var busy: u64 = 0;
    var idle: u64 = 0;
    var i: usize = 0;
    while (it.next()) |x| : (i += 1) {
        if (i >= 8) break; // 后面的 guest 已经算在 user 里了
        const n = number(x) ?? return error.unexpected;
        if (i == 3 or i == 4) idle += n else busy += n;
    }
    return .{ .busy = ticks(busy), .idle = ticks(idle) };
}

pub fn os_uptime() !Duration {
    var room: [128]u8 = undefined;
    const s = try read("/proc/uptime", &room);
    return .from_secs_f64(fmt.parse_float(f64, s.before(" ")) catch return error.unexpected);
}

pub fn os_hostname(a: mem.Allocator) ![]u8 {
    var room: [256]u8 = undefined;
    return mem.dupe(a, u8, (try read("/proc/sys/kernel/hostname", &room)).trim());
}

pub fn os_disk_space(a: mem.Allocator, path: []const u8) !DiskSpace {
    const z = c.dupe_z(a, path);
    defer c.free_z(a, z);
    var s: Statvfs = undefined;
    if (statvfs(z.ptr, &s) != 0) return if (io.exists(io.blocking(), path)) error.access_denied else error.not_found;
    const unit = s.fragment as u64;
    return .{ .total = s.blocks as u64 * unit, .free = s.available as u64 * unit };
}

pub fn os_processes(@arena a: mem.Allocator) ![]Process {
    const fs = io.blocking();
    var out = List(Process).init(a);
    var room: [4096]u8 = undefined;
    for e in try fs.read_dir(a, "/proc") {
        const pid = fmt.parse_int(u32, e.name, 10) catch continue;
        var name: [64]u8 = undefined;
        const s = read(try fmt.buf_print(&name, $"/proc/{pid}/stat"), &room) catch continue; // 列出来以后它退了
        if (parse_stat(a, pid, s)) |p| out.push(p);
    }
    return out.items;
}

pub fn os_program_path(a: mem.Allocator, pid: u32) ![]u8 {
    var name: [32]u8 = undefined;
    const link = try fmt.buf_print(&name, $"/proc/{pid}/exe\x00");
    var out: [4096]u8 = undefined;
    const n = readlink(link.ptr as [*:0]const u8, &out, out.len);
    if (n <= 0) return if (posix.errno() == 13) error.access_denied else error.not_found; // EACCES；内核的线程没有程序，也是 ENOENT
    return mem.dupe(a, u8, out[0 .. n as usize]);
}

pub fn os_kill(pid: u32) !void {
    if (send_signal(pid as i32, 9) == 0) return; // SIGKILL
    return if (posix.errno() == 1) error.access_denied else error.not_found; // EPERM、ESRCH
}

// 1234 (名字) S 1 …：名字里能有空格、括号，从最后一个 ) 往后数。第几项照 proc(5) 的 stat，从 1 起
fn parse_stat(a: mem.Allocator, pid: u32, s: []const u8) ?Process {
    const from = (s.index_of("(") ?? return null) + 1;
    const to = s.last_index_of(")") ?? return null;
    if (to < from) return null;
    var p = Process{ .pid, .parent = 0, .name = mem.dupe(a, u8, s[from..to]) };
    var it = s[to + 1 ..].split_whitespace();
    var i: usize = 3;
    var used: u64 = 0;
    while (it.next()) |x| : (i += 1) {
        switch (i) {
            4 => { p.parent = (number(x) ?? 0) as u32; },
            14, 15 => { used += number(x) ?? 0; }, // 自己的用户、内核时间，不带已经退了的孩子的
            20 => { p.threads = (number(x) ?? 0) as u32; },
            24 => { p.memory = (number(x) ?? 0) * sys.page_size(); break; },
            else => {},
        }
    }
    p.cpu = ticks(used);
    return p;
}

fn read(path: []const u8, room: []u8) ![]const u8 {
    const fs = io.blocking();
    const f = try fs.open(path);
    defer f.close(fs);
    var n: usize = 0;
    while (n < room.len) {
        const got = try f.read(fs, room[n..]);
        if (got == 0) break;
        n += got;
    }
    return room[0..n];
}

fn number(s: []const u8) ?u64 { return fmt.parse_int(u64, s, 10) catch null; }

// /proc 里的时间一格是百分之一秒（USER_HZ，各个架构都是 100）
fn ticks(n: u64) Duration { return .from_ms(n * 10); }

// 前面几项各家 C 库都一样长（unsigned long）
const Statvfs = struct { block: usize, fragment: usize, blocks: usize, free: usize, available: usize, rest: [32]usize };

extern fn statvfs(path: [*:0]const u8, out: *Statvfs) i32;
extern fn readlink(path: [*:0]const u8, out: [*]u8, n: usize) isize;
@link_name("kill") extern fn send_signal(pid: i32, signal: i32) i32;
