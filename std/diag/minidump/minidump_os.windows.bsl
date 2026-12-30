// minidump 的系统部分：Windows（x64）。收集线程、模块、栈，写文件，装崩溃时的处理
// 全部是 kernel32 / ntdll 的调用；读别的线程的内存用 ReadProcessMemory（读不到返回失败、不会引发新的异常）

import std.core.co;
import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import std.sys.win32;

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
extern fn OpenProcess(access: u32, inherit: i32, pid: u32) isize;
extern fn VirtualQueryEx(proc: isize, addr: usize, info: [*]u8, n: usize) usize;
extern fn GetThreadDescription(h: isize, out: *?[*:0]u16) i32;
extern fn LocalFree(p: ?*anyopaque) ?*anyopaque;
extern fn GetLastError() u32;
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
extern fn CreateFileW(
    name: [*]const u16, access: u32, share: u32, sa: ?*anyopaque, disp: u32, flags: u32, tmpl: ?*anyopaque
) isize;
extern fn WriteFile(h: isize, buf: [*]const u8, n: u32, written: *u32, ov: ?*anyopaque) i32;
extern fn CreateThread(
    attr: ?*anyopaque, stack: usize, start: *fn (?*anyopaque) u32, param: ?*anyopaque, flags: u32, id: ?*u32
) isize;
extern fn WaitForSingleObject(h: isize, ms: u32) u32;
extern fn SetUnhandledExceptionFilter(f: *fn (usize) i32) ?*fn (usize) i32;

const context_size: usize = 1232; // x64 的 CONTEXT
const max_stack: usize = 1 << 20; // 每个线程的栈最多写 1 MB（从栈指针往上）
const fiber_top: usize = 12 << 10; // 停着的协程一个抄栈顶的多少：展开看得到最里面十几层
const fiber_most: usize = 64 << 20; // 协程一共最多写多少

// 收集的是哪个进程：自己，或者从外面打开的
const Who = struct { process: isize, pid: u32 };

fn myself() Who {
    return .{ .process = GetCurrentProcess(), .pid = GetCurrentProcessId() };
}

// 读进程里 addr 起的 n 字节，读到多少给多少（读不到是空）
fn read_mem(who: Who, a: mem.Allocator, addr: u64, n: usize) ?[]u8 {
    const buf = mem.alloc(a, u8, n);
    const got = read_into(who, addr, buf);
    if (got == 0) return null;
    return buf[0..got];
}

