// 系统信息的 macOS 部分（system.bsl 用）：sysctl、Mach 的 host_statistics、libproc（都在 libSystem 里）
import builtin;
import std.core.c;
import std.core.collections.{List};
import std.core.mem;
import std.core.time;
import std.core.time.{Duration};
import std.sys;
import std.sys.posix;
import ..index as io;

pub fn os_memory() !Memory {
    var total: u64 = 0;
    var n: usize = 8;
    if (sysctlbyname("hw.memsize", &total as *anyopaque, &n, null, 0) != 0) return error.unexpected;
    // vm_statistics64：前四个是空着的、活跃的、不活跃的、锁住的页数
    var v = #zero([64]u32);
    var count: u32 = 38; // HOST_VM_INFO64_COUNT
    if (host_statistics64(mach_host_self(), 4, &v, &count) != 0) return error.unexpected;
    return .{ .total, .free = (v[0] as u64 + v[2]) * sys.page_size() };
}

pub fn os_cpu_time() !CpuTime {
    var v = #zero([4]u32); // 用户、系统、空闲、nice：一格百分之一秒，32 位会绕回来（一个核一年多）
    var count: u32 = 4;
    if (host_statistics(mach_host_self(), 3, &v, &count) != 0) return error.unexpected; // HOST_CPU_LOAD_INFO
    return .{ .busy = .from_ms((v[0] as u64 + v[1] + v[3]) * 10), .idle = .from_ms(v[2] as u64 * 10) };
}

pub fn os_uptime() !Duration {
    var began = #zero([2]i64); // timeval：秒、微秒
    var n: usize = 16;
    if (sysctlbyname("kern.boottime", &began as *anyopaque, &n, null, 0) != 0) return error.unexpected;
    return .from_ms(#max(time.unix_ms() - began[0] * 1000, 0) as u64);
}

pub fn os_hostname(a: mem.Allocator) ![]u8 {
    var room = #zero([256]u8);
    if (gethostname(&room, room.len - 1) != 0) return error.unexpected;
    return mem.dupe(a, u8, room[0 .. room.index_of_byte(0) ?? room.len]);
}

pub fn os_disk_space(a: mem.Allocator, path: []const u8) !DiskSpace {
    const z = c.dupe_z(a, path);
    defer c.free_z(a, z);
    var s: Statfs = undefined;
    // x86_64 上不带后缀的是 32 位 inode 的老布局
    const bad = if (comptime builtin.arch == "x86_64") statfs_inode64(z.ptr, &s) else statfs(z.ptr, &s);
    if (bad != 0) return if (io.exists(io.blocking(), path)) error.access_denied else error.not_found;
    return .{ .total = s.blocks * s.block, .free = s.available * s.block };
}

pub fn os_processes(@arena a: mem.Allocator) ![]Process {
    var pids = List(i32).init(a);
    pids.resize(4096, 0);
    while (true) {
        const n = proc_listallpids(pids.items.ptr as *anyopaque, (pids.items.len * 4) as i32);
        if (n <= 0) return error.unexpected;
        if (n as usize < pids.items.len) { pids.truncate(n as usize); break; }
        pids.resize(pids.items.len * 2, 0);
    }
    var base = [2]u32{ 1, 1 };
    _ = mach_timebase_info(&base);
    var out = List(Process).init(a);
    for pid in pids.items {
        if (pid <= 0) continue; // 0 是内核
        var x: TaskAll = undefined;
        const whole = proc_pidinfo(pid, 2, 0, &x as *anyopaque, #size_of(TaskAll) as i32) == #size_of(TaskAll) as i32;
        // 别人的只给看是谁：PROC_PIDTBSDINFO
        if (!whole and proc_pidinfo(pid, 3, 0, &x.who as *anyopaque, #size_of(Who) as i32) != #size_of(Who) as i32)
            continue;
        const long = x.who.name[0 .. x.who.name.index_of_byte(0) ?? x.who.name.len];
        const short = x.who.command[0 .. x.who.command.index_of_byte(0) ?? x.who.command.len];
        var p = Process{
            .pid = pid as u32,
            .parent = x.who.parent,
            .name = mem.dupe(a, u8, if (long.len != 0) long else short)
        };
        if (whole) {
            p.memory = x.used.resident;
            p.threads = x.used.threads as u32;
            // 时间是 Mach 的一格：Apple 芯片上不是一纳秒
            p.cpu = .from_ns(((x.used.user + x.used.system) as u128 * base[0] / base[1]) as u64);
        }
        out.push(p);
    }
    return out.items;
}

pub fn os_program_path(a: mem.Allocator, pid: u32) ![]u8 {
    var out: [4096]u8 = undefined;
    const n = proc_pidpath(pid as i32, &out, out.len as u32);
    if (n <= 0) return if (posix.errno() == 1) error.access_denied else error.not_found;
    return mem.dupe(a, u8, out[0 .. n as usize]);
}

pub fn os_kill(pid: u32) !void {
    if (send_signal(pid as i32, 9) == 0) return; // SIGKILL
    return if (posix.errno() == 1) error.access_denied else error.not_found; // EPERM、ESRCH
}

// proc_bsdinfo（136 字节）、proc_taskinfo（96 字节）：sys/proc_info.h
const Who = struct {
    flags: u32, status: u32, exit_status: u32, pid: u32, parent: u32, ids: [7]u32,
    command: [16]u8, name: [32]u8,
    files: u32, group: u32, jobs: u32, terminal: u32, terminal_group: u32, nice: i32, started: [2]u64
};
const Used = struct {
    virtual: u64, resident: u64, user: u64, system: u64, threads_user: u64, threads_system: u64,
    counts: [9]i32, threads: i32, running: i32, priority: i32
};
const TaskAll = struct { who: Who, used: Used };

// statfs（64 位 inode 的那版）的前面几项
const Statfs = struct { block: u32, best: i32, blocks: u64, free: u64, available: u64, rest: [2200]u8 };

comptime {
    if (#size_of(Who) != 136 or #size_of(Used) != 96) #compile_error("proc_info.h: the layout is wrong");
}

extern fn sysctlbyname(name: [*:0]const u8, out: ?*anyopaque, n: *usize, new: ?*anyopaque, new_n: usize) i32;
extern fn mach_host_self() u32;
extern fn host_statistics(host: u32, kind: i32, out: [*]u32, count: *u32) i32;
extern fn host_statistics64(host: u32, kind: i32, out: [*]u32, count: *u32) i32;
extern fn mach_timebase_info(out: *[2]u32) i32;
extern fn gethostname(out: [*]u8, n: usize) i32;
extern fn statfs(path: [*:0]const u8, out: *Statfs) i32;
@link_name("statfs$INODE64") extern fn statfs_inode64(path: [*:0]const u8, out: *Statfs) i32;
extern fn proc_listallpids(out: ?*anyopaque, n: i32) i32;
extern fn proc_pidinfo(pid: i32, kind: i32, arg: u64, out: *anyopaque, n: i32) i32;
extern fn proc_pidpath(pid: i32, out: [*]u8, n: u32) i32;
@link_name("kill") extern fn send_signal(pid: i32, signal: i32) i32;
