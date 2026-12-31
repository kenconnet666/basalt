// 系统信息的 Windows 部分（system.bsl 用）
import std.core.collections.{List};
import std.core.mem;
import std.core.text;
import std.core.time.{Duration};
import std.sys.win32;

pub fn os_memory() !Memory {
    var s = MemoryStatus{};
    if (GlobalMemoryStatusEx(&s) == 0) return error.unexpected;
    return .{ .total = s.total, .free = s.available };
}

pub fn os_cpu_time() !CpuTime {
    var idle: u64 = 0;
    var kernel: u64 = 0; // 连着空闲的
    var user: u64 = 0;
    if (GetSystemTimes(&idle, &kernel, &user) == 0) return error.unexpected;
    return .{ .busy = ticks(kernel + user -| idle), .idle = ticks(idle) };
}

pub fn os_uptime() !Duration {
    return .from_ms(GetTickCount64());
}

pub fn os_hostname(a: mem.Allocator) ![]u8 {
    var w: [256]u16 = undefined;
    var n: u32 = 256;
    if (GetComputerNameExW(1, &w, &n) == 0) return error.unexpected; // ComputerNameDnsHostname
    return text.from_utf16(a, w[0..n]);
}

pub fn os_disk_space(_: mem.Allocator, path: []const u8) !DiskSpace {
    var room: [4096]u16 = undefined;
    const w = win32.wide_z(&room, path) ?? return error.invalid_path;
    var mine: u64 = 0;
    var total: u64 = 0;
    if (GetDiskFreeSpaceExW(w.ptr, &mine, &total, null) == 0) {
        return switch (GetLastError()) {
            2, 3, 15, 123, 267 => error.not_found, // 没有这个文件、路径、盘，名字不对，不是文件夹
            5 => error.access_denied,
            else => error.unexpected
        };
    }
    return .{ .total, .free = mine };
}

pub fn os_processes(@arena a: mem.Allocator) ![]Process {
    return all_processes(a, 1 << 20);
}

// 一次全给：NtQuerySystemInformation(SystemProcessInformation)，不用一个个打开（打不开别人的）。first：头一次给多大，放不下再加
fn all_processes(@arena a: mem.Allocator, first: u32) ![]Process {
    const name = [_]u16{ 'n', 't', 'd', 'l', 'l', 0 };
    const p = GetProcAddress(GetModuleHandleW(&name) ?? return error.unexpected, "NtQuerySystemInformation")
        ?? return error.unexpected;
    const query = #bit_cast(*fn (u32, [*]u8, u32, *u32) i32, p);
    const sa = mem.c_allocator();
    var size = first;
    var buf = mem.alloc(sa, u64, size / 8); // 按 8 对齐
    defer mem.free(sa, buf);
    var need: u32 = 0;
    while (true) {
        const code = query(5, buf.ptr as [*]u8, size, &need);
        if (code >= 0) break;
        if (#bit_cast(u32, code) != 0xC000_0004) return error.unexpected; // STATUS_INFO_LENGTH_MISMATCH：放不下
        size = (#max(need, size) + (256 << 10)) & ~(7 as u32); // 问的这会儿又起了新的
        mem.free(sa, buf);
        buf = mem.alloc(sa, u64, size / 8);
    }
    var out = List(Process).init(a);
    var at: usize = 0;
    while (true) {
        const e = (buf.ptr as [*]u8 + at) as *const Entry;
        const pid = e.pid as u32;
        const letters = if (e.name.ptr) |x| x[0 .. e.name.len / 2] else &.{};
        if (pid != 0) out.push(.{ // 0 是“系统空闲进程”，不是程序
            .pid, .parent = e.parent as u32, .name = text.from_utf16(a, letters), .memory = e.working_set as u64,
            .cpu = ticks(e.user_time + e.kernel_time), .threads = e.threads
        });
        if (e.next == 0) return out.items;
        at += e.next;
    }
}

pub fn os_program_path(a: mem.Allocator, pid: u32) ![]u8 {
    const h = OpenProcess(0x1000, 0, pid) // PROCESS_QUERY_LIMITED_INFORMATION
        ?? return if (GetLastError() == 5) error.access_denied else error.not_found;
    defer _ = CloseHandle(h);
    var w: [32768]u16 = undefined;
    var n: u32 = w.len as u32;
    if (QueryFullProcessImageNameW(h, 0, &w, &n) == 0) return error.not_found; // 正在退
    return text.from_utf16(a, w[0..n]);
}

pub fn os_kill(pid: u32) !void {
    const h = OpenProcess(1, 0, pid) ?? return if (GetLastError() == 5) error.access_denied else error.not_found; // PROCESS_TERMINATE
    defer _ = CloseHandle(h);
    if (TerminateProcess(h, 1) == 0) return error.access_denied;
}

// 100 纳秒一格
fn ticks(n: u64) Duration { return .from_ns(n * 100); }

const MemoryStatus = struct {
    size: u32 = 64, load: u32 = 0, total: u64 = 0, available: u64 = 0, rest: [5]u64 = #zero([5]u64)
};

// SYSTEM_PROCESS_INFORMATION 的前面一截
const Entry = struct {
    next: u32, // 到下一个多少字节；最后一个是 0
    threads: u32,
    reserved: [3]u64,
    created: u64,
    user_time: u64,
    kernel_time: u64,
    name: struct { len: u16, room: u16, ptr: ?[*]const u16 },
    priority: i32,
    pid: usize,
    parent: usize,
    handles: u32,
    session: u32,
    key: usize,
    peak_virtual: usize,
    virtual: usize,
    faults: u32,
    peak_working_set: usize,
    working_set: usize,
};

extern fn GlobalMemoryStatusEx(s: *MemoryStatus) i32;
extern fn GetSystemTimes(idle: *u64, kernel: *u64, user: *u64) i32;
extern fn GetTickCount64() u64;
extern fn GetComputerNameExW(kind: u32, buf: [*]u16, n: *u32) i32;
extern fn GetDiskFreeSpaceExW(path: [*]const u16, mine: *u64, total: *u64, free: ?*u64) i32;
extern fn GetLastError() u32;
extern fn OpenProcess(rights: u32, inherit: i32, pid: u32) ?*anyopaque;
extern fn TerminateProcess(h: *anyopaque, code: u32) i32;
extern fn CloseHandle(h: *anyopaque) i32;
extern fn QueryFullProcessImageNameW(h: *anyopaque, flags: u32, out: [*]u16, n: *u32) i32;
extern fn GetModuleHandleW(name: [*]const u16) ?*anyopaque;
extern fn GetProcAddress(m: *anyopaque, name: [*:0]const u8) ?*anyopaque;

import std.core.testing;

test "进程表：给的地方放不下就要大一点的再来（以前那条路上把负的状态码转成 u32，进程多的机器上 panic）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const few = try all_processes(arena.allocator(), 4096);
    try #expect(few.len > 3);
}
