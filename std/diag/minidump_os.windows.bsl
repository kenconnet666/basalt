// minidump 的系统部分：Windows（x64）。收集线程、模块、栈，写文件，装崩溃时的处理
// 全部是 kernel32 / ntdll 的调用；读别的线程的内存用 ReadProcessMemory（读不到返回失败、不会引发新的异常）

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};

extern fn GetCurrentProcess() isize;
extern fn GetCurrentProcessId() u32;
extern fn GetCurrentThreadId() u32;
extern fn CreateToolhelp32Snapshot(flags: u32, pid: u32) isize;
extern fn Thread32First(snap: isize, e: [*]u8) i32;
extern fn Thread32Next(snap: isize, e: [*]u8) i32;
extern fn Module32FirstW(snap: isize, e: [*]u8) i32;
extern fn Module32NextW(snap: isize, e: [*]u8) i32;
extern fn OpenThread(access: u32, inherit: i32, tid: u32) isize;
extern fn SuspendThread(h: isize) u32;
extern fn ResumeThread(h: isize) u32;
extern fn GetThreadContext(h: isize, ctx: [*]u8) i32;
extern fn RtlCaptureContext(ctx: [*]u8) void;
extern fn ReadProcessMemory(proc: isize, addr: *const u8, buf: [*]u8, n: usize, got: *usize) i32;
extern fn GetModuleHandleW(name: [*]const u16) ?*anyopaque;
extern fn GetProcAddress(m: *anyopaque, name: [*:0]const u8) ?*anyopaque;

// ntdll 的两个函数：mingw 默认不链 ntdll，按名字取
const ntdll_name = [_]u16{ 'n', 't', 'd', 'l', 'l', 0 };
const QueryThread = *fn (isize, u32, [*]u8, u32, ?*u32) i32;
const GetVersion = *fn ([*]u8) i32;

fn ntdll_fn(name: [*:0]const u8) ?*anyopaque {
    const m = GetModuleHandleW(&ntdll_name) ?? return null;
    return GetProcAddress(m, name);
}

fn thread_teb(h: isize) u64 {
    const p = ntdll_fn("NtQueryInformationThread") ?? return 0;
    const f: QueryThread = #bit_cast(QueryThread, p);
    var info: [48]u8 = undefined;
    if (f(h, 0, &info, 48, null) != 0) return 0;
    return rd64(&info, 8); // ThreadBasicInformation.TebBaseAddress
}
extern fn GetSystemInfo(si: [*]u8) void;
extern fn GetSystemTimeAsFileTime(ft: *u64) void;
extern fn CloseHandle(h: isize) i32;
extern fn CreateFileW(name: [*]const u16, access: u32, share: u32, sa: ?*anyopaque, disp: u32, flags: u32, tmpl: ?*anyopaque) isize;
extern fn WriteFile(h: isize, buf: [*]const u8, n: u32, written: *u32, ov: ?*anyopaque) i32;
extern fn MultiByteToWideChar(cp: u32, flags: u32, src: [*]const u8, n: i32, dst: [*]u16, cap: i32) i32;
extern fn CreateThread(attr: ?*anyopaque, stack: usize, start: *fn (?*anyopaque) u32, param: ?*anyopaque, flags: u32, id: ?*u32) isize;
extern fn WaitForSingleObject(h: isize, ms: u32) u32;
extern fn SetUnhandledExceptionFilter(f: *fn (usize) i32) ?*fn (usize) i32;

const context_size: usize = 1232; // x64 的 CONTEXT
const max_stack: usize = 1 << 20; // 每个线程的栈最多写 1 MB（从栈指针往上）

// 读进程里 addr 起的 n 字节，读到多少给多少（读不到是空）
fn read_mem(a: mem.Allocator, addr: u64, n: usize) ?[]u8 {
    const buf = mem.alloc(a, u8, n);
    const got = read_into(addr, buf);
    if (got == 0) return null;
    return buf[0..got];
}

