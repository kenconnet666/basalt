// 调试器的系统部分：Windows（x64）。Win32 的调试 API；读写别的进程的内存用 ReadProcessMemory / WriteProcessMemory

import std.core.mem;
import .sym.frame.{Frame, TypeInfo, Field};
import std.core.collections.{List};
import .sym.unwind;
import .sym.pe;
import .sym.pdb.{Pdb, Spot};

extern fn CreatePipe(reader: *isize, writer: *isize, sa: ?*anyopaque, size: u32) i32;
extern fn SetHandleInformation(h: isize, mask: u32, flags: u32) i32;
extern fn InitializeProcThreadAttributeList(list: ?[*]u8, count: u32, flags: u32, size: *usize) i32;
extern fn UpdateProcThreadAttribute(list: [*]u8, flags: u32, attr: usize, value: *isize, size: usize, prev: ?*anyopaque, ret: ?*anyopaque) i32;
extern fn DeleteProcThreadAttributeList(list: [*]u8) void;
extern fn CreateProcessW(app: ?[*]const u16, cmd: [*]u16, pa: ?*anyopaque, ta: ?*anyopaque, inherit: i32, flags: u32, env: ?*anyopaque, dir: ?[*]const u16, si: [*]u8, pi: [*]u8) i32;
extern fn GetLastError() u32;
extern fn SuspendThread(h: isize) u32;
extern fn ResumeThread(h: isize) u32;
extern fn DebugBreakProcess(h: isize) i32;
extern fn WaitForDebugEvent(ev: [*]u8, ms: u32) i32;
extern fn ContinueDebugEvent(pid: u32, tid: u32, status: u32) i32;
extern fn OpenThread(access: u32, inherit: i32, tid: u32) isize;
extern fn GetThreadContext(h: isize, ctx: [*]u8) i32;
extern fn SetThreadContext(h: isize, ctx: [*]const u8) i32;
extern fn ReadProcessMemory(proc: isize, addr: *const u8, buf: [*]u8, n: usize, got: *usize) i32;
extern fn WriteProcessMemory(proc: isize, addr: *u8, buf: [*]const u8, n: usize, wrote: *usize) i32;
extern fn FlushInstructionCache(proc: isize, addr: ?*const u8, n: usize) i32;
extern fn TerminateProcess(h: isize, code: u32) i32;
extern fn CloseHandle(h: isize) i32;
extern fn GetFinalPathNameByHandleW(h: isize, out: [*]u16, n: u32, flags: u32) u32;
extern fn WideCharToMultiByte(cp: u32, flags: u32, src: [*]const u16, n: i32, dst: [*]u8, cap: i32, def: ?*anyopaque, used: ?*anyopaque) i32;
extern fn GetFileSizeEx(h: isize, size: *i64) i32;
extern fn MultiByteToWideChar(cp: u32, flags: u32, src: [*]const u8, n: i32, dst: [*]u16, cap: i32) i32;
extern fn CreateFileW(name: [*]const u16, access: u32, share: u32, sa: ?*anyopaque, disp: u32, flags: u32, tmpl: ?*anyopaque) isize;
extern fn ReadFile(h: isize, buf: [*]u8, n: u32, got: *u32, ov: ?*anyopaque) i32;
extern fn DebugActiveProcessStop(pid: u32) i32;

const ev_exception: u32 = 1;
const ev_create_process: u32 = 3;
const ev_exit_process: u32 = 5;
const exc_breakpoint: u32 = 0x80000003;
const exc_single_step: u32 = 0x80000004;
const dbg_continue: u32 = 0x00010002;
const dbg_not_handled: u32 = 0x80010001;
const ctx_all: u32 = 0x10001f; // CONTEXT_ALL（AMD64）
const context_size: usize = 1232;

fn rd32(b: []const u8, at: usize) u32 {
    return mem.read(u32, b[at..].ptr, .little);
}

fn rd64(b: []const u8, at: usize) u64 {
    return mem.read(u64, b[at..].ptr, .little);
}

fn wr32(b: []u8, at: usize, v: u32) void {
    for (0..4) |i| b[at + i] = #trunc(u8, v >> #trunc(u5, i * 8));
}

fn wr64(b: []u8, at: usize, v: u64) void {
    for (0..8) |i| b[at + i] = #trunc(u8, v >> #trunc(u6, i * 8));
}

fn wide(a: mem.Allocator, s: []const u8) ?[]u16 {
    const w = mem.alloc(a, u16, s.len + 1) catch return null;
    const n = MultiByteToWideChar(65001, 0, s.ptr, s.len as i32, w.ptr, (s.len) as i32);
    if (n < 0) return null;
    w[n as usize] = 0;
    return w[0 .. (n as usize) + 1];
}

