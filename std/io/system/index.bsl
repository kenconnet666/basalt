//*
这台机器和上面跑着的程序（std.md 第 6 节；2026-12-31 自己定的，参考 psutil、gopsutil、Node 的 os）：监控、任务管理器、性能面板用。

    const m = try system.memory();                     // m.total、m.free（还能要到的，不只是空着的）
    var last = try system.cpu_time();
    try fs.sleep(.from_secs(1));
    const now = try system.cpu_time();
    io.println($"cpu {now.busy_since(last) * 100:.0}%  memory {m.used() * 100 / m.total}%  up {system.uptime()}");
    const d = try system.disk_space(a, "C:/");          // 这个路径所在的盘
    for *p in try system.processes(a) { io.println($"{p.pid} {p.name} {fmt.bytes(p.memory)}"); }

都是当场去问系统，不起线程、不缓存。一个进程占了多少处理器要自己隔一段时间拿两次 cpu_time 相减，和整台机器的一样。
看不到别人的进程的内存、时间时（权限不够）那几样是 0，进程还是列出来。
网页里的 wasm、WASI、单片机没有这些：error.unsupported。几个核是 thread.cpu_count()，本进程的号是 process.id()。
*//
import builtin;
import std.core.mem;
import std.core.time.{Duration};

const here = builtin.os != .wasi; // WASI 走的是 posix 那份，那边没有 /proc

/// 物理内存，字节
pub const Memory = struct {
    total: u64,
    free: u64, // 马上还能要到的：空着的加上缓存能让出来的（Linux 的 MemAvailable、Windows 的可用）

    pub fn used(self: Memory) u64 { return self.total -| self.free; }
};

pub fn memory() !Memory {
    return if (comptime here) os_memory() else error.unsupported;
}

/// 开机到现在所有核加起来的时间：两次的一减就是这一段的占用
pub const CpuTime = struct {
    busy: Duration,
    idle: Duration,

    /// 从 earlier 到这一次忙了几成（0 到 1；所有核都满了是 1）
    @also_called("usage", "percent", "usage_since", "cpu_percent")
    pub fn busy_since(self: CpuTime, earlier: CpuTime) f64 {
        const busy = self.busy - earlier.busy;
        const all = busy + (self.idle - earlier.idle);
        return if (all.ns == 0) 0 else busy / all;
    }
};

@also_called("cpu_times", "cpu_usage", "cpu_percent")
pub fn cpu_time() !CpuTime {
    return if (comptime here) os_cpu_time() else error.unsupported;
}

/// 开机多久了
pub fn uptime() !Duration {
    return if (comptime here) os_uptime() else error.unsupported;
}

/// 这台机器的名字（从 a 分配）
@also_called("host_name", "computer_name", "node_name")
pub fn hostname(a: mem.Allocator) ![]u8 {
    return if (comptime here) os_hostname(a) else error.unsupported;
}

/// 一个盘多大、这个用户还能写多少，字节
pub const DiskSpace = struct {
    total: u64,
    free: u64,

    pub fn used(self: DiskSpace) u64 { return self.total -| self.free; }
};

/// path 所在的盘（文件系统）；没有这个路径是 error.not_found
@also_called("disk_usage", "disk_free", "free_space", "statvfs")
pub fn disk_space(a: mem.Allocator, path: []const u8) !DiskSpace {
    return if (comptime here) os_disk_space(a, path) else error.unsupported;
}

/// 一个跑着的程序
pub const Process = struct {
    pid: u32,
    parent: u32, // 谁起的它；那个可能已经不在了
    name: []const u8, // 程序的文件名，Windows 上带 .exe；Linux 上最多 15 个字节
    memory: u64 = 0, // 实际占着的物理内存，字节
    cpu: Duration = .{ .ns = 0 }, // 到现在用了多少处理器时间（几个线程一起跑的加起来）
    threads: u32 = 0
};

/// 所有跑着的程序，按 pid 排（名字从 a 分配：a 给区的，一起放）
@also_called("process_list", "list_processes", "pids", "tasklist", "ps")
pub fn processes(@arena a: mem.Allocator) ![]Process {
    if (comptime !here) return error.unsupported;
    const out = try os_processes(a);
    out.sort_by(|x, y| => x.pid < y.pid);
    return out;
}

/// 这个进程跑的是哪个程序：完整的路径，从 a 分配（自己的是 process.exe_path）。没有这个进程是 error.not_found，
/// 不让看它（别的用户的、系统的）是 error.access_denied
@also_called("exe_path_of", "process_path", "executable_path", "image_path", "get_module_file_name")
pub fn program_path(a: mem.Allocator, pid: u32) ![]u8 {
    if (comptime !here) return error.unsupported;
    return os_program_path(a, pid);
}

/// 马上结束这个进程，它来不及收尾（没存的就没了）；自己起的用 Child.kill。没有这个进程是 error.not_found，
/// 不许动它是 error.access_denied
@also_called("terminate", "kill_process", "end_process", "taskkill", "signal")
pub fn kill(pid: u32) !void {
    if (comptime !here) return error.unsupported;
    return os_kill(pid);
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import ..process;

test "这台机器：内存、时间、名字、盘都说得出" {
    if (comptime builtin.os in .{ .wasi, .none }) return;
    const a = testing.allocator();
    const m = try memory();
    try #expect(m.total > 64 << 20 and m.free > 0 and m.free <= m.total and m.used() + m.free == m.total);
    const x = try cpu_time();
    var n: u64 = 1;
    for i in [1..20_000_000) { n = n *% 31 +% i; }
    try #expect(n % 2 == 1 or n % 2 == 0);
    const y = try cpu_time();
    try #expect(y.busy + y.idle >= x.busy + x.idle and y.busy_since(x) >= 0 and y.busy_since(x) <= 1);
    try #expect((try uptime()).ns > 0);
    const name = try hostname(a);
    defer mem.free(a, name);
    try #expect(name.len != 0);
    const d = try disk_space(a, ".");
    try #expect(d.total > 0 and d.free <= d.total);
    try #expect_error(error.not_found, disk_space(a, "no/such/folder/here"));
}

test "跑着的程序：里面有自己，占着内存、有线程" {
    if (comptime builtin.os in .{ .wasi, .none }) return;
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const all = try processes(arena.allocator());
    const me = all.find(|p| => p.pid == process.id()) ?? return error.not_listed;
    try #expect(me.memory > 100_000 and me.threads >= 1 and me.name.len != 0);
    for i in [1..all.len) { try #expect(all[i - 1].pid < all[i].pid); }
    try #expect_error(error.not_found, kill(0x7fff_fff0));
    const path = try program_path(arena.allocator(), me.pid);
    try #expect(path == (try process.exe_path(arena.allocator())).!);
    try #expect_error(error.not_found, program_path(arena.allocator(), 0x7fff_fff0));
}
