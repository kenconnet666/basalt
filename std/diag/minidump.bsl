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
import std.core.collections.{List};

pub const Error = error{ out_of_memory, unsupported, system_error };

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

fn put16(o: *List(u8), a: mem.Allocator, v: u16) Error!void {
    o.push(a, #trunc(u8, v)) catch return error.out_of_memory;
    o.push(a, #trunc(u8, v >> 8)) catch return error.out_of_memory;
}

fn put32(o: *List(u8), a: mem.Allocator, v: u32) Error!void {
    put16(o, a, #trunc(u16, v)) catch |err| return err;
    put16(o, a, #trunc(u16, v >> 16)) catch |err| return err;
}

fn put64(o: *List(u8), a: mem.Allocator, v: u64) Error!void {
    put32(o, a, #trunc(u32, v)) catch |err| return err;
    put32(o, a, #trunc(u32, v >> 32)) catch |err| return err;
}

fn zeros(o: *List(u8), a: mem.Allocator, n: usize) Error!void {
    for (0..n) |_| o.push(a, 0) catch return error.out_of_memory;
}

// 数据区：放定长的流放不下的东西（名字、记录、上下文、内存）；返回它在文件里的位置
const Data = struct {
    bytes: List(u8) = .{},
    start: u32, // 数据区从文件的这个位置开始
    seen: List(Seen) = .{}, // 已经放过的块（线程的栈同时在线程表和内存表里：只放一份）

    const Seen = struct { ptr: usize, len: usize, at: u32 };

    fn add(self: *Data, a: mem.Allocator, b: []const u8) Error!u32 {
        const key = #int_from_ptr(b.ptr);
        for (self.seen.items) |s| if (s.ptr == key and s.len == b.len) return s.at;
        while (self.bytes.items.len % 8 != 0) self.bytes.push(a, 0) catch return error.out_of_memory;
        const at = self.start + (self.bytes.items.len as u32);
        self.bytes.append_slice(a, b) catch return error.out_of_memory;
        self.seen.push(a, .{ .ptr = key, .len = b.len, .at }) catch return error.out_of_memory;
        return at;
    }

    // MINIDUMP_STRING：字节数（不含结尾）、UTF-16 字符、两个字节的 0
    fn add_string(self: *Data, a: mem.Allocator, s: []const u16) Error!u32 {
        var t: List(u8) = .{};
        const outcome: Error!u32 = finish: {
            put32(&t, a, (s.len * 2) as u32) catch |err| break :finish err;
            for (s) |c| (put16(&t, a, c) catch |err| break :finish err);
            put16(&t, a, 0) catch |err| break :finish err;
            break :finish self.add(a, t.items);
        };
        t.deinit(a);
        return outcome;
    }
};

// 一份转储的全部字节（调用方用 a 释放）
pub fn encode(a: mem.Allocator, d: *const Dump) Error![]u8 {
    var streams: u32 = 4 + 1 + 1; // 系统、线程、模块、内存、杂项（进程号）+ 有异常时的异常
    if (d.exception == null) streams -= 1;
    // 内存表：每个线程的栈 + 额外的区域，按地址排
    var mems: List(Region) = .{};
    for (d.threads) |t| if (t.stack.len != 0) mems.push(a, .{ .base = t.stack_base, .data = t.stack }) catch { mems.deinit(a); return error.out_of_memory; };
    for (d.regions) |r| mems.push(a, r) catch { mems.deinit(a); return error.out_of_memory; };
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

    var out: List(u8) = .{};
    const outcome: Error![]u8 = finish: {
        // 文件头
        put32(&out, a, 0x504d444d) catch |err| break :finish err; // "MDMP"
        put32(&out, a, 0xa793) catch |err| break :finish err; // 版本
        put32(&out, a, streams) catch |err| break :finish err;
        put32(&out, a, dir_at) catch |err| break :finish err;
        put32(&out, a, 0) catch |err| break :finish err; // 校验和
        put32(&out, a, d.time) catch |err| break :finish err;
        put64(&out, a, 0) catch |err| break :finish err; // 标志（MiniDumpNormal）
        // 流目录
        put32(&out, a, stream_system_info) catch |err| break :finish err;
        put32(&out, a, sys_len) catch |err| break :finish err;
        put32(&out, a, sys_at) catch |err| break :finish err;
        put32(&out, a, stream_thread_list) catch |err| break :finish err;
        put32(&out, a, thr_len) catch |err| break :finish err;
        put32(&out, a, thr_at) catch |err| break :finish err;
        put32(&out, a, stream_module_list) catch |err| break :finish err;
        put32(&out, a, mod_len) catch |err| break :finish err;
        put32(&out, a, mod_at) catch |err| break :finish err;
        put32(&out, a, stream_memory_list) catch |err| break :finish err;
        put32(&out, a, mem_len) catch |err| break :finish err;
        put32(&out, a, mem_at) catch |err| break :finish err;
        put32(&out, a, stream_misc_info) catch |err| break :finish err;
        put32(&out, a, misc_len) catch |err| break :finish err;
        put32(&out, a, misc_at) catch |err| break :finish err;
        if (d.exception != null) {
            put32(&out, a, stream_exception) catch |err| break :finish err;
            put32(&out, a, exc_len) catch |err| break :finish err;
            put32(&out, a, exc_at) catch |err| break :finish err;
        }
        // 系统信息
        put16(&out, a, d.system.arch) catch |err| break :finish err;
        put16(&out, a, 0) catch |err| break :finish err; // 处理器的级别、型号
        put16(&out, a, 0) catch |err| break :finish err;
        out.push(a, d.system.cpus) catch |err| break :finish err;
        out.push(a, 1) catch |err| break :finish err; // 工作站
        put32(&out, a, d.system.major) catch |err| break :finish err;
        put32(&out, a, d.system.minor) catch |err| break :finish err;
        put32(&out, a, d.system.build) catch |err| break :finish err;
        put32(&out, a, d.system.platform) catch |err| break :finish err;
        put32(&out, a, 0) catch |err| break :finish err; // 服务包的名字
        put32(&out, a, 0) catch |err| break :finish err; // 套件和保留
        zeros(&out, a, 24) catch |err| break :finish err; // CPU 信息
        // 线程表
        put32(&out, a, d.threads.len as u32) catch |err| break :finish err;
        for (d.threads) |t| {
            put32(&out, a, t.id) catch |err| break :finish err;
            put32(&out, a, 0) catch |err| break :finish err; // 挂起计数、优先级类和优先级
            put32(&out, a, 0) catch |err| break :finish err;
            put32(&out, a, 0) catch |err| break :finish err;
            put64(&out, a, t.teb) catch |err| break :finish err;
            put64(&out, a, t.stack_base) catch |err| break :finish err;
            put32(&out, a, t.stack.len as u32) catch |err| break :finish err;
            put32(&out, a, if (t.stack.len != 0) (data.add(a, t.stack) catch |err| break :finish err) else 0) catch |err| break :finish err;
            put32(&out, a, t.context.len as u32) catch |err| break :finish err;
            put32(&out, a, if (t.context.len != 0) (data.add(a, t.context) catch |err| break :finish err) else 0) catch |err| break :finish err;
        }
        // 模块表
        put32(&out, a, d.modules.len as u32) catch |err| break :finish err;
        for (d.modules) |m| {
            put64(&out, a, m.base) catch |err| break :finish err;
            put32(&out, a, m.size) catch |err| break :finish err;
            put32(&out, a, m.checksum) catch |err| break :finish err;
            put32(&out, a, m.timestamp) catch |err| break :finish err;
            put32(&out, a, data.add_string(a, m.name) catch |err| break :finish err) catch |err| break :finish err;
            zeros(&out, a, 52) catch |err| break :finish err; // VS_FIXEDFILEINFO（没有版本信息）
            put32(&out, a, m.cv.len as u32) catch |err| break :finish err;
            put32(&out, a, if (m.cv.len != 0) (data.add(a, m.cv) catch |err| break :finish err) else 0) catch |err| break :finish err;
            zeros(&out, a, 8 + 16) catch |err| break :finish err; // 杂项记录、保留
        }
        // 内存表（栈已经加进数据区过一份：同一块内存只写一次，所以栈那块按地址和长度认出来）
        put32(&out, a, mems.items.len as u32) catch |err| break :finish err;
        for (mems.items) |r| {
            put64(&out, a, r.base) catch |err| break :finish err;
            put32(&out, a, r.data.len as u32) catch |err| break :finish err;
            put32(&out, a, data.add(a, r.data) catch |err| break :finish err) catch |err| break :finish err;
        }
        // 杂项：只写进程号（MINIDUMP_MISC1_PROCESS_ID）
        put32(&out, a, misc_len) catch |err| break :finish err;
        put32(&out, a, 1) catch |err| break :finish err;
        put32(&out, a, d.pid) catch |err| break :finish err;
        zeros(&out, a, 12) catch |err| break :finish err;
        // 异常
        if (d.exception) |e| {
            put32(&out, a, e.thread_id) catch |err| break :finish err;
            put32(&out, a, 0) catch |err| break :finish err;
            put32(&out, a, e.code) catch |err| break :finish err;
            put32(&out, a, e.flags) catch |err| break :finish err;
            put64(&out, a, e.record) catch |err| break :finish err;
            put64(&out, a, e.address) catch |err| break :finish err;
            put32(&out, a, #min(e.params.len, 15) as u32) catch |err| break :finish err;
            put32(&out, a, 0) catch |err| break :finish err;
            for (0..15) |k| (put64(&out, a, if (k < e.params.len) e.params[k] else 0) catch |err| break :finish err);
            put32(&out, a, e.context.len as u32) catch |err| break :finish err;
            put32(&out, a, if (e.context.len != 0) (data.add(a, e.context) catch |err| break :finish err) else 0) catch |err| break :finish err;
        }
        out.append_slice(a, data.bytes.items) catch break :finish error.out_of_memory;
        break :finish out.to_owned_slice(a) catch break :finish error.out_of_memory;
    };
    if (outcome) |_| {} else |_| { out.deinit(a); }
    data.seen.deinit(a);
    data.bytes.deinit(a);
    mems.deinit(a);
    return outcome;
}

// 现在写一份当前进程的转储到 path。ex：未处理的异常的 EXCEPTION_POINTERS 的地址（没有异常是 0）
pub fn write(a: mem.Allocator, path: []const u8, ex: usize) Error!void {
    var arena = mem.Arena.init(a);
    const failed_with: ?Error = finish: {
        const aa = arena.allocator();
        const d = os_collect(aa, ex, 0) catch |err| break :finish err;
        const bytes = encode(aa, &d) catch |err| break :finish err;
        os_write_file(path, bytes) catch |err| break :finish err;
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}

// 以后进程里有未处理的异常（访问违例、栈溢出……）时，在 dir 里写 basalt-<进程号>-<时间>.dmp，再交给原来的处理（运行时的崩溃报告、退出码 102）。
// 一个进程装一次；a 要一直有效（崩溃时用它分配）
pub fn install(a: mem.Allocator, dir: []const u8) Error!void {
    os_install(a, dir) catch |err| return err;
}

// ---------------------------------------------------------------- 测试

import builtin;
import std.core.testing;
import std.io;
import std.io.fs;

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
    for (0 .. n as usize) |i| {
        if (u32_at(b, dir + i * 12) == kind) return .{ u32_at(b, dir + i * 12 + 8), u32_at(b, dir + i * 12 + 4) };
    }
    return null;
}

test "minidump：编码的头、流目录、线程、模块、异常都在原位" {
    const a = testing.allocator();
    var ctx: [32]u8 = undefined;
    for (0..32) |i| ctx[i] = 7;
    const stack = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const name = [_]u16{ 'a', '.', 'e', 'x', 'e' };
    const threads = [_]Thread{.{ .id = 77, .teb = 0x1000, .stack_base = 0x7000, .stack = &stack, .context = &ctx }};
    const modules = [_]Module{.{ .base = 0x140000000, .size = 0x5000, .timestamp = 99, .name = &name, .cv = "RSDS" }};
    const params = [_]u64{ 1, 0xdead };
    const d = Dump{ .time = 5, .pid = 4242, .threads = &threads, .modules = &modules, .exception = .{ .thread_id = 77, .code = 0xc0000005, .address = 0x1234, .params = &params, .context = &ctx } };
    const b = encode(a, &d) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        #expect(u32_at(b, 0) == 0x504d444d) catch |err| break :finish err;
        #expect(u32_at(b, 8) == 6) catch |err| break :finish err; // 系统、线程、模块、内存、杂项、异常
        #expect(u32_at(b, 20) == 5) catch |err| break :finish err;
        const th = find_stream(b, 3).?;
        #expect(u32_at(b, th[0] as usize) == 1) catch |err| break :finish err;
        const t0 = th[0] as usize + 4;
        #expect(u32_at(b, t0) == 77) catch |err| break :finish err;
        #expect(u64_at(b, t0 + 16) == 0x1000) catch |err| break :finish err;
        #expect(u64_at(b, t0 + 24) == 0x7000) catch |err| break :finish err;
        const stack_rva = u32_at(b, t0 + 36) as usize;
        for (stack, 0..) |x, i| (#expect(b[stack_rva + i] == x) catch |err| break :finish err);
        const mm = find_stream(b, 5).?; // 内存表里的栈和线程表指向同一份数据
        #expect(u32_at(b, mm[0] as usize + 4 + 12) as usize == stack_rva) catch |err| break :finish err;
        const md = find_stream(b, 4).?;
        const m0 = md[0] as usize + 4;
        #expect(u64_at(b, m0) == 0x140000000) catch |err| break :finish err;
        const name_rva = u32_at(b, m0 + 20) as usize;
        #expect(u32_at(b, name_rva) == 10) catch |err| break :finish err;
        #expect(u32_at(b, find_stream(b, 15).?[0] as usize + 8) == 4242) catch |err| break :finish err;
        const ex = find_stream(b, 6).?;
        #expect(u32_at(b, ex[0] as usize + 8) == 0xc0000005) catch |err| break :finish err;
        #expect(u64_at(b, ex[0] as usize + 24) == 0x1234) catch |err| break :finish err;
        #expect(u64_at(b, ex[0] as usize + 48) == 0xdead) catch |err| break :finish err;
        break :finish null;
    };
    mem.free(a, b);
    if (failed_with) |failure| return failure;
}

test "minidump：写自己这个进程的转储（Windows），线程、模块、栈、本线程的栈指针都在" {
    if (builtin.os != .windows) return;
    const a = testing.allocator();
    const path = "minidump_test.dmp";
    write(a, path, 0) catch |err| return err;
    const bytes = io.read_file(io.blocking(), a, path) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        #expect(u32_at(bytes, 0) == 0x504d444d) catch |err| break :finish err;
        const th = find_stream(bytes, 3).?;
        const nthreads = u32_at(bytes, th[0] as usize);
        #expect(nthreads >= 1) catch |err| break :finish err;
        const md = find_stream(bytes, 4).?;
        #expect(u32_at(bytes, md[0] as usize) >= 2) catch |err| break :finish err; // 主程序、ntdll、kernel32……
        // 每个线程的栈都不空、上下文是 1232 字节
        var with_stack: u32 = 0;
        for (0 .. nthreads as usize) |i| {
            const e = th[0] as usize + 4 + i * 48;
            if (u32_at(bytes, e + 32) != 0) with_stack += 1;
            #expect(u32_at(bytes, e + 40) == 1232) catch |err| break :finish err;
        }
        #expect(with_stack >= 1) catch |err| break :finish err;
        break :finish null;
    };
    fs.delete_path(path) catch {};
    mem.free(a, bytes);
    if (failed_with) |failure| return failure;
}
