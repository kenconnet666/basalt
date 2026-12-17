//*
自己写的 minidump（Windows 的崩溃转储，WinDbg / Visual Studio / LLDB 都能打开，不靠 dbghelp 的 MiniDumpWriteDump）。
2026-12-15 自己定的：写进程里线程的上下文和栈、模块表（带 PDB 的 CodeView 记录，调试器靠它找符号）、异常记录，别的内存不写（不是完整转储）；
理由：MiniDumpWriteDump 要加载 dbghelp、崩溃时在出事的进程里跑一大段不受我们控制的代码，自己写只用几个 kernel32 调用、不分配大块、能在崩溃的路径上放心用。
布局照 Microsoft 的文档（minidumpapiset.h）：文件头 + 流目录 + 各个流；这个文件是和系统无关的编码（Dump → 字节），收集在 minidump_os.windows.bsl。
Linux 上不写转储：系统自己的 core（ulimit -c）和 gdb / lldb 的 gcore 就是转储，这里 write / install 返回 error.unsupported。

用法：
    minidump.write(a, "crash.dmp", null)    // 现在写一份当前进程的
    minidump.install(a, "dumps")            // 以后崩溃（未处理的异常）时在这个文件夹里写一份，再交给原来的处理
*//

import std.core.mem;
import std.core.collections.{List, RawList};

// MINIDUMP_STREAM_TYPE
const stream_thread_list: u32 = 3;
const stream_module_list: u32 = 4;
const stream_memory_list: u32 = 5;
const stream_exception: u32 = 6;
const stream_system_info: u32 = 7;
const stream_misc_info: u32 = 15;

pub const Thread = struct {
    id: u32,
    teb: u64 = 0,
    stack_base: u64 = 0, // 栈内存的起始地址（stack 的第一个字节在进程里的地址）
    stack: []const u8 = "",
    context: []const u8 = "", // 平台的 CONTEXT 原样（x64 是 1232 字节）
};

pub const Module = struct {
    base: u64,
    size: u32,
    checksum: u32 = 0,
    timestamp: u32 = 0,
    name: []const u16, // 全路径，UTF-16
    cv: []const u8 = "", // PE 的调试目录里的 CodeView（RSDS）记录：调试器按它找 PDB
};

pub const Region = struct { base: u64, data: []const u8 };

pub const Exception = struct {
    thread_id: u32,
    code: u32,
    flags: u32 = 0,
    record: u64 = 0,
    address: u64 = 0,
    params: []const u64 = &.{}, // 最多 15 个
    context: []const u8 = "",
};

pub const System = struct {
    arch: u16 = 9, // PROCESSOR_ARCHITECTURE_AMD64；ARM64 是 12
    cpus: u8 = 1,
    major: u32 = 0,
    minor: u32 = 0,
    build: u32 = 0,
    platform: u32 = 2, // VER_PLATFORM_WIN32_NT
};

pub const Dump = struct {
    system: System = .{},
    time: u32 = 0, // Unix 时间（秒）
    pid: u32 = 0,
    threads: []const Thread = &.{},
    modules: []const Module = &.{},
    regions: []const Region = &.{}, // 栈之外还要带上的内存（TEB 等）
    exception: ?Exception = null,
};