// 读进程里 addr 起的内存进 buf，返回读到的字节数；不分配：别的线程挂起着时也能调
fn read_into(who: Who, addr: u64, buf: []u8) usize {
    var got: usize = 0;
    _ = ReadProcessMemory(who.process, #ptr_from_int(*const u8, addr as usize), buf.ptr, buf.len, &got);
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
fn image_info(who: Who, a: mem.Allocator, m: *Module) void {
    const head = read_mem(who, a, m.base, 0x1000) ?? return;
    const nt = rd32(head, 0x3c) as usize;
    if (nt + 24 + 128 > head.len or rd32(head, nt) != 0x4550) return;
    m.timestamp = rd32(head, nt + 8);
    const opt = nt + 24;
    m.checksum = rd32(head, opt + 64);
    const dbg_rva = rd32(head, opt + 112 + 6 * 8);
    const dbg_size = rd32(head, opt + 112 + 6 * 8 + 4);
    if (dbg_rva == 0 or dbg_size < 28 or dbg_size > 28 * 32) return;
    const dir = read_mem(who, a, m.base + dbg_rva, dbg_size) ?? return;
    var at: usize = 0;
    while (at + 28 <= dir.len) : (at += 28) {
        if (rd32(dir, at + 12) != 2) continue; // IMAGE_DEBUG_TYPE_CODEVIEW
        const size = rd32(dir, at + 16) as usize;
        const rva = rd32(dir, at + 20) as u64;
        if (size == 0 or size > 4096) continue;
        if (read_mem(who, a, m.base + rva, size)) |cv| m.cv = cv;
        return;
    }
}

fn collect_modules(who: Who, a: mem.Allocator) ![]Module {
    var mods = List(Module).init(a);
    const snap = CreateToolhelp32Snapshot(0x8 | 0x10, who.pid); // TH32CS_SNAPMODULE | SNAPMODULE32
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
        image_info(who, a, &m);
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
fn stack_top(who: Who, teb: u64) u64 {
    if (teb == 0) return 0;
    var b: [8]u8 = undefined;
    return if (read_into(who, teb + 8, &b) == 8) rd64(&b, 0) else 0;
}

// 从栈指针读到栈顶（最多 scratch.len）进 scratch，返回读到的字节数。不分配：读别的线程时它正挂起着，
// 可能停在拿着堆锁的地方（malloc / free 里），这时分配会一直等它、它又等不到 ResumeThread
fn read_stack(who: Who, ctx: []const u8, top: u64, scratch: []u8) usize {
    const sp = rd64(ctx, 0x98) & ~(15 as u64); // CONTEXT.Rsp
    if (sp == 0 or top <= sp) return 0;
    return read_into(who, sp, scratch[0..#min((top - sp) as usize, scratch.len)]);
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
    return collect_from(myself(), a, ex, skip_tid, 0);
}

fn collect_from(who: Who, a: mem.Allocator, ex: usize, skip_tid: u32, roster: usize) !Dump {
    var d = Dump{ .pid = who.pid };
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
    d.modules = try collect_modules(who, a);
    // 异常：EXCEPTION_POINTERS { EXCEPTION_RECORD *, CONTEXT * }
    var fault_tid: u32 = 0;
    var fault_ctx: []const u8 = "";
    if (ex != 0) {
        const ptrs = read_mem(who, a, ex as u64, 16) ?? return error.system_error;
        const rec = read_mem(who, a, rd64(ptrs, 0), 152) ?? return error.system_error;
        const ctx = read_mem(who, a, rd64(ptrs, 8), context_size) ?? return error.system_error;
        fault_tid = GetCurrentThreadId(); // 出事的线程在这个过滤函数里；从别的线程写时由 os_install 的 fault_thread 给
        if (fault_thread != 0) fault_tid = fault_thread;
        fault_ctx = ctx;
        const np = #min(rd32(rec, 24), 15) as usize;
        const params = mem.alloc(a, u64, np);
        for k in [0..np) { params[k] = rd64(rec, 32 + 8 * k); }
        d.exception = .{
            .thread_id = fault_tid,
            .code = rd32(rec, 0),
            .flags = rd32(rec, 4),
            .record = rd64(rec, 8),
            .address = rd64(rec, 16),
            .params,
            .context = ctx
        };
    }
    // 线程
    const snap = CreateToolhelp32Snapshot(0x4, 0); // TH32CS_SNAPTHREAD
    defer _ = CloseHandle(snap);
    if (snap == -1) return error.system_error;
    const e = mem.alloc(a, u8, 28); // THREADENTRY32
    var threads = List(Thread).init(a);
    var regions = List(Region).init(a);
    const scratch = mem.alloc(a, u8, max_stack); // 读栈用：挂起别的线程以前就分配好（见 read_stack）
    const me = GetCurrentThreadId();
    var ok = (rd_set32(e, 28) and Thread32First(snap, e.ptr) != 0);
    while (ok) : (ok = (rd_set32(e, 28) and Thread32Next(snap, e.ptr) != 0)) {
        if (rd32(e, 12) != who.pid) continue;
        const tid = rd32(e, 8);
        if (tid == skip_tid) continue;
        var t = Thread{ .id = tid };
        const h = OpenThread(0x1fffff, 0, tid);
        if (h == 0) continue;
        t.teb = thread_teb(h);
        const top = stack_top(who, t.teb);
        if (tid == fault_tid and fault_ctx.len != 0) {
            add_thread(a, &t, fault_ctx, scratch, read_stack(who, fault_ctx, top, scratch));
        } else if (tid == me) {
            const ctx = aligned_context(a) catch |err| { _ = CloseHandle(h); return err; };
            RtlCaptureContext(ctx.ptr);
            add_thread(a, &t, ctx, scratch, read_stack(who, ctx, top, scratch));
        } else {
            const ctx = aligned_context(a) catch |err| { _ = CloseHandle(h); return err; };
            // 挂起到恢复之间只调系统函数、不分配（见 read_stack）
            if (SuspendThread(h) != 0xffffffff) {
                _ = rd_set32(ctx[0x30..], 0x10001f); // ContextFlags = CONTEXT_ALL（AMD64）
                const have = GetThreadContext(h, ctx.ptr) != 0;
                const got = if (have) read_stack(who, ctx, top, scratch) else 0;
                _ = ResumeThread(h);
                if (have) add_thread(a, &t, ctx, scratch, got);
            }
        }
        if (t.context.len == 0) { _ = CloseHandle(h); continue; }; // 取不到上下文的（刚退出的、没权限的）不记：调试器要每个线程都有
        if (t.teb != 0) {
            if (read_mem(who, a, t.teb, 0x2000)) |b| regions.push(.{ .base = t.teb, .data = b });
        }
        if (who.pid != GetCurrentProcessId()) t.name = thread_name(a, h); // 自己的不取：崩溃时少走一步
        threads.push(t);
        _ = CloseHandle(h);
    }
    if (roster != 0 or who.pid == GetCurrentProcessId()) add_fibers(who, a, &regions, roster);
    d.threads = threads.to_owned_slice();
    d.regions = regions.to_owned_slice();
    return d;
}

// 停着的协程（写服务的一个连接一个）：线程的栈上只看得见事件循环在等，卡在哪得看它们的（basalt stacks x.dmp 一起列）
fn add_fibers(who: Who, a: mem.Allocator, regions: *List(Region), roster: usize) void {
    var total: usize = 0;
    co.parked_memory(roster, fiber_top, |at, buf| => read_into(who, at as u64, buf) == buf.len, |at, n| => {
        if (total + n > fiber_most) return false;
        if (read_mem(who, a, at as u64, n)) |b| {
            regions.push(.{ .base = at as u64, .data = b });
            total += b.len;
        }
        return true;
    });
}

fn thread_name(a: mem.Allocator, h: isize) []const u16 {
    var name: ?[*:0]u16 = null;
    if (GetThreadDescription(h, &name) < 0) return &.{};
    const p = name ?? return &.{};
    defer _ = LocalFree(p as *anyopaque);
    var n: usize = 0;
    while (p[n] != 0) n += 1;
    return mem.dupe(a, u16, p[0..n]);
}

pub fn os_snapshot(a: mem.Allocator, pid: u32, path: []const u8, full: bool, roster: usize) !u64 {
    if (pid == GetCurrentProcessId()) return error.unsupported; // 停住了自己就没人写了：用 write
    const who = Who{ .process = OpenProcess(0x0410, 0, pid), .pid }; // VM_READ、QUERY_INFORMATION
    if (who.process == 0) return if (GetLastError() == 5) error.access_denied else error.not_found;
    defer _ = CloseHandle(who.process);
    var held = List(isize).init(a);
    defer held.deinit();
    defer { for h in held.items { _ = ResumeThread(h); _ = CloseHandle(h); } }
    try hold_threads(pid, &held);
    var d = try collect_from(who, a, 0, 0, if (full) 0 else roster); // 全部内存都带着的不用另抄
    if (d.modules.len == 0) return error.not_found;
    if (full) d.full = memory_of(who, a);
    const bytes = try encode(a, &d);
    const out = try create(path);
    defer _ = CloseHandle(out);
    try write_all(out, bytes);
    var total = bytes.len as u64;
    const buf = mem.alloc(a, u8, 1 << 20);
    for x in d.full {
        var at: u64 = 0;
        while (at < x.size) {
            const part = buf[0 .. #min(x.size - at, buf.len as u64) as usize];
            const got = read_into(who, x.base + at, part);
            part[got..].fill(0); // 读不出来的（刚换了保护）补 0：后面几段的位置不能错
            try write_all(out, part);
            at += part.len as u64;
        }
        total += x.size;
    }
    return total;
}

// 停住 pid 的每个线程。停的时候可能又起了新的：直到一遍下来没有新的
fn hold_threads(pid: u32, held: *List(isize)) !void {
    var seen = List(u32).init(held.a);
    defer seen.deinit();
    var more = true;
    while (more) {
        more = false;
        const snap = CreateToolhelp32Snapshot(0x4, 0);
        if (snap == -1) return error.system_error;
        defer _ = CloseHandle(snap);
        var e: [28]u8 = undefined;
        _ = rd_set32(&e, 28);
        var ok = Thread32First(snap, &e) != 0;
        while (ok) : (ok = Thread32Next(snap, &e) != 0) {
            const tid = rd32(&e, 8);
            if (rd32(&e, 12) != pid or seen.items.contains(tid)) continue;
            seen.push(tid);
            const h = OpenThread(0x2, 0, tid); // SUSPEND_RESUME
            if (h == 0) continue; // 刚退出
            if (SuspendThread(h) == 0xffffffff) { _ = CloseHandle(h); continue; }
            held.push(h);
            more = true;
        }
    }
}

// 提交着、能读的内存（MEMORY_BASIC_INFORMATION：地址 0、大小 24、状态 32、保护 36）
fn memory_of(who: Who, a: mem.Allocator) []Range {
    var all = List(Range).init(a);
    var info: [48]u8 = undefined;
    var at: u64 = 0;
    while (VirtualQueryEx(who.process, at as usize, &info, 48) == 48) {
        const base = rd64(&info, 0);
        const size = rd64(&info, 24);
        const protect = rd32(&info, 36);
        if (rd32(&info, 32) == 0x1000 and protect & 0x101 == 0) all.push(.{ .base, .size }); // 不是保护页、不能碰的
        if (size == 0 or base + size <= at) break;
        at = base + size;
    }
    return all.to_owned_slice();
}

pub fn os_write_file(path: []const u8, bytes: []const u8) !void {
    const h = try create(path);
    defer _ = CloseHandle(h);
    try write_all(h, bytes);
}

fn create(path: []const u8) !isize {
    var w: [1024]u16 = undefined; // 路径不长；崩溃的路径上也不分配
    const z = win32.wide_z(&w, path) ?? return error.system_error;
    const h = CreateFileW(z.ptr, 0x40000000, 0, null, 2, 0x80, null); // GENERIC_WRITE、CREATE_ALWAYS
    if (h == -1) return error.system_error;
    return h;
}

fn write_all(h: isize, bytes: []const u8) !void {
    var at: usize = 0;
    while (at < bytes.len) {
        var wrote: u32 = 0;
        const chunk = #min(bytes.len - at, 1 << 20) as u32;
        if (WriteFile(h, bytes[at..].ptr, chunk, &wrote, null) == 0 or wrote == 0) return error.system_error;
        at += wrote as usize;
    }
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
    defer arena.deinit();
    const aa = arena.allocator();
    const d = os_collect(aa, fault_ex, GetCurrentThreadId()) catch return 1;
    const bytes = encode(aa, &d) catch return 1;
    var ft: u64 = 0;
    GetSystemTimeAsFileTime(&ft);
    const name = fmt.alloc_print(aa, $"{install_dir}/basalt-{GetCurrentProcessId()}-{ft / 10000000 - 11644473600}.dmp");
    os_write_file(name, bytes) catch return 1;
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