pub fn os_read_file(a: mem.Allocator, path: []const u8) ?[]u8 {
    const w = wide(a, path) orelse return null;
    const h = CreateFileW(w.ptr, 0x80000000, 7, null, 3, 0x80, null);
    if (h == -1) { mem.free(a, w); return null; };
    const outcome: ?[]u8 = finish: {
        var size: i64 = 0;
        if (GetFileSizeEx(h, &size) == 0 or size < 0 or size > 1 << 31) break :finish null;
        const total = size as usize;
        const out = mem.alloc(a, u8, total) catch break :finish null;
        var at: usize = 0;
        while (at < total) {
            var got: u32 = 0;
            const want = #min(total - at, 1 << 30) as u32;
            if (ReadFile(h, out[at..].ptr, want, &got, null) == 0 or got == 0) {
                mem.free(a, out);
                break :finish null;
            }
            at += got as usize;
        }
        break :finish out;
    };
    _ = CloseHandle(h);
    mem.free(a, w);
    return outcome;
}

// 命令行：带引号的程序路径 + 空格 + 参数
pub fn os_launch(d: *Debugger, exe: []const u8, args: []const u8) DebugError!void {
    const a = d.a;
    var cmd: List(u8) = .{};
    cmd.push(a, '"') catch { cmd.deinit(a); return error.out_of_memory; };
    cmd.append_slice(a, exe) catch { cmd.deinit(a); return error.out_of_memory; };
    cmd.push(a, '"') catch { cmd.deinit(a); return error.out_of_memory; };
    if (args.len != 0) {
        cmd.push(a, ' ') catch { cmd.deinit(a); return error.out_of_memory; };
        cmd.append_slice(a, args) catch { cmd.deinit(a); return error.out_of_memory; };
    }
    const wcmd = wide(a, cmd.items) orelse { cmd.deinit(a); return error.launch_failed; };
    var si: [112]u8 = undefined; // STARTUPINFOEXW
    for (&si) |*x| x.* = 0;
    wr32(&si, 0, 104);
    var pi: [24]u8 = undefined; // PROCESS_INFORMATION
    var writer: isize = 0;
    var attrs: ?[]u8 = null;
    const release: Fn() void = || => { if (attrs) |v| {
        DeleteProcThreadAttributeList(v.ptr);
        mem.free(a, v);
    } };
    const failed_with: ?DebugError = finish: {;
        var flags: u32 = 0x2; // DEBUG_ONLY_THIS_PROCESS
        if (d.capture) {
            var reader: isize = 0;
            if (CreatePipe(&reader, &writer, null, 0) == 0) break :finish error.launch_failed;
            d.output = .{ .handle = reader as i64 };
            // 只许继承写端，子进程不能读到 DAP 的输入，也不能把普通文本写进协议。
            if (SetHandleInformation(writer, 1, 1) == 0) break :finish error.launch_failed;
            var size: usize = 0;
            _ = InitializeProcThreadAttributeList(null, 1, 0, &size);
            const list = mem.alloc(a, u8, size) catch break :finish error.out_of_memory;
            if (InitializeProcThreadAttributeList(list.ptr, 1, 0, &size) == 0) {
                mem.free(a, list);
                break :finish error.launch_failed;
            }
            attrs = list;
            if (UpdateProcThreadAttribute(list.ptr, 0, 0x20002, &writer, 8, null, null) == 0) break :finish error.launch_failed;
            wr32(&si, 0, 112);
            wr32(&si, 60, 0x100);
            wr64(&si, 88, #bit_cast(u64, writer));
            wr64(&si, 96, #bit_cast(u64, writer));
            wr64(&si, 104, #int_from_ptr(list.ptr));
            flags |= 0x80000;
        }
        if (CreateProcessW(null, wcmd.ptr, null, null, if (d.capture) 1 else 0, flags, null, null, &si, &pi) == 0) break :finish error.launch_failed;
        d.process = #bit_cast(isize, rd64(&pi, 0));
        d.thread = #bit_cast(isize, rd64(&pi, 8));
        d.pid = rd32(&pi, 16);
        d.tid = rd32(&pi, 20);
        d.main_tid = d.tid;
        d.tids.push(d.a, d.tid) catch break :finish error.out_of_memory;
        d.thandles.push(d.a, d.thread) catch break :finish error.out_of_memory;
        // 第一个事件是进程建好（CREATE_PROCESS_DEBUG_INFO）：拿到映像的加载地址
        var ev: [176]u8 = undefined;
        while (true) {
            if (WaitForDebugEvent(&ev, 10000) == 0) break :finish error.launch_failed;
            const code = rd32(&ev, 0);
            if (code == ev_create_process) {
                close_event_file(&ev);
                d.primary.base = rd64(&ev, 16 + 24); // lpBaseOfImage
                d.module_bases.push(a, d.primary.base) catch break :finish error.out_of_memory;
                break :finish null; // 这个事件先不继续：第一次 resume 开头的 ContinueDebugEvent 就是继续它
            }
            _ = ContinueDebugEvent(d.pid, rd32(&ev, 8), dbg_continue);
        }
    };
    release();
    if (writer != 0) _ = CloseHandle(writer);
    mem.free(a, wcmd);
    cmd.deinit(a);
    if (failed_with) |failure| return failure;
}

// CREATE_PROCESS 和 LOAD_DLL 里的文件句柄归调试器，继续事件不会自动关掉它们。
fn close_event_file(ev: []const u8) void {
    const file = #bit_cast(isize, rd64(ev, 16));
    if (file != 0 and file != -1) _ = CloseHandle(file);
}

pub fn os_close(d: *Debugger) void {
    if (d.process == 0) return;
    if (!d.done) {
        _ = TerminateProcess(d.process, 1);
        _ = ContinueDebugEvent(d.pid, d.event_tid, dbg_continue);
        // 把剩下的事件收掉（进程退出的事件）
        var ev: [176]u8 = undefined;
        while (WaitForDebugEvent(&ev, 2000) != 0) {
            const code = rd32(&ev, 0);
            if (code == 6 or code == ev_create_process) close_event_file(&ev);
            _ = ContinueDebugEvent(rd32(&ev, 4), rd32(&ev, 8), dbg_continue);
            if (code == ev_exit_process) break;
        }
    }
    _ = CloseHandle(d.thread);
    _ = CloseHandle(d.process);
    d.process = 0;
}

fn mem_read(d: *Debugger, addr: u64, buf: []u8) bool {
    var got: usize = 0;
    return ReadProcessMemory(d.process, #ptr_from_int(*const u8, addr as usize), buf.ptr, buf.len, &got) != 0 and got == buf.len;
}

fn mem_write(d: *Debugger, addr: u64, buf: []const u8) bool {
    var wrote: usize = 0;
    const ok = WriteProcessMemory(d.process, #ptr_from_int(*u8, addr as usize), buf.ptr, buf.len, &wrote) != 0 and wrote == buf.len;
    _ = FlushInstructionCache(d.process, #ptr_from_int(*const u8, addr as usize), buf.len);
    return ok;
}

pub fn os_insert(d: *Debugger, bp: *Breakpoint) DebugError!void {
    var one: [1]u8 = undefined;
    if (!mem_read(d, bp.addr, &one)) return error.system_error;
    bp.saved = one[0];
    const int3 = [_]u8{0xcc};
    if (!mem_write(d, bp.addr, &int3)) return error.system_error;
    bp.inserted = true;
}

pub fn os_remove(d: *Debugger, bp: *Breakpoint) void {
    if (!bp.inserted) return;
    const one = [_]u8{bp.saved};
    _ = mem_write(d, bp.addr, &one);
    bp.inserted = false;
}

fn ctx_buf(a: mem.Allocator) DebugError![]u8 {
    const raw = mem.alloc(a, u8, context_size + 16) catch return error.out_of_memory;
    const off = (16 - (#int_from_ptr(raw.ptr) & 15)) & 15;
    return raw[off .. off + context_size];
}

fn get_ctx(d: *Debugger, h: isize, ctx: []u8) DebugError!void {
    _ = d;
    wr32(ctx, 0x30, ctx_all);
    if (GetThreadContext(h, ctx.ptr) == 0) return error.system_error;
}

// 停下的线程的句柄（主线程用建进程时的，别的线程现开）
fn thread_handle(d: *Debugger) isize {
    for (d.tids.items, 0..) |t, i| {
        if (t == d.tid) return d.thandles.items[i];
    }
    return d.thread;
}

pub fn os_reg(d: *Debugger, r: Reg) DebugError!u64 {
    var arena = mem.Arena.init(d.a);
    const outcome: DebugError!u64 = finish: {
        const ctx = ctx_buf(arena.allocator()) catch |err| break :finish err;
        const h = thread_handle(d);
        get_ctx(d, h, ctx) catch |err| break :finish err;
        break :finish switch (r) {
            .rax => rd64(ctx, 0x78),
            .rcx => rd64(ctx, 0x80),
            .rdx => rd64(ctx, 0x88),
            .rbx => rd64(ctx, 0x90),
            .rsp => rd64(ctx, 0x98),
            .rbp => rd64(ctx, 0xa0),
            .rsi => rd64(ctx, 0xa8),
            .rdi => rd64(ctx, 0xb0),
            .rip => rd64(ctx, 0xf8),
            .eflags => rd32(ctx, 0x44) as u64,
        };
    };
    arena.deinit();
    return outcome;
}

pub fn os_mem_read(d: *Debugger, addr: u64, buf: []u8) bool {
    return mem_read(d, addr, buf);
}

// 当前线程的寄存器（展开栈的起点）
pub fn os_regs(d: *Debugger) DebugError!unwind.Regs {
    var arena = mem.Arena.init(d.a);
    const outcome: DebugError!unwind.Regs = finish: {
        const ctx = ctx_buf(arena.allocator()) catch |err| break :finish err;
        get_ctx(d, thread_handle(d), ctx) catch |err| break :finish err;
        var r = unwind.Regs.init();
        r.rip = rd64(ctx, 0xf8);
        // CONTEXT 里 rax 起依次是 rax rcx rdx rbx rsp rbp rsi rdi r8…r15（0x78 起每个 8 字节），正好是硬件编号的顺序
        for (0..16) |i| r.r[i] = rd64(ctx, 0x78 + i * 8);
        break :finish r;
    };
    arena.deinit();
    return outcome;
}

pub fn os_read(d: *Debugger, a: mem.Allocator, addr: u64, n: usize) DebugError![]u8 {
    const buf = mem.alloc(a, u8, n) catch return error.out_of_memory;
    if (!mem_read(d, addr, buf)) {
        mem.free(a, buf);
        return error.system_error;
    }
    return buf;
}

// 改线程的 RIP 和 EFlags 的单步位
fn set_rip(d: *Debugger, h: isize, rip: u64, trap: ?bool) DebugError!void {
    var arena = mem.Arena.init(d.a);
    const failed_with: ?DebugError = finish: {
        const ctx = ctx_buf(arena.allocator()) catch |err| break :finish err;
        get_ctx(d, h, ctx) catch |err| break :finish err;
        wr64(ctx, 0xf8, rip);
        if (trap) |t| {
            const fl = rd32(ctx, 0x44);
            wr32(ctx, 0x44, if (t) fl | 0x100 else fl & ~(0x100 as u32));
        }
        if (SetThreadContext(h, ctx.ptr) == 0) break :finish error.system_error;
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}

fn bp_at(d: *Debugger, addr: u64) ?usize {
    for (d.bps.items, 0..) |b, i| if (b.addr == addr) return i;
    return null;
}

pub fn os_interrupt(d: *Debugger) bool {
    return DebugBreakProcess(d.process) != 0;
}

// ContinueDebugEvent 会放行进程里所有线程。越过 int3 时，其他线程必须等到恢复断点后才能继续。
fn park_thread(d: *Debugger, id: u32, h: isize) DebugError!void {
    d.parked.push(d.a, id) catch return error.out_of_memory;
    if (SuspendThread(h) == 0xffffffff) {
        const last = GetLastError();
        _ = d.parked.pop();
        // 调试事件给的句柄自带挂起权限。线程已进入退出流程、EXIT_THREAD 还在排队时系统也会报拒绝访问。
        if (last == 5) return;
        return error.system_error;
    }
}

fn release_peers(d: *Debugger) void {
    while (d.parked.pop()) |id| {
        for (d.tids.items, 0..) |t, i| {
            if (id == t) _ = ResumeThread(d.thandles.items[i]);
        }
    }
}

// 继续（single 为真时只走一条指令）直到有要告诉调用方的事件
pub fn os_resume(d: *Debugger, single: bool) DebugError!Event {
    if (d.done) return error.bad_state;
    var status: u32 = if (d.pending_exception) dbg_not_handled else dbg_continue;
    d.pending_exception = false;
    // 停在断点的地址上：先拿掉 int3 单步越过它，再插回去，然后才是真正的继续
    var cur: ?usize = null; // 停着的断点现在在 bps 里的位置（中间可能删过别的断点、下标变了：按地址找）
    if (d.at_bp) |stopped| {
        for (d.bps.items, 0..) |b, i| {
            if (b.addr == stopped) cur = i;
        }
    }
    d.at_bp = null;
    if (cur) |idx| {
        const bp = &d.bps.items[idx];
        os_remove(d, bp);
        set_rip(d, thread_handle(d), bp.addr, true) catch |err| return err;
        d.stepping_over = bp.addr;
        const ev = block: {
            for (d.tids.items, 0..) |t, i| {
                if (t != d.tid) (park_thread(d, t, d.thandles.items[i]) catch |err| { release_peers(d); return err; });
            }
            const exit_value = (wait_for(d, status) catch |err| { release_peers(d); return err; });
            release_peers(d);
            break :block exit_value;
        };
        status = dbg_continue;
        if (d.stepping_over) |_| {} // wait_for 里处理了单步异常、重新插回
        if (single) return ev;
        switch (ev) {
            .stepped => {},
            else => return ev,
        }
    } else if (single) {
        set_rip(d, thread_handle(d), os_reg(d, .rip) catch |err| return err, true) catch |err| return err;
        return wait_for(d, status) catch |err| return err;
    }
    return wait_for(d, status) catch |err| return err;
}

// 继续进程、等下一个事件；返回要报告的，中途的无关事件（加载 DLL、起线程、系统的第一个断点）自己处理掉
fn wait_for(d: *Debugger, first_status: u32) DebugError!Event {
    var status = first_status;
    var ev: [176]u8 = undefined;
    var loader_bp_seen = true; // 第一次 resume 时系统会先给一个断点（进程入口前），第一次遇到的当它是
    if (d.loader_pending) loader_bp_seen = false;
    while (true) {
        if (ContinueDebugEvent(d.pid, d.tid, status) == 0) return error.system_error;
        status = dbg_continue;
        if (WaitForDebugEvent(&ev, 0xffffffff) == 0) return error.system_error;
        d.tid = rd32(&ev, 8);
        switch (rd32(&ev, 0)) {
            ev_exit_process => {
                d.done = true;
                _ = ContinueDebugEvent(d.pid, d.tid, dbg_continue);
                return .{ .exited = rd32(&ev, 16) };
            },
            ev_exception => {
                // 另一线程在挂起前也可能已经撞上同一断点。先完成当前线程的单步，恢复后系统会重发这个事件。
                if (d.stepping_over != null and d.tid != d.event_tid) {
                    status = 0x40010001; // DBG_REPLY_LATER
                    continue;
                }
                const code = rd32(&ev, 16);
                const addr = rd64(&ev, 16 + 16);
                const first_chance = rd32(&ev, 16 + 152) != 0;
                if (code == exc_breakpoint) {
                    if (!loader_bp_seen and bp_at(d, addr) == null) { // 系统的初始断点
                        loader_bp_seen = true;
                        d.loader_pending = false;
                        continue;
                    }
                    if (bp_at(d, addr)) |i| {
                        const bp = &d.bps.items[i];
                        os_remove(d, bp);
                        set_rip(d, thread_handle(d), bp.addr, null) catch |err| return err;
                        d.at_bp = bp.addr;
                        return .{ .breakpoint = bp.id };
                    }
                    if (#atomic_rmw(&d.interrupt_pending, .xchg, 0, .acq_rel) != 0) return .paused;
                    // 程序自己的 int3（#breakpoint、断言、panic）已停过，继续时由调试器确认。
                    // 同一异常码也能由 RaiseException 发出，不能吞掉程序自己的异常处理。
                    var op: [1]u8 = undefined;
                    d.pending_exception = !(first_chance and mem_read(d, addr, &op) and op[0] == 0xcc);
                    return .{ .exception = .{ .code, .address = addr, .first_chance } };
                }
                if (code == exc_single_step) {
                    if (d.stepping_over) |stopped| { // 越过断点：插回去
                        d.stepping_over = null;
                        for (d.bps.items) |*b| {
                            if (b.addr == stopped) (os_insert(d, b) catch |err| return err);
                        }
                    }
                    if (watch_hit(d)) |wid| return .{ .watchpoint = wid };
                    return .stepped;
                }
                d.pending_exception = true;
                return .{ .exception = .{ .code, .address = addr, .first_chance } };
            },
            2 => { // CREATE_THREAD_DEBUG_INFO：hThread 在 16
                const tid = rd32(&ev, 8);
                d.tids.push(d.a, tid) catch return error.out_of_memory;
                d.thandles.push(d.a, #bit_cast(isize, rd64(&ev, 16))) catch return error.out_of_memory;
                if (d.stepping_over != null) (park_thread(d, tid, d.thandles.items[^1]) catch |err| return err);
                const was = d.tid;
                d.tid = tid;
                for (d.watches.items) |w| set_watch_thread(d, w, true, d.thandles.items[^1]) catch {}; // 新线程也要盯着
                d.tid = was;
            },
            4 => { // EXIT_THREAD
                const tid = rd32(&ev, 8);
                for (d.tids.items, 0..) |t, i| {
                    if (t == tid) {
                        _ = d.tids.swap_remove(i);
                        _ = d.thandles.swap_remove(i);
                        break;
                    }
                }
            },
            6 => { // LOAD_DLL_DEBUG_INFO：lpBaseOfDll
                const base = rd64(&ev, 24);
                d.module_bases.push(d.a, base) catch { close_event_file(&ev); return error.out_of_memory; };
                load_dll(d, #bit_cast(isize, rd64(&ev, 16)), base);
                close_event_file(&ev);
            },
            7 => unload_dll(d, rd64(&ev, 16)),
            else => {},
        }
    }
}

// DLL 的调试事件给了实际映射文件的句柄。没有配套符号的系统库仍由 .pdata 展开调用栈。
pub fn os_refresh(d: *Debugger) void {
    d.eh_loaded = true;
}

fn load_dll(d: *Debugger, file: isize, base: u64) void {
    if (file == 0 or file == -1) return;
    var buf: [4096]u16 = undefined;
    const n = GetFinalPathNameByHandleW(file, &buf, 4096, 0);
    if (n == 0 or n >= 4096) return;
    var path: [16384]u8 = undefined;
    const size = WideCharToMultiByte(65001, 0, &buf, n as i32, &path, 16384, null, null);
    if (size <= 0) return;
    const a = mem.c_allocator();
    const lib = mem.create(a, Symbols) catch return;
    lib.* = .{ .a, .base, .lo = base, .hi = base };
    var keep = false;
    finish: {;
        os_load_symbols(lib, path[0 .. size as usize]) catch break :finish;
        for (lib.image.?.sections) |s| lib.hi = #max(lib.hi, base + s.rva + #max(s.vsize, s.raw_size));
        d.libraries.push(d.a, lib) catch break :finish;
        keep = true;
    }
    if (!keep) {
        lib.deinit();
        mem.destroy(a, lib);
    }
}

fn unload_dll(d: *Debugger, base: u64) void {
    for (d.module_bases.items, 0..) |b, i| {
        if (b != base) continue;
        _ = d.module_bases.remove(i);
        if (i < d.mods.items.len) {
            var m = d.mods.remove(i);
            m.deinit(d.a);
        }
        break;
    }
    for (d.libraries.items, 0..) |lib, i| {
        if (lib.base != base) continue;
        d.forget_range(lib.lo, lib.hi);
        _ = d.libraries.swap_remove(i);
        const a = lib.a;
        lib.deinit();
        mem.destroy(a, lib);
        break;
    }
}

// ---------------------------------------------------------------- 符号（PDB）和栈

pub fn os_load_symbols(d: *Symbols, exe: []const u8) DebugError!void {
    const a = d.a;
    const bytes = os_read_file(a, exe) orelse return error.launch_failed;
    d.files.push(a, bytes) catch return error.out_of_memory;
    d.image = pe.parse(a, bytes) catch return error.launch_failed;
    if (!d.image.?.has_pdb) return error.no_symbols;
    const pdb_bytes = os_read_file(a, d.image.?.pdb_path) orelse return error.no_symbols;
    d.files.push(a, pdb_bytes) catch return error.out_of_memory;
    d.pdb = Pdb.open(a, pdb_bytes) catch return error.no_symbols;
    // 同名的旧 PDB 会给出另一次构建的地址，绝不能据此改写断点。
    if (d.pdb.?.age != d.image.?.age) return error.no_symbols;
    for (0..16) |i| if (d.pdb.?.guid[i] != d.image.?.guid[i]) return error.no_symbols;
}

pub fn os_locations(d: *Symbols, out: mem.Allocator, addr: u64, frames: *List(Frame)) bool {
    if (d.image == null or d.pdb == null) return false;
    const img = &d.image.?;
    const db = &d.pdb.?;
    if (addr < d.base or addr - d.base > 0xffffffff) return false;
    const spot = img.locate(#trunc(u32, addr - d.base)) orelse return false;
    return db.lookup_frames(out, spot.isect, spot.off, frames) catch false;
}

fn addr_of(d: *Symbols, isect: u16, off: u32) ?u64 {
    if (d.image == null) return null;
    const rva = d.image.?.rva_of(isect, off) orelse return null;
    return d.base + rva;
}

pub fn os_find_function(d: *Symbols, name: []const u8) DebugError!?u64 {
    if (d.pdb == null) return error.no_symbols;
    const spot = (d.pdb.?.find_function(name) catch return error.no_symbols) orelse return null;
    return addr_of(d, spot.isect, spot.off);
}

pub fn os_find_line(d: *Symbols, file: []const u8, line: u32, a: mem.Allocator, all: *List(u64)) DebugError!?u64 {
    if (d.pdb == null) return error.no_symbols;
    var spots: List(Spot) = .{};
    const outcome: DebugError!?u64 = finish: {
        const spot = (d.pdb.?.line_spots(file, line, a, &spots) catch break :finish error.no_symbols) orelse break :finish null;
        for (spots.items) |item| {
            if (addr_of(d, item.isect, item.off)) |addr| all.push(a, addr) catch break :finish error.out_of_memory;
        }
        break :finish addr_of(d, spot.isect, spot.off);
    };
    spots.deinit(a);
    return outcome;
}

fn mem_callback(ctx: ?*anyopaque, addr: u64, buf: []u8) bool {
    const d: *Debugger = #ptr_from_int(*Debugger, #int_from_ptr(ctx.?));
    return mem_read(d, addr, buf);
}

pub fn os_stack(d: *Debugger, a: mem.Allocator, max: usize) DebugError![]StackFrame {
    // 读新出现的模块的异常表
    while (d.mods.items.len < d.module_bases.items.len) {
        const base = d.module_bases.items[d.mods.items.len];
        const m = unwind.Mem{ .ctx = d, .read = mem_callback };
        const loaded = unwind.load_module(d.a, m, base) orelse unwind.Module{ .base, .size = 0, .pdata = &.{} };
        d.mods.push(d.a, loaded) catch return error.out_of_memory;
    }
    var regs = os_regs(d) catch |err| return err;
    const m = unwind.Mem{ .ctx = d, .read = mem_callback };
    var out: List(StackFrame) = .{};
    const outcome: DebugError![]StackFrame = finish: {
        while (out.items.len < max) {
            out.push(a, .{ .pc = regs.rip, .rsp = regs.r[4], .rbp = regs.r[5] }) catch break :finish error.out_of_memory;
            if (out.items.len == max) break;
            if (!unwind.step(d.mods.items, m, &regs)) break;
        }
        break :finish out.to_owned_slice(a) catch break :finish error.out_of_memory;
    };
    if (outcome) |_| {} else |_| { out.deinit(a); }
    return outcome;
}

// CodeView 编号转成 CONTEXT 里从 RAX 开始的通用寄存器下标；子寄存器读取低位。
fn cv_register(code: u16) ?usize {
    if (code >= 1 and code <= 4) return code - 1;
    if (code >= 9 and code <= 24) return (code - 9) % 8;
    const legacy = [_]usize{ 6, 7, 5, 4, 0, 3, 1, 2, 6, 7, 5, 4 };
    if (code >= 324 and code < 336) return legacy[code - 324];
    if (code >= 336 and code < 368) return 8 + (code - 336) % 8;
    return null;
}

pub fn os_locals(d: *Debugger, s: *Symbols, out: mem.Allocator, pc_now: u64, rsp: u64, rbp: u64, current: bool, site: usize) DebugError![]LocalValue {
    if (s.image == null or s.pdb == null) return error.no_symbols;
    if (pc_now < s.base or pc_now - s.base > 0xffffffff) return error.not_found;
    const spot = s.image.?.locate(#trunc(u32, pc_now - s.base)) orelse return error.not_found;
    const db = &s.pdb.?;
    const found = (db.locals_at(out, spot.isect, spot.off, site) catch return error.no_symbols) orelse return error.not_found;
    var vals: List(LocalValue) = .{};
    var regs: ?unwind.Regs = null;
    for (found.items) |l| {
        const info = db.type_info(out, l.type_index) catch return error.no_symbols;
        // 闭包捕获的外部变量在 CodeView 中是引用。后续显示、字段展开和表达式都使用实际地址。
        const ref = info.is_reference and info.size == 8;
        const index = if (ref) info.target else l.type_index;
        const ti = if (ref) db.type_info(out, index) catch return error.no_symbols else info;
        if (l.reg) |code| {
            if (!current) continue; // 外层帧里易失寄存器的旧值不可恢复
            const ri = cv_register(code) orelse continue;
            if (regs == null) regs = os_regs(d) catch |err| return err;
            const bits = regs.?.r[ri];
            if (ref and bits == 0) continue;
            const value = if (ref) read_value(d, s, out, l.name, l.is_param, bits, ti, index) else register_value(d, s, out, l.name, l.is_param, ti, index, bits) orelse continue;
            vals.push(out, value) catch return error.out_of_memory;
            continue;
        }
        var base: u64 = 0;
        if (l.base_reg) |code| {
            if (code < 328 or code >= 344) continue; // 地址只接受 64 位通用寄存器
            const ri = cv_register(code) orelse continue;
            if (ri == 4) {
                base = rsp;
            } else if (ri == 5) {
                base = rbp;
            } else {
                if (!current) continue;
                if (regs == null) regs = os_regs(d) catch |err| return err;
                base = regs.?.r[ri];
            }
        } else {
            const base_kind = if (l.is_param) found.param_base else found.local_base;
            base = switch (base_kind) {
                1 => rsp,
                2 => rbp,
                else => continue,
            };
        }
        const slot = local_address(d, base, l.offset, l.indirect) orelse continue;
        const addr = if (ref) local_address(d, slot, 0, 0) orelse continue else slot;
        vals.push(out, read_value(d, s, out, l.name, l.is_param, addr, ti, index)) catch return error.out_of_memory;
    }
    return vals.to_owned_slice(out) catch return error.out_of_memory;
}

pub fn os_type_info(d: *Symbols, out: mem.Allocator, ti: u32) DebugError!TypeInfo {
    if (d.pdb == null) return error.no_symbols;
    return d.pdb.?.type_info(out, ti) catch return error.no_symbols;
}

pub fn os_fields(d: *Symbols, out: mem.Allocator, ti: u32) DebugError![]Field {
    if (d.pdb == null) return error.no_symbols;
    return d.pdb.?.fields(out, ti) catch return error.no_symbols;
}

// 函数体的开头：函数入口之后的第一条行记录（跳过序言）
pub fn os_body_addr(d: *Symbols, entry: u64) DebugError!?u64 {
    if (d.pdb == null or d.image == null) return error.no_symbols;
    if (entry < d.base) return null;
    const spot = d.image.?.locate(#trunc(u32, entry - d.base)) orelse return null;
    const off = (d.pdb.?.next_row_after(spot.isect, spot.off) catch return error.no_symbols) orelse return null;
    return addr_of(d, spot.isect, off);
}

// 观察点：DR0～3 放地址，DR7 开这一个槽（本地启用位 2*slot、条件和长度在 16 + 4*slot 起的四位）
pub fn os_set_watch(d: *Debugger, w: Watch, on: bool) DebugError!void {
    for (d.thandles.items) |h| (set_watch_thread(d, w, on, h) catch |err| return err);
}

fn set_watch_thread(d: *Debugger, w: Watch, on: bool, h: isize) DebugError!void {
    var arena = mem.Arena.init(d.a);
    const failed_with: ?DebugError = finish: {
        const ctx = ctx_buf(arena.allocator()) catch |err| break :finish err;
        get_ctx(d, h, ctx) catch |err| break :finish err;
        const dr_at: usize = 0x48 + (if (w.slot < 4) w.slot as usize * 8 else 0); // Dr0..Dr3 在 0x48、0x50、0x58、0x60
        var dr7 = rd64(ctx, 0x70);
        const shift: u6 = #trunc(u6, 16 + 4 * w.slot as u32);
        dr7 &= ~((0xf as u64) << shift);
        dr7 &= ~((3 as u64) << #trunc(u6, 2 * w.slot as u32));
        if (on) {
            wr64(ctx, dr_at, w.addr);
            const rw: u64 = if (w.kind == .write) 1 else 3;
            const len: u64 = switch (w.len) {
                1 => 0,
                2 => 1,
                4 => 3,
                else => 2,
            };
            dr7 |= (rw | (len << 2)) << shift;
            dr7 |= (1 as u64) << #trunc(u6, 2 * w.slot as u32);
        }
        wr64(ctx, 0x70, dr7);
        if (SetThreadContext(h, ctx.ptr) == 0) break :finish error.system_error;
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}

// 单步异常：看 DR6 的低 4 位是不是某个观察点触发的；是的话清掉返回它的编号
fn watch_hit(d: *Debugger) ?u32 {
    if (d.watches.items.len == 0) return null;
    var arena = mem.Arena.init(d.a);
    const outcome: ?u32 = finish: {
        const ctx = ctx_buf(arena.allocator()) catch break :finish null;
        const h = thread_handle(d);
        get_ctx(d, h, ctx) catch break :finish null;
        const dr6 = rd64(ctx, 0x68);
        var found: ?u32 = null;
        for (d.watches.items) |w| {
            if ((dr6 >> w.slot) & 1 == 1) found = w.id;
        }
        if (found != null) {
            wr64(ctx, 0x68, 0);
            _ = SetThreadContext(h, ctx.ptr);
        }
        break :finish found;
    };
    arena.deinit();
    return outcome;
}