// 读进程里 addr 起的内存进 buf，返回读到的字节数；不分配：别的线程挂起着时也能调
fn read_into(addr: u64, buf: []u8) usize {
    var got: usize = 0;
    _ = ReadProcessMemory(GetCurrentProcess(), #ptr_from_int(*const u8, addr as usize), buf.ptr, buf.len, &got);
    return got;
}

fn rd32(b: []const u8, at: usize) u32 {
    if (at + 4 > b.len) return 0;
    return mem.read(u32, b[at..].ptr, .little);
}

fn rd64(b: []const u8, at: usize) u64 {
    if (at + 8 > b.len) return 0;
    return mem.read(u64, b[at..].ptr, .little);
}

// 内存里的映像：头里的时间戳、校验和，调试目录里的 CodeView 记录
fn image_info(a: mem.Allocator, m: *Module) void {
    const head = read_mem(a, m.base, 0x1000) ?? return;
    const nt = rd32(head, 0x3c) as usize;
    if (nt + 24 + 128 > head.len or rd32(head, nt) != 0x4550) return;
    m.timestamp = rd32(head, nt + 8);
    const opt = nt + 24;
    m.checksum = rd32(head, opt + 64);
    const dbg_rva = rd32(head, opt + 112 + 6 * 8);
    const dbg_size = rd32(head, opt + 112 + 6 * 8 + 4);
    if (dbg_rva == 0 or dbg_size < 28 or dbg_size > 28 * 32) return;
    const dir = read_mem(a, m.base + dbg_rva, dbg_size) ?? return;
    var at: usize = 0;
    while (at + 28 <= dir.len) : (at += 28) {
        if (rd32(dir, at + 12) != 2) continue; // IMAGE_DEBUG_TYPE_CODEVIEW
        const size = rd32(dir, at + 16) as usize;
        const rva = rd32(dir, at + 20) as u64;
        if (size == 0 or size > 4096) continue;
        if (read_mem(a, m.base + rva, size)) |cv| m.cv = cv;
        return;
    }
}

fn collect_modules(a: mem.Allocator) ![]Module {
    var mods = List(Module).init(a);
    const snap = CreateToolhelp32Snapshot(0x8 | 0x10, GetCurrentProcessId()); // TH32CS_SNAPMODULE | SNAPMODULE32
    if (snap == -1) return error.system_error;
    const e = mem.alloc(a, u8, 0x438); // MODULEENTRY32W
    var ok = (rd_set32(e, 0x438) and Module32FirstW(snap, e.ptr) != 0);
    while (ok) : (ok = (rd_set32(e, 0x438) and Module32NextW(snap, e.ptr) != 0)) {
        var m = Module{ .base = rd64(e, 24), .size = rd32(e, 32), .name = &.{} };
        // 路径是 e[560..] 的 UTF-16（到 0 为止）
        const path = e[560..1080];
        var n: usize = 0;
        while (n + 1 < path.len and (path[n] != 0 or path[n + 1] != 0)) n += 2;
        const name = mem.alloc(a, u16, n / 2);
        for k in [0 .. n / 2) { name[k] = (path[2 * k] as u16) | ((path[2 * k + 1] as u16) << 8); }
        m.name = name;
        image_info(a, &m);
        mods.push(m);
    }
    const outcome: ![]Module = mods.to_owned_slice();
    _ = CloseHandle(snap);
    return outcome;
}

fn rd_set32(b: []u8, v: u32) bool {
    b[0] = #trunc(u8, v);
    b[1] = #trunc(u8, v >> 8);
    b[2] = #trunc(u8, v >> 16);
    b[3] = #trunc(u8, v >> 24);
    return true;
}

// 栈顶（TEB 里 NT_TIB.StackBase）；没有 TEB、读不到是 0
fn stack_top(teb: u64) u64 {
    if (teb == 0) return 0;
    var b: [8]u8 = undefined;
    return if (read_into(teb + 8, &b) == 8) rd64(&b, 0) else 0;
}

// 从栈指针读到栈顶（最多 scratch.len）进 scratch，返回读到的字节数。不分配：读别的线程时它正挂起着，
// 可能停在拿着堆锁的地方（malloc / free 里），这时分配会一直等它、它又等不到 ResumeThread
fn read_stack(ctx: []const u8, top: u64, scratch: []u8) usize {
    const sp = rd64(ctx, 0x98) & ~(15 as u64); // CONTEXT.Rsp
    if (sp == 0 or top <= sp) return 0;
    return read_into(sp, scratch[0..#min((top - sp) as usize, scratch.len)]);
}

// 一个线程：上下文、从栈指针到栈顶的内容（read_stack 读进 scratch 的 got 个字节，这里拷出去）
fn add_thread(a: mem.Allocator, t: *Thread, ctx: []const u8, scratch: []const u8, got: usize) void {
    t.context = ctx;
    if (got == 0) return;
    t.stack_base = rd64(ctx, 0x98) & ~(15 as u64);
    t.stack = mem.dupe(a, u8, scratch[0..got]);
}

fn aligned_context(a: mem.Allocator) ![]u8 {
    const raw = mem.alloc(a, u8, context_size + 16);
    const off = (16 - (#int_from_ptr(raw.ptr) & 15)) & 15;
    return raw[off .. off + context_size];
}

// fault_tid：出事的线程（它的上下文用异常带的）；跳过 skip_tid（正在写转储的这个线程）
pub fn os_collect(a: mem.Allocator, ex: usize, skip_tid: u32) !Dump {
    var d = Dump{ .pid = GetCurrentProcessId() };
    var ft: u64 = 0;
    GetSystemTimeAsFileTime(&ft);
    d.time = #trunc(u32, ft / 10000000 - 11644473600);
    const si = mem.alloc(a, u8, 64);
    GetSystemInfo(si.ptr);
    d.system.arch = #trunc(u16, rd32(si, 0)); // wProcessorArchitecture
    d.system.cpus = #trunc(u8, rd32(si, 32)); // dwNumberOfProcessors
    const vi = mem.alloc(a, u8, 276);
    _ = rd_set32(vi, 276);
    const gv = ntdll_fn("RtlGetVersion");
    if (gv != null and (#bit_cast(GetVersion, gv))(vi.ptr) == 0) {
        d.system.major = rd32(vi, 4);
        d.system.minor = rd32(vi, 8);
        d.system.build = rd32(vi, 12);
    }
    d.modules = try collect_modules(a);
    // 异常：EXCEPTION_POINTERS { EXCEPTION_RECORD *, CONTEXT * }
    var fault_tid: u32 = 0;
    var fault_ctx: []const u8 = "";
    if (ex != 0) {
        const ptrs = read_mem(a, ex as u64, 16) ?? return error.system_error;
        const rec = read_mem(a, rd64(ptrs, 0), 152) ?? return error.system_error;
        const ctx = read_mem(a, rd64(ptrs, 8), context_size) ?? return error.system_error;
        fault_tid = GetCurrentThreadId(); // 出事的线程在这个过滤函数里；从别的线程写时由 os_install 的 fault_thread 给
        if (fault_thread != 0) fault_tid = fault_thread;
        fault_ctx = ctx;
        const np = #min(rd32(rec, 24), 15) as usize;
        const params = mem.alloc(a, u64, np);
        for k in [0..np) { params[k] = rd64(rec, 32 + 8 * k); }
        d.exception = .{ .thread_id = fault_tid, .code = rd32(rec, 0), .flags = rd32(rec, 4), .record = rd64(rec, 8), .address = rd64(rec, 16), .params, .context = ctx };
    }
    // 线程
    const snap = CreateToolhelp32Snapshot(0x4, 0); // TH32CS_SNAPTHREAD
    if (snap == -1) return error.system_error;
    const run_os_collect: Fn() !Dump = || => {
        const e = mem.alloc(a, u8, 28); // THREADENTRY32
        var threads = List(Thread).init(a);
        var regions = List(Region).init(a);
        const scratch = mem.alloc(a, u8, max_stack); // 读栈用：挂起别的线程以前就分配好（见 read_stack）
        const pid = GetCurrentProcessId();
        const me = GetCurrentThreadId();
        var ok = (rd_set32(e, 28) and Thread32First(snap, e.ptr) != 0);
        while (ok) : (ok = (rd_set32(e, 28) and Thread32Next(snap, e.ptr) != 0)) {
            if (rd32(e, 12) != pid) continue;
            const tid = rd32(e, 8);
            if (tid == skip_tid) continue;
            var t = Thread{ .id = tid };
            const h = OpenThread(0x1fffff, 0, tid);
            if (h == 0) continue;
            t.teb = thread_teb(h);
            const top = stack_top(t.teb);
            if (tid == fault_tid and fault_ctx.len != 0) {
                add_thread(a, &t, fault_ctx, scratch, read_stack(fault_ctx, top, scratch));
            } else if (tid == me) {
                const ctx = aligned_context(a) catch |err| { _ = CloseHandle(h); return err; };
                RtlCaptureContext(ctx.ptr);
                add_thread(a, &t, ctx, scratch, read_stack(ctx, top, scratch));
            } else {
                const ctx = aligned_context(a) catch |err| { _ = CloseHandle(h); return err; };
                // 挂起到恢复之间只调系统函数、不分配（见 read_stack）
                if (SuspendThread(h) != 0xffffffff) {
                    _ = rd_set32(ctx[0x30..], 0x10001f); // ContextFlags = CONTEXT_ALL（AMD64）
                    const have = GetThreadContext(h, ctx.ptr) != 0;
                    const got = if (have) read_stack(ctx, top, scratch) else 0;
                    _ = ResumeThread(h);
                    if (have) add_thread(a, &t, ctx, scratch, got);
                }
            }
            if (t.context.len == 0) { _ = CloseHandle(h); continue; }; // 取不到上下文的（刚退出的、没权限的）不记：调试器要每个线程都有
            if (t.teb != 0) {
                if (read_mem(a, t.teb, 0x2000)) |b| regions.push(.{ .base = t.teb, .data = b });
            }
            threads.push(t);
            _ = CloseHandle(h);
        }
        d.threads = threads.to_owned_slice();
        d.regions = regions.to_owned_slice();
        return d;
    };
    const outcome = run_os_collect();
    _ = CloseHandle(snap);
    return outcome;
}

pub fn os_write_file(path: []const u8, bytes: []const u8) !void {
    var w: [1024]u16 = undefined; // 路径不长；崩溃的路径上也不分配
    const n = MultiByteToWideChar(65001, 0, path.ptr, path.len as i32, &w, 1023);
    if (n <= 0) return error.system_error;
    w[n as usize] = 0;
    const h = CreateFileW(&w, 0x40000000, 0, null, 2, 0x80, null); // GENERIC_WRITE、CREATE_ALWAYS
    if (h == -1) return error.system_error;
    var at: usize = 0;
    while (at < bytes.len) {
        var wrote: u32 = 0;
        const chunk = #min(bytes.len - at, 1 << 20) as u32;
        if (WriteFile(h, bytes[at..].ptr, chunk, &wrote, null) == 0 or wrote == 0) { _ = CloseHandle(h); return error.system_error; };
        at += wrote as usize;
    }
    _ = CloseHandle(h);
}

// ---------------------------------------------------------------- 崩溃时写

var install_alloc: ?mem.Allocator = null;
var install_dir: []const u8 = "";
var previous: ?*fn (usize) i32 = null;
var fault_thread: u32 = 0;
var fault_ex: usize = 0;

fn write_in_thread(arg: ?*anyopaque) u32 {
    _ = arg;
    const a = install_alloc ?? return 1;
    var arena = mem.Arena.init(a);
    const aa = arena.allocator();
    const d = os_collect(aa, fault_ex, GetCurrentThreadId()) catch { arena.deinit(); return 1; };
    const bytes = encode(aa, &d) catch { arena.deinit(); return 1; };
    var ft: u64 = 0;
    GetSystemTimeAsFileTime(&ft);
    const name = fmt.alloc_print(aa, $"{install_dir}/basalt-{GetCurrentProcessId()}-{ft / 10000000 - 11644473600}.dmp");
    os_write_file(name, bytes) catch { arena.deinit(); return 1; };
    arena.deinit();
    return 0;
}

// 过滤函数：出事的线程可能没有栈可用了（栈溢出）：在新线程里写，这个线程等着
fn on_crash(ex: usize) i32 {
    fault_thread = GetCurrentThreadId();
    fault_ex = ex;
    const t = CreateThread(null, 1 << 20, write_in_thread, null, 0, null);
    if (t != 0) {
        _ = WaitForSingleObject(t, 20000);
        _ = CloseHandle(t);
    }
    if (previous) |p| return p(ex);
    return 0; // EXCEPTION_CONTINUE_SEARCH
}

pub fn os_install(a: mem.Allocator, dir: []const u8) !void {
    install_alloc = a;
    install_dir = mem.dupe(a, u8, dir);
    previous = SetUnhandledExceptionFilter(on_crash);
}