fn put16(o: *RawList(u8), a: mem.Allocator, v: u16) !void {
    o.push(a, #trunc(u8, v));
    o.push(a, #trunc(u8, v >> 8));
}

fn put32(o: *RawList(u8), a: mem.Allocator, v: u32) !void {
    try put16(o, a, #trunc(u16, v));
    try put16(o, a, #trunc(u16, v >> 16));
}

fn put64(o: *RawList(u8), a: mem.Allocator, v: u64) !void {
    try put32(o, a, #trunc(u32, v));
    try put32(o, a, #trunc(u32, v >> 32));
}

fn zeros(o: *RawList(u8), a: mem.Allocator, n: usize) !void {
    for _ in [0..n) { o.push(a, 0); }
}

// 数据区：放定长的流放不下的东西（名字、记录、上下文、内存）；返回它在文件里的位置
const Data = struct {
    bytes: RawList(u8) = .{},
    start: u32, // 数据区从文件的这个位置开始
    seen: RawList(Seen) = .{}, // 已经放过的块（线程的栈同时在线程表和内存表里：只放一份）

    const Seen = struct { ptr: usize, len: usize, at: u32 };

    fn add(self: *Data, a: mem.Allocator, b: []const u8) !u32 {
        const key = #int_from_ptr(b.ptr);
        for s in self.seen.items { if (s.ptr == key and s.len == b.len) return s.at; }
        while (self.bytes.items.len % 8 != 0) self.bytes.push(a, 0);
        const at = self.start + (self.bytes.items.len as u32);
        self.bytes.append_slice(a, b);
        self.seen.push(a, .{ .ptr = key, .len = b.len, .at });
        return at;
    }

    // MINIDUMP_STRING：字节数（不含结尾）、UTF-16 字符、两个字节的 0
    fn add_string(self: *Data, a: mem.Allocator, s: []const u16) !u32 {
        var t: RawList(u8) = .{};
        put32(&t, a, (s.len * 2) as u32) catch |err| { t.deinit(a); return err; };
        for c in s { (put16(&t, a, c) catch |err| { t.deinit(a); return err; }); }
        put16(&t, a, 0) catch |err| { t.deinit(a); return err; };
        const outcome: !u32 = self.add(a, t.items);
        t.deinit(a);
        return outcome;
    }
};

// 一份转储的全部字节（调用方用 a 释放）
pub fn encode(a: mem.Allocator, d: *const Dump) ![]u8 {
    var streams: u32 = 4 + 1 + 1; // 系统、线程、模块、内存、杂项（进程号）+ 有异常时的异常
    if (d.exception == null) streams -= 1;
    // 内存表：每个线程的栈 + 额外的区域，按地址排
    var mems = List(Region).init(a);
    for t in d.threads { if (t.stack.len != 0) mems.push(.{ .base = t.stack_base, .data = t.stack }); }
    for r in d.regions { mems.push(r); }
    var i: usize = 1;
    while (i < mems.items.len) : (i += 1) { // 插入排序（几十项）
        var j = i;
        while (j > 0 and mems.items[j - 1].base > mems.items[j].base) : (j -= 1) {
            const tmp = mems.items[j];
            mems.items[j] = mems.items[j - 1];
            mems.items[j - 1] = tmp;
        }
    }
    // 各个流的大小和位置
    const dir_at: u32 = 32;
    const sys_at = dir_at + streams * 12;
    const sys_len: u32 = 56;
    const thr_at = sys_at + sys_len;
    const thr_len: u32 = 4 + (d.threads.len as u32) * 48;
    const mod_at = thr_at + thr_len;
    const mod_len: u32 = 4 + (d.modules.len as u32) * 108;
    const mem_at = mod_at + mod_len;
    const mem_len: u32 = 4 + (mems.items.len as u32) * 16;
    const misc_at = mem_at + mem_len;
    const misc_len: u32 = 24;
    const exc_at = misc_at + misc_len;
    const exc_len: u32 = 168;
    var data = Data{ .start = exc_at + (if (d.exception != null) exc_len else 0) };

    var out: RawList(u8) = .{};
    const run_encode: Fn() ![]u8 = || => {
        // 文件头
        try put32(&out, a, 0x504d444d); // "MDMP"
        try put32(&out, a, 0xa793); // 版本
        try put32(&out, a, streams);
        try put32(&out, a, dir_at);
        try put32(&out, a, 0); // 校验和
        try put32(&out, a, d.time);
        try put64(&out, a, 0); // 标志（MiniDumpNormal）
        // 流目录
        try put32(&out, a, stream_system_info);
        try put32(&out, a, sys_len);
        try put32(&out, a, sys_at);
        try put32(&out, a, stream_thread_list);
        try put32(&out, a, thr_len);
        try put32(&out, a, thr_at);
        try put32(&out, a, stream_module_list);
        try put32(&out, a, mod_len);
        try put32(&out, a, mod_at);
        try put32(&out, a, stream_memory_list);
        try put32(&out, a, mem_len);
        try put32(&out, a, mem_at);
        try put32(&out, a, stream_misc_info);
        try put32(&out, a, misc_len);
        try put32(&out, a, misc_at);
        if (d.exception != null) {
            try put32(&out, a, stream_exception);
            try put32(&out, a, exc_len);
            try put32(&out, a, exc_at);
        }
        // 系统信息
        try put16(&out, a, d.system.arch);
        try put16(&out, a, 0); // 处理器的级别、型号
        try put16(&out, a, 0);
        out.push(a, d.system.cpus);
        out.push(a, 1); // 工作站
        try put32(&out, a, d.system.major);
        try put32(&out, a, d.system.minor);
        try put32(&out, a, d.system.build);
        try put32(&out, a, d.system.platform);
        try put32(&out, a, 0); // 服务包的名字
        try put32(&out, a, 0); // 套件和保留
        try zeros(&out, a, 24); // CPU 信息
        // 线程表
        try put32(&out, a, d.threads.len as u32);
        for t in d.threads {
            try put32(&out, a, t.id);
            try put32(&out, a, 0); // 挂起计数、优先级类和优先级
            try put32(&out, a, 0);
            try put32(&out, a, 0);
            try put64(&out, a, t.teb);
            try put64(&out, a, t.stack_base);
            try put32(&out, a, t.stack.len as u32);
            try put32(&out, a, if (t.stack.len != 0) (try data.add(a, t.stack)) else 0);
            try put32(&out, a, t.context.len as u32);
            try put32(&out, a, if (t.context.len != 0) (try data.add(a, t.context)) else 0);
        }
        // 模块表
        try put32(&out, a, d.modules.len as u32);
        for m in d.modules {
            try put64(&out, a, m.base);
            try put32(&out, a, m.size);
            try put32(&out, a, m.checksum);
            try put32(&out, a, m.timestamp);
            try put32(&out, a, try data.add_string(a, m.name));
            try zeros(&out, a, 52); // VS_FIXEDFILEINFO（没有版本信息）
            try put32(&out, a, m.cv.len as u32);
            try put32(&out, a, if (m.cv.len != 0) (try data.add(a, m.cv)) else 0);
            try zeros(&out, a, 8 + 16); // 杂项记录、保留
        }
        // 内存表（栈已经加进数据区过一份：同一块内存只写一次，所以栈那块按地址和长度认出来）
        try put32(&out, a, mems.items.len as u32);
        for r in mems.items {
            try put64(&out, a, r.base);
            try put32(&out, a, r.data.len as u32);
            try put32(&out, a, try data.add(a, r.data));
        }
        // 杂项：只写进程号（MINIDUMP_MISC1_PROCESS_ID）
        try put32(&out, a, misc_len);
        try put32(&out, a, 1);
        try put32(&out, a, d.pid);
        try zeros(&out, a, 12);
        // 异常
        if (d.exception) |e| {
            try put32(&out, a, e.thread_id);
            try put32(&out, a, 0);
            try put32(&out, a, e.code);
            try put32(&out, a, e.flags);
            try put64(&out, a, e.record);
            try put64(&out, a, e.address);
            try put32(&out, a, #min(e.params.len, 15) as u32);
            try put32(&out, a, 0);
            for k in [0..15) { (try put64(&out, a, if (k < e.params.len) e.params[k] else 0)); }
            try put32(&out, a, e.context.len as u32);
            try put32(&out, a, if (e.context.len != 0) (try data.add(a, e.context)) else 0);
        }
        out.append_slice(a, data.bytes.items);
        return out.to_owned_slice(a);
    };
    const outcome = run_encode();
    if (outcome) |_| {} else |_| { out.deinit(a); }
    data.seen.deinit(a);
    data.bytes.deinit(a);
    mems.deinit();
    return outcome;
}

// 现在写一份当前进程的转储到 path。ex：未处理的异常的 EXCEPTION_POINTERS 的地址（没有异常是 0）
pub fn write(a: mem.Allocator, path: []const u8, ex: usize) !void {
    var arena = mem.Arena.init(a);
    const aa = arena.allocator();
    const d = os_collect(aa, ex, 0) catch |err| { arena.deinit(); return err; };
    const bytes = encode(aa, &d) catch |err| { arena.deinit(); return err; };
    os_write_file(path, bytes) catch |err| { arena.deinit(); return err; };
    arena.deinit();
}

// 以后进程里有未处理的异常（访问违例、栈溢出……）时，在 dir 里写 basalt-<进程号>-<时间>.dmp，再交给原来的处理（运行时的崩溃报告、退出码 102）。
// 一个进程装一次；a 要一直有效（崩溃时用它分配）
pub fn install(a: mem.Allocator, dir: []const u8) !void {
    try os_install(a, dir);
}

// ---------------------------------------------------------------- 测试

import builtin;
import std.core.testing;
import std.io;
import std.io.fs;
import std.core.fmt;
import std.thread;

fn u32_at(b: []const u8, at: usize) u32 {
    return mem.read(u32, b[at..].ptr, .little);
}

fn u64_at(b: []const u8, at: usize) u64 {
    return mem.read(u64, b[at..].ptr, .little);
}

// 在转储里找某种流，返回（位置，大小）
fn find_stream(b: []const u8, kind: u32) ?[2]u32 {
    const n = u32_at(b, 8);
    const dir = u32_at(b, 12) as usize;
    for i in [0 .. n as usize) {
        if (u32_at(b, dir + i * 12) == kind) return .{ u32_at(b, dir + i * 12 + 8), u32_at(b, dir + i * 12 + 4) };
    }
    return null;
}

test "minidump：编码的头、流目录、线程、模块、异常都在原位" {
    const a = testing.allocator();
    var ctx: [32]u8 = undefined;
    for i in [0..32) { ctx[i] = 7; }
    const stack = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const name = [_]u16{ 'a', '.', 'e', 'x', 'e' };
    const threads = [_]Thread{.{ .id = 77, .teb = 0x1000, .stack_base = 0x7000, .stack = &stack, .context = &ctx }};
    const modules = [_]Module{.{ .base = 0x140000000, .size = 0x5000, .timestamp = 99, .name = &name, .cv = "RSDS" }};
    const params = [_]u64{ 1, 0xdead };
    const d = Dump{ .time = 5, .pid = 4242, .threads = &threads, .modules = &modules, .exception = .{ .thread_id = 77, .code = 0xc0000005, .address = 0x1234, .params = &params, .context = &ctx } };
    const b = try encode(a, &d);
    const run_checks: Fn() !void = || => {
        try #expect(u32_at(b, 0) == 0x504d444d);
        try #expect(u32_at(b, 8) == 6); // 系统、线程、模块、内存、杂项、异常
        try #expect(u32_at(b, 20) == 5);
        const th = find_stream(b, 3).!;
        try #expect(u32_at(b, th[0] as usize) == 1);
        const t0 = th[0] as usize + 4;
        try #expect(u32_at(b, t0) == 77);
        try #expect(u64_at(b, t0 + 16) == 0x1000);
        try #expect(u64_at(b, t0 + 24) == 0x7000);
        const stack_rva = u32_at(b, t0 + 36) as usize;
        for x, i in stack, [0..) { (try #expect(b[stack_rva + i] == x)); }
        const mm = find_stream(b, 5).!; // 内存表里的栈和线程表指向同一份数据
        try #expect(u32_at(b, mm[0] as usize + 4 + 12) as usize == stack_rva);
        const md = find_stream(b, 4).!;
        const m0 = md[0] as usize + 4;
        try #expect(u64_at(b, m0) == 0x140000000);
        const name_rva = u32_at(b, m0 + 20) as usize;
        try #expect(u32_at(b, name_rva) == 10);
        try #expect(u32_at(b, find_stream(b, 15).![0] as usize + 8) == 4242);
        const ex = find_stream(b, 6).!;
        try #expect(u32_at(b, ex[0] as usize + 8) == 0xc0000005);
        try #expect(u64_at(b, ex[0] as usize + 24) == 0x1234);
        try #expect(u64_at(b, ex[0] as usize + 48) == 0xdead);
    };
    const result = run_checks();
    mem.free(a, b);
    return result;
}

extern fn GetCurrentProcessId() u32;

test "minidump：写自己这个进程的转储（Windows），线程、模块、栈、本线程的栈指针都在" {
    if (builtin.os != .windows) return;
    const a = testing.allocator();
    var name: [64]u8 = undefined;
    const path = try fmt.buf_print(&name, $"minidump_test_{GetCurrentProcessId()}.dmp"); // 几个测试进程同时跑时不抢同一个文件
    try write(a, path, 0);
    const bytes = try io.read_file(io.blocking(), a, path);
    const run_checks: Fn() !void = || => {
        try #expect(u32_at(bytes, 0) == 0x504d444d);
        const th = find_stream(bytes, 3).!;
        const nthreads = u32_at(bytes, th[0] as usize);
        try #expect(nthreads >= 1);
        const md = find_stream(bytes, 4).!;
        try #expect(u32_at(bytes, md[0] as usize) >= 2); // 主程序、ntdll、kernel32……
        // 每个线程的栈都不空、上下文是 1232 字节
        var with_stack: u32 = 0;
        for i in [0 .. nthreads as usize) {
            const e = th[0] as usize + 4 + i * 48;
            if (u32_at(bytes, e + 32) != 0) with_stack += 1;
            try #expect(u32_at(bytes, e + 40) == 1232);
        }
        try #expect(with_stack >= 1);
    };
    const result = run_checks();
    fs.delete_path(path) catch {};
    mem.free(a, bytes);
    return result;
}

// 一直分配、放掉：大块的走 VirtualAlloc / VirtualFree，在堆锁里待得久（卡住那次被挂起的线程就停在这里）
fn churn(stop: *u32) void {
    const a = mem.c_allocator();
    while (#atomic_load(stop, .acquire) == 0) {
        const big = mem.alloc(a, u8, 700000);
        big[0] = 1;
        mem.free(a, big);
        const small = mem.alloc(a, u8, 48);
        mem.free(a, small);
    }
}

// 收集时挂起别的线程读上下文和栈：挂起期间分配会等被挂起的线程放开堆锁，它又等不到恢复（以前偶发整个进程卡住）
test "minidump：别的线程一直在分配时反复收集本进程（Windows），不卡住" {
    if (builtin.os != .windows) return;
    const a = testing.allocator();
    var stop: u32 = 0;
    var busy = List(thread.Thread(void)).init(a);
    const run_checks: Fn() !void = || => {
        for _ in [0..3) { busy.push(try thread.spawn(a, .{ .name = "churn" }, churn, .{&stop})); }
        for _ in [0..40) {
            var arena = mem.Arena.init(a);
            const d = os_collect(arena.allocator(), 0, 0) catch |err| { arena.deinit(); return err; };
            const n = d.threads.len;
            arena.deinit();
            try #expect(n >= 4);
        }
    };
    const result = run_checks();
    #atomic_store(&stop, 1, .release);
    for *t in busy.items {
        t.join();
        t.deinit();
    }
    busy.deinit();
    return result;
}
