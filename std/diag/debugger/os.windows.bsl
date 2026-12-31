// 调试器的系统部分：Windows（x64）。Win32 的调试 API；读写别的进程的内存用 ReadProcessMemory / WriteProcessMemory

import std.core.mem;
import std.core.text;
import std.core.text.ascii;
import ..sym.frame.{Frame, TypeInfo, Field, Signature};
import std.core.collections.{List, RawList};
import std.io.process;
import ..sym.unwind;
import ..sym.pe;
import ..sym.pdb.{Pdb, Spot};
import ..sym.symbolizer_os.{os_read_file};
import std.sys.win32;

extern fn CreatePipe(reader: *isize, writer: *isize, sa: ?*anyopaque, size: u32) i32;
extern fn SetHandleInformation(h: isize, mask: u32, flags: u32) i32;
extern fn InitializeProcThreadAttributeList(list: ?[*]u8, count: u32, flags: u32, size: *usize) i32;
extern fn UpdateProcThreadAttribute(
    list: [*]u8, flags: u32, attr: usize, value: *isize, size: usize, prev: ?*anyopaque, ret: ?*anyopaque
) i32;
extern fn DeleteProcThreadAttributeList(list: [*]u8) void;
extern fn CreateProcessW(
    app: ?[*]const u16, cmd: [*]u16, pa: ?*anyopaque, ta: ?*anyopaque, inherit: i32, flags: u32, env: ?*anyopaque,
    dir: ?[*]const u16, si: [*]u8, pi: [*]u8
) i32;
extern fn GetLastError() u32;
extern fn SuspendThread(h: isize) u32;
extern fn ResumeThread(h: isize) u32;
extern fn DebugBreakProcess(h: isize) i32;
extern fn DebugActiveProcess(pid: u32) i32;
extern fn WaitForSingleObject(h: isize, ms: u32) u32;
extern fn DebugActiveProcessStop(pid: u32) i32;
extern fn DebugSetProcessKillOnExit(on: i32) i32;
extern fn WaitForDebugEvent(ev: [*]u8, ms: u32) i32;
extern fn ContinueDebugEvent(pid: u32, tid: u32, status: u32) i32;
extern fn OpenThread(access: u32, inherit: i32, tid: u32) isize;
extern fn GetThreadContext(h: isize, ctx: [*]u8) i32;
extern fn SetThreadContext(h: isize, ctx: [*]const u8) i32;
extern fn ReadProcessMemory(proc: isize, addr: *const u8, buf: [*]u8, n: usize, got: *usize) i32;
extern fn WriteProcessMemory(proc: isize, addr: *u8, buf: [*]const u8, n: usize, wrote: *usize) i32;
extern fn FlushInstructionCache(proc: isize, addr: ?*const u8, n: usize) i32;
extern fn GetThreadId(h: isize) u32;
extern fn GetModuleHandleW(name: [*]const u16) ?*anyopaque;
extern fn GetProcAddress(m: *anyopaque, name: [*:0]const u8) ?*anyopaque;
extern fn QueryThreadCycleTime(h: isize, cycles: *u64) i32;
extern fn VirtualQueryEx(proc: isize, addr: usize, info: [*]u8, n: usize) usize;
extern fn OpenProcess(access: u32, inherit: i32, pid: u32) isize;
extern fn CreateToolhelp32Snapshot(flags: u32, pid: u32) isize;
extern fn Thread32First(snap: isize, e: [*]u8) i32;
extern fn Thread32Next(snap: isize, e: [*]u8) i32;
extern fn Module32FirstW(snap: isize, e: [*]u8) i32;
extern fn Module32NextW(snap: isize, e: [*]u8) i32;
extern fn QueryFullProcessImageNameW(h: isize, flags: u32, name: [*]u16, len: *u32) i32;
extern fn GetThreadTimes(h: isize, born: *u64, died: *u64, kernel: *u64, user: *u64) i32;
extern fn GetThreadDescription(h: isize, out: *?[*:0]u16) i32;
extern fn LocalFree(p: ?*anyopaque) ?*anyopaque;
extern fn TerminateProcess(h: isize, code: u32) i32;
extern fn CloseHandle(h: isize) i32;
extern fn GetFinalPathNameByHandleW(h: isize, out: [*]u16, n: u32, flags: u32) u32;
extern fn WideCharToMultiByte(
    cp: u32, flags: u32, src: [*]const u16, n: i32, dst: [*]u8, cap: i32, def: ?*anyopaque, used: ?*anyopaque
) i32;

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
    mem.write(u32, b[at..].ptr, v, .little);
}

fn wr64(b: []u8, at: usize, v: u64) void {
    mem.write(u64, b[at..].ptr, v, .little);
}

// UTF-16、以 0 结尾；给的是整段分配（mem.free 要原来的长度：以前给转换后的长度，路径里有非 ASCII 时放错长度）
fn wide(a: mem.Allocator, s: []const u8) ?[]u16 {
    const w = mem.alloc(a, u16, s.len + 1);
    _ = win32.wide_z(w, s) ?? {
        mem.free(a, w);
        return null;
    };
    return w;
}

// 命令行：带引号的程序路径 + 空格 + 参数
pub fn os_launch(d: *Debugger, exe: []const u8, args: []const u8, how: *const Launch) !void {
    const a = d.a;
    var cmd = List(u8).init(a);
    defer cmd.deinit();
    cmd.push('"');
    cmd.append_slice(exe);
    cmd.push('"');
    if (args.len != 0) {
        cmd.push(' ');
        cmd.append_slice(args);
    }
    const wcmd = wide(a, cmd.items) ?? return error.launch_failed;
    defer mem.free(a, wcmd);
    var si: [112]u8 = undefined; // STARTUPINFOEXW
    for *x in &si { x.* = 0; }
    wr32(&si, 0, 104);
    var pi: [24]u8 = undefined; // PROCESS_INFORMATION
    var writer: isize = 0; // 这两头是给子进程的，起完它我们这边就关
    var in_reader: isize = 0;
    defer {
        if (writer != 0) _ = CloseHandle(writer);
        if (in_reader != 0) _ = CloseHandle(in_reader);
    }
    var inherited: [2]isize = .{ 0, 0 };
    var attrs: ?[]u8 = null; // 初始化过的属性表：出去时删掉、放掉
    defer {
        if (attrs) |v| {
            DeleteProcThreadAttributeList(v.ptr);
            mem.free(a, v);
        }
    }
    var flags: u32 = 0x2; // DEBUG_ONLY_THIS_PROCESS
    if (d.capture) {
        var reader: isize = 0;
        if (CreatePipe(&reader, &writer, null, 0) == 0) return error.launch_failed;
        d.output = .{ .handle = reader as i64 };
        // 它的标准输入是另一条管道（send_input 往里写）：缓冲给 64 KB，它没在读时写这么多也不会卡住
        var in_writer: isize = 0;
        if (CreatePipe(&in_reader, &in_writer, null, 0x10000) == 0) return error.launch_failed;
        d.input = .{ .handle = in_writer as i64 };
        // 只许继承这两头：子进程不能读到 DAP 的输入，也不能把普通文本写进协议。
        if (SetHandleInformation(writer, 1, 1) == 0 or SetHandleInformation(in_reader, 1, 1) == 0)
            return error.launch_failed;
        var size: usize = 0;
        _ = InitializeProcThreadAttributeList(null, 1, 0, &size);
        const list = mem.alloc(a, u8, size);
        if (InitializeProcThreadAttributeList(list.ptr, 1, 0, &size) == 0) {
            mem.free(a, list);
            return error.launch_failed;
        }
        attrs = list; // 从这起由上面的 defer 删、放
        inherited = .{ writer, in_reader };
        if (UpdateProcThreadAttribute(list.ptr, 0, 0x20002, &inherited[0], 16, null, null) == 0)
            return error.launch_failed;
        wr32(&si, 0, 112);
        wr32(&si, 60, 0x100);
        wr64(&si, 80, #bit_cast(u64, in_reader));
        wr64(&si, 88, #bit_cast(u64, writer));
        wr64(&si, 96, #bit_cast(u64, writer));
        wr64(&si, 104, #int_from_ptr(list.ptr));
        flags |= 0x80000;
    }
    const dir: ?[]u16 = if (how.cwd.len == 0) null else wide(a, how.cwd) ?? return error.launch_failed;
    defer if (dir) |x| mem.free(a, x);
    var env: RawList(u16) = .{};
    defer env.deinit(a);
    if (how.env.len != 0) {
        process.env_block(a, how.env, &env) catch return error.launch_failed;
        flags |= 0x400; // CREATE_UNICODE_ENVIRONMENT
    }
    if (CreateProcessW(
        null, wcmd.ptr, null, null, if (d.capture) 1 else 0, flags,
        if (env.items.len == 0) null else env.items.ptr as *anyopaque,
        if (dir) |x| x.ptr else null, &si, &pi
    ) == 0)
        return error.launch_failed;
    d.process = #bit_cast(isize, rd64(&pi, 0));
    d.thread = #bit_cast(isize, rd64(&pi, 8));
    d.pid = rd32(&pi, 16);
    d.tid = rd32(&pi, 20);
    d.main_tid = d.tid;
    d.tids.push(d.a, d.tid);
    d.thandles.push(d.a, d.thread);
    // 第一个事件是进程建好（CREATE_PROCESS_DEBUG_INFO）：拿到映像的加载地址
    var ev: [176]u8 = undefined;
    while (true) {
        if (WaitForDebugEvent(&ev, 10000) == 0) return error.launch_failed;
        if (foreign(d, &ev)) continue;
        const code = rd32(&ev, 0);
        if (code == ev_create_process) {
            close_event_file(&ev);
            d.primary.base = rd64(&ev, 16 + 24); // lpBaseOfImage
            d.module_bases.push(a, d.primary.base);
            return; // 这个事件先不继续：第一次 resume 开头的 ContinueDebugEvent 就是继续它
        }
        _ = ContinueDebugEvent(d.pid, rd32(&ev, 8), dbg_continue);
    }
}

/// 附加：系统把已有的线程、装着的模块当成事件补发一遍，再在里面起一个线程撞一个断点——到那里就停住
pub fn os_attach(d: *Debugger, pid: u32) !void {
    d.process = OpenProcess(0x1f0fff, 0, pid); // 全部权限：读写内存、停线程
    if (d.process == 0) return if (GetLastError() == 5) error.access_denied else error.not_found;
    var w: [1024]u16 = undefined;
    var n: u32 = w.len as u32;
    var path: [3072]u8 = undefined;
    if (QueryFullProcessImageNameW(d.process, 0, &w, &n) != 0)
        if (narrow(w[0..n], &path)) |exe| os_load_symbols(&d.primary, exe) catch {}; // 没有符号也能看寄存器、反汇编
    if (DebugActiveProcess(pid) == 0) {
        d.done = true; // os_close 只关句柄
        // 已经退了、只是还有人拿着它的句柄（起它的那个还没收）：说没有这个进程，不说没权限
        return if (WaitForSingleObject(d.process, 0) == 0) error.not_found else error.access_denied;
    }
    _ = DebugSetProcessKillOnExit(0); // 我们意外没了，它照样跑
    d.pid = pid;
    var ev: [176]u8 = undefined;
    while (true) {
        if (WaitForDebugEvent(&ev, 10000) == 0) return error.system_error;
        if (foreign(d, &ev)) continue;
        d.tid = rd32(&ev, 8);
        if (rd32(&ev, 0) == ev_create_process) break;
        _ = ContinueDebugEvent(d.pid, d.tid, dbg_continue);
    }
    close_event_file(&ev);
    d.main_tid = d.tid;
    d.tids.push(d.a, d.tid);
    d.thandles.push(d.a, #bit_cast(isize, rd64(&ev, 16 + 16))); // 归系统，不用关
    d.primary.base = rd64(&ev, 16 + 24);
    var peb: [8]u8 = undefined;
    if (mem_read(d, rd64(&ev, 16 + 40) + 0x60, &peb)) d.peb = rd64(&peb, 0);
    d.module_bases.push(d.a, d.primary.base);
    #atomic_store(&d.interrupt_pending, 1, .release);
    d.loader_pending = true; // 附加得早、加载器还没走完时，它看到有调试器了自己也撞一个：和我们要的那个谁先到不一定
    while (true) {
        const status: u32 = if (d.pending_exception) dbg_not_handled else dbg_continue; // 先到了它自己的异常：还给它
        d.pending_exception = false;
        switch (try wait_for(d, status)) {
            .paused => return, // 初始断点可能还没来（loader_pending 留着）：来了照 initializing 认
            .exited => return error.not_found,
            else => {}
        }
    }
}

// 放手：断点、观察点、单步的标志都拿掉，撞上了还没报的退回去重跑那条指令，然后它就和没附加过一样接着跑。
// 漏下一个，放开以后那个异常没有人接，程序就崩了
fn let_go(d: *Debugger) void {
    for *b in d.bps.items { os_remove(d, b); }
    for h in d.thandles.items {
        for w in d.watches.items { set_watch_thread(d, w, false, h) catch {}; }
        stop_stepping(d, h) catch {}; // 正越过断点时别的线程先撞上了、停在那边的：它这一步还没走
    }
    release_peers(d);
    _ = ContinueDebugEvent(d.pid, answer_to(d), if (d.pending_exception) dbg_not_handled else dbg_continue);
    var ev: [176]u8 = undefined;
    var left: u32 = 20;
    while (true) {
        if (WaitForDebugEvent(&ev, 15) == 0) { // 撞上了的那一下可能还在去报的路上：没有线程停在断点那里了才算完
            left -= 1;
            if (left == 0 or !at_removed(d)) break;
            continue;
        }
        if (foreign(d, &ev)) continue;
        const code = rd32(&ev, 0);
        d.tid = rd32(&ev, 8);
        if (code == 6 or code == ev_create_process) close_event_file(&ev);
        var status = dbg_continue;
        if (code == ev_exception) {
            const addr = rd64(&ev, 16 + 16);
            const what = rd32(&ev, 16);
            if (what == exc_breakpoint and bp_at(d, addr) != null) set_rip(d, thread_handle(d), addr, null) catch {}
            else if (what != exc_single_step) status = dbg_not_handled;
        }
        _ = ContinueDebugEvent(d.pid, d.tid, status);
        if (code == ev_exit_process) break;
    }
    _ = DebugActiveProcessStop(d.pid);
    _ = DebugSetProcessKillOnExit(1); // 是这个线程的设置：还原，之后 launch 起的照旧跟着调试器走
}

// 进程还在初始化（加载器没走完）：进程环境块的 CrossProcessFlags 里 ProcessInitializing 那一位。初始断点就在这当中，那时一定是 1；
// 附加的时候看不准：太早了还没置上
fn initializing(d: *Debugger) bool {
    var flags: [4]u8 = undefined;
    return mem_read(d, d.peb + 0x50, &flags) and rd32(&flags, 0) & 2 != 0;
}

// ntdll 的 DbgBreakPoint：一条 int3。每个进程里都在同一个地址
fn break_in() u64 {
    const ntdll = [_]u16{ 'n', 't', 'd', 'l', 'l', 0 };
    return #int_from_ptr(GetProcAddress(GetModuleHandleW(&ntdll) ?? return 0, "DbgBreakPoint"));
}

// 有没有线程停在拿掉的断点上，或者刚越过它的那一个字节（int3 已经执行了、异常还没报）
fn at_removed(d: *Debugger) bool {
    var arena = mem.Arena.init(d.a);
    defer arena.deinit();
    const ctx = ctx_buf(arena.allocator()) catch return false;
    for h in d.thandles.items {
        if (SuspendThread(h) == 0xffffffff) continue; // 退了
        defer _ = ResumeThread(h);
        get_ctx(d, h, ctx) catch continue;
        const at = rd64(ctx, 0xf8);
        if (bp_at(d, at) != null or bp_at(d, at -% 1) != null) return true;
    }
    return false;
}

fn stop_stepping(d: *Debugger, h: isize) !void {
    var arena = mem.Arena.init(d.a);
    defer arena.deinit();
    const ctx = try ctx_buf(arena.allocator());
    try get_ctx(d, h, ctx);
    if (rd32(ctx, 0x44) & 0x100 != 0) try set_rip(d, h, rd64(ctx, 0xf8), false);
}

// 继续时应答哪个线程的事件
fn answer_to(d: *Debugger) u32 {
    const tid = if (d.reply_tid != 0) d.reply_tid else d.tid;
    d.reply_tid = 0;
    return tid;
}

// 调试事件是按线程收的：这个线程上一个会话结束时，被它结束的进程的退出事件可能还没到（收的时候只等两秒，机器忙时
// 等不到），下一个会话一等就先收到它——以前算到了新会话头上，没跑的程序就“退出了”（2026-12-23 全测里出过一次）。
// 别的进程的事件替它继续掉，不算数。所以一个线程上一次只能有一个被调的进程在跑
fn foreign(d: *Debugger, ev: []const u8) bool {
    const pid = rd32(ev, 4);
    if (pid == d.pid) return false;
    const code = rd32(ev, 0);
    if (code == 6 or code == ev_create_process) close_event_file(ev);
    _ = ContinueDebugEvent(pid, rd32(ev, 8), dbg_continue);
    return true;
}

// CREATE_PROCESS 和 LOAD_DLL 里的文件句柄归调试器，继续事件不会自动关掉它们。
fn close_event_file(ev: []const u8) void {
    const file = #bit_cast(isize, rd64(ev, 16));
    if (file != 0 and file != -1) _ = CloseHandle(file);
}

pub fn os_close(d: *Debugger) void {
    if (d.process == 0) return;
    if (d.attached) {
        if (!d.done) let_go(d);
        _ = CloseHandle(d.process);
        d.process = 0;
        return;
    }
    if (!d.done) {
        _ = TerminateProcess(d.process, 1);
        _ = ContinueDebugEvent(d.pid, if (d.reply_tid != 0) d.reply_tid else d.event_tid, dbg_continue);
        // 把剩下的事件收掉（进程退出的事件）
        var ev: [176]u8 = undefined;
        while (WaitForDebugEvent(&ev, 2000) != 0) {
            if (foreign(d, &ev)) continue;
            const code = rd32(&ev, 0);
            if (code == 6 or code == ev_create_process) close_event_file(&ev);
            _ = ContinueDebugEvent(rd32(&ev, 4), rd32(&ev, 8), dbg_continue);
            if (code == ev_exit_process) break;
        }
    }
    if (d.thread != 0) _ = CloseHandle(d.thread);
    if (d.thread == 0) { for h in d.thandles.items { _ = CloseHandle(h); } } // 观察时一个个开的
    _ = CloseHandle(d.process);
    d.process = 0;
}

fn mem_read(d: *Debugger, addr: u64, buf: []u8) bool {
    if (d.dump) |x| return x.read(addr, buf);
    var got: usize = 0;
    return ReadProcessMemory(d.process, #ptr_from_int(*const u8, addr as usize), buf.ptr, buf.len, &got) != 0
        and got == buf.len;
}

fn mem_write(d: *Debugger, addr: u64, buf: []const u8) bool {
    var wrote: usize = 0;
    const ok = WriteProcessMemory(d.process, #ptr_from_int(*u8, addr as usize), buf.ptr, buf.len, &wrote) != 0
        and wrote == buf.len;
    _ = FlushInstructionCache(d.process, #ptr_from_int(*const u8, addr as usize), buf.len);
    return ok;
}

pub fn os_insert(d: *Debugger, bp: *Breakpoint) !void {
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

fn ctx_buf(a: mem.Allocator) ![]u8 {
    const raw = mem.alloc(a, u8, context_size + 16);
    const off = (16 - (#int_from_ptr(raw.ptr) & 15)) & 15;
    return raw[off .. off + context_size];
}

fn get_ctx(d: *Debugger, h: isize, ctx: []u8) !void {
    if (d.dump) |x| {
        for *t in x.threads {
            if (t.id != d.tid or t.context.len < ctx.len) continue;
            mem.copy(ctx, t.context[0..ctx.len]);
            return;
        }
        return error.not_found;
    }
    wr32(ctx, 0x30, ctx_all);
    if (GetThreadContext(h, ctx.ptr) == 0) return error.system_error;
}

// 停下的线程的句柄（主线程用建进程时的，别的线程现开）
fn thread_handle(d: *Debugger) isize {
    for t, i in d.tids.items, [0..) {
        if (t == d.tid) return d.thandles.items[i];
    }
    return d.thread;
}

pub fn os_reg(d: *Debugger, r: Reg) !u64 {
    var arena = mem.Arena.init(d.a);
    defer arena.deinit();
    const ctx = try ctx_buf(arena.allocator());
    const h = thread_handle(d);
    try get_ctx(d, h, ctx);
    const outcome: !u64 = switch (r) {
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
    return outcome;
}

pub fn os_mem_read(d: *Debugger, addr: u64, buf: []u8) bool {
    return mem_read(d, addr, buf);
}

// 当前线程的寄存器（展开栈的起点）
pub fn os_regs(d: *Debugger) !unwind.Regs {
    var arena = mem.Arena.init(d.a);
    defer arena.deinit();
    const ctx = try ctx_buf(arena.allocator());
    try get_ctx(d, thread_handle(d), ctx);
    var r = unwind.Regs.init();
    r.rip = rd64(ctx, 0xf8);
    // CONTEXT 里 rax 起依次是 rax rcx rdx rbx rsp rbp rsi rdi r8…r15（0x78 起每个 8 字节），正好是硬件编号的顺序
    for i in [0..16) { r.r[i] = rd64(ctx, 0x78 + i * 8); }
    return r;
}

pub fn os_read(d: *Debugger, a: mem.Allocator, addr: u64, n: usize) ![]u8 {
    const buf = mem.alloc(a, u8, n);
    errdefer mem.free(a, buf);
    if (!mem_read(d, addr, buf)) {
        return error.system_error;
    }
    return buf;
}

// 改线程的 RIP 和 EFlags 的单步位
fn set_rip(d: *Debugger, h: isize, rip: u64, trap: ?bool) !void {
    var arena = mem.Arena.init(d.a);
    defer arena.deinit();
    const ctx = try ctx_buf(arena.allocator());
    try get_ctx(d, h, ctx);
    wr64(ctx, 0xf8, rip);
    if (trap != null) {
        const fl = rd32(ctx, 0x44);
        wr32(ctx, 0x44, if (trap) fl | 0x100 else fl & ~(0x100 as u32));
    }
    if (SetThreadContext(h, ctx.ptr) == 0) return error.system_error;
}

fn bp_at(d: *Debugger, addr: u64) ?usize {
    for b, i in d.bps.items, [0..) { if (b.addr == addr) return i; }
    return null;
}

pub fn os_interrupt(d: *Debugger) bool {
    return DebugBreakProcess(d.process) != 0;
}

// ContinueDebugEvent 会放行进程里所有线程。越过 int3 时，其他线程必须等到恢复断点后才能继续。
fn park_thread(d: *Debugger, id: u32, h: isize) !void {
    d.parked.push(d.a, id);
    if (SuspendThread(h) == 0xffffffff) {
        const last = GetLastError();
        d.parked.pop();
        // 调试事件给的句柄自带挂起权限。线程已进入退出流程、EXIT_THREAD 还在排队时系统也会报拒绝访问。
        if (last == 5) return;
        return error.system_error;
    }
}

fn release_peers(d: *Debugger) void {
    while (d.parked.pop()) |id| {
        for t, i in d.tids.items, [0..) {
            if (id == t) _ = ResumeThread(d.thandles.items[i]);
        }
    }
}

// 继续（single 为真时只走一条指令）直到有要告诉调用方的事件
pub fn os_resume(d: *Debugger, single: bool) !Event {
    if (d.done) return error.bad_state;
    var status: u32 = if (d.pending_exception) dbg_not_handled else dbg_continue;
    d.pending_exception = false;
    // 停在断点的地址上：先拿掉 int3 单步越过它，再插回去，然后才是真正的继续
    var cur: ?usize = null; // 停着的断点现在在 bps 里的位置（中间可能删过别的断点、下标变了：按地址找）
    if (d.at_bp) |stopped| {
        for b, i in d.bps.items, [0..) {
            if (b.addr == stopped) cur = i;
        }
    }
    d.at_bp = null;
    if (cur) |idx| {
        const bp = &d.bps.items[idx];
        os_remove(d, bp);
        try set_rip(d, thread_handle(d), bp.addr, true);
        d.stepping_over = bp.addr;
        const ev = try step_alone(d, status);

        status = dbg_continue;
        if (d.stepping_over) |_| {} // wait_for 里处理了单步异常、重新插回
        if (single) return ev;
        switch (ev) {
            .stepped => {},
            else => return ev,
        }
    } else if (single) {
        try set_rip(d, thread_handle(d), try os_reg(d, .rip), true);
        return try wait_for(d, status);
    }
    return try wait_for(d, status);
}

// 只让停着的线程走：别的线程先停住（单步越过断点时它们不能跑过那个拿掉了 int3 的地址），等到事件再放开
fn step_alone(d: *Debugger, status: u32) !Event {
    defer release_peers(d);
    for t, i in d.tids.items, [0..) {
        if (t != d.tid) try park_thread(d, t, d.thandles.items[i]);
    }
    return wait_for(d, status);
}

// 继续进程、等下一个事件；返回要报告的，中途的无关事件（加载 DLL、起线程、系统的第一个断点）自己处理掉
fn wait_for(d: *Debugger, first_status: u32) !Event {
    var status = first_status;
    var ev: [176]u8 = undefined;
    var loader_bp_seen = true; // 第一次 resume 时系统会先给一个断点（进程入口前），第一次遇到的当它是
    if (d.loader_pending) loader_bp_seen = false;
    while (true) {
        if (ContinueDebugEvent(d.pid, answer_to(d), status) == 0) return error.system_error;
        status = dbg_continue;
        while (true) {
            if (WaitForDebugEvent(&ev, 0xffffffff) == 0) return error.system_error;
            if (!foreign(d, &ev)) break;
        }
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
                    // 我们要的：系统为了暂停、附加在里面起的线程撞的。刚起来时和初始断点谁先到不一定，照地址分
                    const called_in = addr == break_in() and #atomic_load(&d.interrupt_pending, .acquire) != 0;
                    // 系统的初始断点。附加上去的不一定有：附加得早才撞得到
                    if (!loader_bp_seen
                            and bp_at(d, addr) == null
                            and !called_in
                            and (!d.attached or initializing(d))) {
                        loader_bp_seen = true;
                        d.loader_pending = false;
                        continue;
                    }
                    if (bp_at(d, addr)) |i| {
                        const bp = &d.bps.items[i];
                        os_remove(d, bp);
                        try set_rip(d, thread_handle(d), bp.addr, null);
                        d.at_bp = bp.addr;
                        return .{ .breakpoint = bp.id };
                    }
                    if (called_in and #atomic_rmw(&d.interrupt_pending, .xchg, 0, .acq_rel) != 0) {
                        // 这是系统为了暂停在里面起的线程，栈上没有它自己的代码：换到主线程，看得到、能单步
                        if (d.tid != d.main_tid and d.tids.items.contains(d.main_tid)) {
                            d.reply_tid = d.tid;
                            d.tid = d.main_tid;
                        }
                        return .paused;
                    }
                    // 程序自己的 int3（#breakpoint、断言、panic）已停过，继续时由调试器确认。
                    // 同一异常码也能由 RaiseException 发出，不能吞掉程序自己的异常处理。
                    var op: [1]u8 = undefined;
                    d.pending_exception = !(first_chance and mem_read(d, addr, &op) and op[0] == 0xcc);
                    return .{ .exception = .{ .code, .address = addr, .first_chance } };
                }
                if (code == exc_single_step) {
                    if (d.stepping_over) |stopped| { // 越过断点：插回去
                        d.stepping_over = null;
                        for *b in d.bps.items {
                            if (b.addr == stopped) (try os_insert(d, b));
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
                d.tids.push(d.a, tid);
                d.thandles.push(d.a, #bit_cast(isize, rd64(&ev, 16)));
                if (d.stepping_over != null) (try park_thread(d, tid, d.thandles.items[^1]));
                const was = d.tid;
                d.tid = tid;
                for w in d.watches.items { set_watch_thread(d, w, true, d.thandles.items[^1]) catch {}; } // 新线程也要盯着
                d.tid = was;
            },
            4 => { // EXIT_THREAD
                const tid = rd32(&ev, 8);
                for t, i in d.tids.items, [0..) {
                    if (t == tid) {
                        d.tids.swap_remove(i);
                        d.thandles.swap_remove(i);
                        break;
                    }
                }
            },
            6 => { // LOAD_DLL_DEBUG_INFO：lpBaseOfDll
                const base = rd64(&ev, 24);
                d.module_bases.push(d.a, base);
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
    add_library(d, narrow(buf[0 .. n as usize], &path) ?? return, base);
}

fn narrow(w: []const u16, out: []u8) ?[]u8 {
    const n = WideCharToMultiByte(65001, 0, w.ptr, w.len as i32, out.ptr, out.len as i32, null, null);
    return if (n <= 0) null else out[0 .. n as usize];
}

// 有配套符号的 DLL 记下来；没有的（系统库）只用它的异常表展开栈
fn add_library(d: *Debugger, path: []const u8, base: u64) void {
    const a = mem.c_allocator();
    const lib = mem.create(a, Symbols);
    lib.* = .{ .a, .base, .lo = base, .hi = base };
    os_load_symbols(lib, path) catch {
        lib.deinit();
        mem.destroy(a, lib);
        return;
    };
    for s in lib.image.!.sections { lib.hi = #max(lib.hi, base + s.rva + #max(s.vsize, s.raw_size)); }
    d.libraries.push(d.a, lib);
}

fn unload_dll(d: *Debugger, base: u64) void {
    for b, i in d.module_bases.items, [0..) {
        if (b != base) continue;
        d.module_bases.remove(i);
        if (i < d.mods.items.len) {
            var m = d.mods.remove(i);
            m.deinit(d.a);
        }
        break;
    }
    for lib, i in d.libraries.items, [0..) {
        if (lib.base != base) continue;
        d.forget_range(lib.lo, lib.hi);
        d.libraries.swap_remove(i);
        const a = lib.a;
        lib.deinit();
        mem.destroy(a, lib);
        break;
    }
}

// ---------------------------------------------------------------- 符号（PDB）和栈

pub fn os_load_symbols(d: *Symbols, exe: []const u8) !void {
    const a = d.a;
    const bytes = os_read_file(a, exe) ?? return error.launch_failed;
    d.files.push(a, bytes);
    d.image = pe.parse(a, bytes) catch return error.launch_failed;
    if (!d.image.has_pdb) return error.no_symbols;
    const pdb_bytes = os_read_file(a, d.image.pdb_path) ?? return error.no_symbols;
    d.files.push(a, pdb_bytes);
    d.pdb = Pdb.open(a, pdb_bytes) catch return error.no_symbols;
    // 同名的旧 PDB 会给出另一次构建的地址，绝不能据此改写断点。
    if (d.pdb.age != d.image.age) return error.no_symbols;
    for i in [0..16) { if (d.pdb.guid[i] != d.image.guid[i]) return error.no_symbols; }
}

pub fn os_locations(d: *Symbols, out: mem.Allocator, addr: u64, frames: *RawList(Frame)) bool {
    if (d.image == null or d.pdb == null) return false;
    const img = &d.image.!;
    const db = &d.pdb.!;
    if (addr < d.base or addr - d.base > 0xffffffff) return false;
    const spot = img.locate(#trunc(u32, addr - d.base)) ?? return false;
    return db.lookup_frames(out, spot.isect, spot.off, frames) catch false;
}

fn addr_of(d: *Symbols, isect: u16, off: u32) ?u64 {
    if (d.image == null) return null;
    const rva = d.image.rva_of(isect, off) ?? return null;
    return d.base + rva;
}

// 对得上这个名字的函数的入口（frame.name_match），都加进 all
pub fn os_find_functions(
    d: *Symbols, name: []const u8, a: mem.Allocator, all: *RawList(u64), inlined: ?*RawList(u64) = null
) !void {
    if (d.pdb == null) return error.no_symbols;
    var spots: RawList(Spot) = .{};
    defer spots.deinit(a);
    var sites: RawList(Spot) = .{};
    defer sites.deinit(a);
    d.pdb.functions_named(a, name, &spots, if (inlined != null) &sites else null) catch return error.no_symbols;
    for spot in spots.items { if (addr_of(d, spot.isect, spot.off)) |addr| all.push(a, addr); }
    for spot in sites.items { if (addr_of(d, spot.isect, spot.off)) |addr| inlined.!.push(a, addr); }
}

// 最后一段是 typed 开头的函数的名字
pub fn os_functions_like(
    d: *Symbols, a: mem.Allocator, typed: []const u8, most: usize, names: *RawList([]const u8)
) !void {
    if (d.pdb == null) return error.no_symbols;
    d.pdb.functions_like(a, typed, most, names) catch return error.no_symbols;
}

// 入口在 entry 的函数的签名；name 是找到它时用的名字（PDB 里按名字再走一遍，挑地址对得上的那个）
pub fn os_signature(d: *Symbols, out: mem.Allocator, name: []const u8, entry: u64) !?Signature {
    if (d.pdb == null) return error.no_symbols;
    var spots: RawList(Spot) = .{};
    defer spots.deinit(out);
    d.pdb.functions_named(out, name, &spots) catch return error.no_symbols;
    for spot in spots.items {
        const at = addr_of(d, spot.isect, spot.off) ?? continue;
        if (at == entry) return d.pdb.signature_at(out, spot) catch return error.no_symbols;
    }
    return null;
}

// 全局变量：地址（进程里的）和类型号
pub fn os_find_global(d: *Symbols, name: []const u8) !?DataAt {
    if (d.pdb == null) return error.no_symbols;
    const v = (d.pdb.find_global(name) catch return error.no_symbols) ?? return null;
    return .{ .address = addr_of(d, v.spot.isect, v.spot.off) ?? return null, .type_index = v.type_index };
}

pub fn os_find_line(d: *Symbols, file: []const u8, line: u32, a: mem.Allocator, all: *RawList(u64)) !?u64 {
    if (d.pdb == null) return error.no_symbols;
    var spots: RawList(Spot) = .{};
    defer spots.deinit(a);
    const spot = (d.pdb.line_spots(file, line, a, &spots) catch return error.no_symbols) ?? return null;
    for item in spots.items {
        if (addr_of(d, item.isect, item.off)) |addr| all.push(a, addr);
    }
    return addr_of(d, spot.isect, spot.off);
}

fn mem_callback(ctx: ?*anyopaque, addr: u64, buf: []u8) bool {
    const d: *Debugger = #ptr_from_int(*Debugger, #int_from_ptr(ctx.!));
    return unwind_read(d, addr, buf);
}

// ---------------------------------------------------------------- 从外面看一个正在跑的进程

/// 打开 pid：只读内存、看线程，不当它的调试器（关掉也不影响它）。没有符号的照样能展开栈
pub fn os_observe(d: *Debugger, pid: u32) !void {
    d.done = true; // os_close 时只关句柄，不结束它
    d.pid = pid;
    d.process = OpenProcess(0x0410, 0, pid); // VM_READ、QUERY_INFORMATION
    if (d.process == 0) return if (GetLastError() == 5) error.access_denied else error.not_found;
    try os_find_modules(d);
    if (d.module_bases.items.len == 0) return error.not_found;
}

/// 看着的进程里新装上的模块（刚起的程序还没装完，跑着跑着也会装 DLL）；卸掉的不管
pub fn os_find_modules(d: *Debugger) !void {
    if (d.dump != null) return;
    const snap = CreateToolhelp32Snapshot(0x18, d.pid); // 模块（64 位和 32 位的）
    if (snap == -1) return error.system_error;
    defer _ = CloseHandle(snap);
    var e: [0x438]u8 = undefined; // MODULEENTRY32W
    wr32(&e, 0, 0x438);
    var more = Module32FirstW(snap, &e) != 0;
    while (more) : (more = Module32NextW(snap, &e) != 0) {
        const base = rd64(&e, 24);
        if (d.module_bases.items.contains(base)) continue;
        var w: [260]u16 = undefined;
        var n: usize = 0;
        while (n < 260) : (n += 1) {
            w[n] = e[560 + 2 * n] as u16 | (e[561 + 2 * n] as u16) << 8;
            if (w[n] == 0) break;
        }
        var path: [1024]u8 = undefined;
        const name = narrow(w[0..n], &path);
        if (d.module_bases.items.len == 0) { // 第一个是程序自己；刚起时表还没建好，排在前面的可能是 ntdll：当还没起来，等一等再看
            const exe = name ?? return error.not_found;
            var now: [3072]u8 = undefined;
            const file = program_file(d.process, exe, &now) ?? return error.not_found;
            d.primary.base = base;
            os_load_symbols(&d.primary, file) catch {};
        } else if (name) |s| add_library(d, s, base);
        d.module_bases.push(d.a, base);
    }
}

// 模块表里的第一个 path 是进程 h 的程序文件时，给它现在的路径：跑着的时候文件被改了名、原来的名字下换上了新的一份
// （工具链升级就是这样换的），要读的是改了名的那个。不是程序文件（刚起时排在前面的 ntdll）是 null
fn program_file(h: isize, path: []const u8, buf: []u8) ?[]const u8 {
    var w: [1024]u16 = undefined;
    var n: u32 = w.len as u32;
    if (QueryFullProcessImageNameW(h, 0, &w, &n) == 0) return path; // 问不出来：照表里的第一个
    const own = narrow(w[0..n], buf) ?? return path;
    const a = own[(own.last_index_of("\\") ?? 0) ..];
    const b = path[(path.last_index_of("\\") ?? 0) ..];
    if (ascii.eql_ignore_case(a, b)) return path;
    return if (b.len > 4 and ascii.eql_ignore_case(b[b.len - 4 ..], ".dll")) null else own;
}

/// 看一份转储（d.dump 已经打开）：模块照它记的，磁盘上的文件还是当时那个才用它的符号
pub fn os_observe_dump(d: *Debugger) void {
    const x = d.dump ?? return;
    d.done = true;
    d.pid = x.pid;
    for *m, i in x.modules, [0..) {
        d.module_bases.push(d.a, m.base);
        if (!x.has_image(i)) continue;
        const path = text.from_utf16(d.a, m.name);
        defer mem.free(d.a, path);
        if (i != 0) {
            add_library(d, path, m.base);
            continue;
        }
        d.primary.base = m.base;
        os_load_symbols(&d.primary, path) catch {};
    }
}

// ntdll 的 NtGetNextThread(进程, 上一个线程, 权限, 属性, 标志, &下一个)：没有头文件，Vista 起一直在；mingw 默认不链 ntdll，按名字取
const NextThread = *fn (isize, isize, u32, u32, u32, *isize) i32;

fn next_thread_fn() ?NextThread {
    const ntdll = [_]u16{ 'n', 't', 'd', 'l', 'l', 0 };
    const p = GetProcAddress(GetModuleHandleW(&ntdll) ?? return null, "NtGetNextThread") ?? return null;
    return #bit_cast(NextThread, p);
}

/// 现在有哪些线程（重新数一遍）
pub fn os_list_threads(d: *Debugger) !void {
    for h in d.thandles.items { _ = CloseHandle(h); }
    d.thandles.clear();
    d.tids.clear();
    if (d.dump) |x| {
        for *t in x.threads { d.tids.push(d.a, t.id); d.thandles.push(d.a, 0); }
        return;
    }
    if (next_thread_fn()) |next| { // 只数这个进程的；Toolhelp 要把全系统的线程都拍一遍，机器忙时一次一百多毫秒（12-23 量的）
        var h: isize = 0;
        while (true) {
            var got: isize = 0;
            if (next(d.process, h, 0x4a, 0, 0, &got) != 0) return; // 挂起、取上下文、查询
            h = got;
            d.tids.push(d.a, GetThreadId(h));
            d.thandles.push(d.a, h);
        }
    }
    const snap = CreateToolhelp32Snapshot(0x4, 0);
    if (snap == -1) return error.system_error;
    defer _ = CloseHandle(snap);
    var e: [28]u8 = undefined; // THREADENTRY32
    wr32(&e, 0, 28);
    var more = Thread32First(snap, &e) != 0;
    while (more) : (more = Thread32Next(snap, &e) != 0) {
        if (rd32(&e, 12) != d.pid) continue;
        const h = OpenThread(0x4a, 0, rd32(&e, 8)); // 挂起、取上下文、查询
        if (h == 0) continue;
        d.tids.push(d.a, rd32(&e, 8));
        d.thandles.push(d.a, h);
    }
}

/// 停住、放开选中的线程（d.tid）；停着时只读它，别让它等
pub fn os_hold(d: *Debugger) bool {
    return d.dump != null or SuspendThread(thread_handle(d)) != 0xffffffff;
}

pub fn os_release(d: *Debugger) void {
    if (d.dump == null) _ = ResumeThread(thread_handle(d));
}

pub const os_busy_min: u64 = 100_000; // 时钟周期，几十微秒

/// 选中的线程一共用了多少（时钟周期）：两次一样就是中间没跑过
pub fn os_busy(d: *Debugger) ?u64 {
    var n: u64 = 0;
    return if (QueryThreadCycleTime(thread_handle(d), &n) != 0) n else null;
}

/// 从 sp 起把栈拷进 buf，给拷了多少（一次读跨出这段内存会整个失败：先问到哪为止）
pub fn os_copy_stack(d: *Debugger, sp: u64, buf: []u8) usize {
    var info: [48]u8 = undefined;
    if (VirtualQueryEx(d.process, sp as usize, &info, 48) != 48) return 0;
    const n = #min(rd64(&info, 0) + rd64(&info, 24) - sp, buf.len as u64) as usize;
    return if (mem_read(d, sp, buf[0..n])) n else 0;
}

/// 选中的线程用了多少秒处理器、叫什么（没起名是空的）
pub fn os_thread_info(d: *Debugger, a: mem.Allocator) ThreadInfo {
    if (d.dump) |x| {
        for *t in x.threads { if (t.id == d.tid) return .{ .tid = d.tid, .name = text.from_utf16(a, t.name) }; }
        return .{ .tid = d.tid };
    }
    const h = thread_handle(d);
    var born: u64 = 0;
    var died: u64 = 0;
    var kernel: u64 = 0;
    var user: u64 = 0;
    _ = GetThreadTimes(h, &born, &died, &kernel, &user);
    var out = ThreadInfo{ .tid = d.tid, .cpu = (kernel + user) as f64 / 1e7 };
    var name: ?[*:0]u16 = null;
    if (GetThreadDescription(h, &name) >= 0) {
        if (name) |p| {
            var n: usize = 0;
            while (p[n] != 0) n += 1;
            var buf: [512]u8 = undefined;
            if (narrow(p[0..#min(n, 128)], &buf)) |s| out.name = mem.dupe(a, u8, s);
            _ = LocalFree(p as *anyopaque);
        }
    }
    return out;
}

/// 展开栈要的模块表先读好：停住线程以后少做事
pub fn os_prepare(d: *Debugger) void {
    load_modules(d);
}

pub fn os_stack(d: *Debugger, a: mem.Allocator, max: usize) ![]StackFrame {
    return os_unwind(d, a, try os_frame(d), max);
}

// 从最里面那一层 top 起展开
pub fn os_unwind(d: *Debugger, a: mem.Allocator, top: StackFrame, max: usize) ![]StackFrame {
    load_modules(d);
    var regs = unwind.Regs{ .rip = top.pc, .r = top.regs };
    const m = unwind.Mem{ .ctx = d, .read = mem_callback };
    var out = List(StackFrame).init(a);
    while (out.items.len < max) {
        // 调用以后还在的：rbx、rsp、rbp、rsi、rdi、r12 … r15
        const known: u16 = if (out.items.len == 0) top.known else 0xf0f8;
        out.push(.{
            .pc = regs.rip,
            .rsp = regs.r[4],
            .rbp = regs.r[5],
            .regs = regs.r,
            .known,
            .past = out.items.len == 0 and top.past
        });
        if (out.items.len == max) break;
        if (!unwind.step(d.mods.items, m, &regs)) break;
    }
    return out.to_owned_slice();
}

// addr 所在的函数从哪到哪：照模块的异常表（.pdata），没有调试信息的 DLL 也有
pub fn os_function_range(d: *Debugger, addr: u64) ?[2]u64 {
    load_modules(d);
    for *m in d.mods.items {
        if (addr < m.base or addr - m.base >= m.size as u64) continue;
        const r = unwind.function_at(m, (addr - m.base) as u32) ?? break;
        return .{ m.base + r[0], m.base + r[1] };
    }
    // 不动栈、不调别人的（叶子函数）没有展开信息：照调试信息里写的
    const s = d.symbols(addr);
    if (s.image == null or s.pdb == null or addr < s.base or addr - s.base > 0xffffffff) return null;
    const spot = s.image.locate(#trunc(u32, addr - s.base)) ?? return null;
    const r = (s.pdb.function_at(spot.isect, spot.off) catch null) ?? return null;
    return .{ addr - (spot.off - r[0]), addr + (r[1] - spot.off) };
}

// 没有符号的地址：导出它的 DLL 和函数名
pub fn os_export_name(d: *Debugger, out: mem.Allocator, addr: u64) ?[]const u8 {
    load_modules(d);
    for *m in d.mods.items {
        if (addr < m.base or addr - m.base >= m.size as u64) continue;
        return unwind.export_name(out, .{ .ctx = d, .read = mem_callback }, m.base, addr);
    }
    return null;
}

// 读新出现的模块的异常表
fn load_modules(d: *Debugger) void {
    while (d.mods.items.len < d.module_bases.items.len) {
        const base = d.module_bases.items[d.mods.items.len];
        const m = unwind.Mem{ .ctx = d, .read = mem_callback };
        d.mods.push(d.a, unwind.load_module(d.a, m, base) ?? unwind.Module{ .base, .size = 0, .pdata = &.{} });
    }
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

fn holds(frame: *const StackFrame, i: usize) bool {
    return frame.known >> #trunc(u4, i) & 1 != 0;
}

// 选中的线程最里面那一层
pub fn os_frame(d: *Debugger) !StackFrame {
    const regs = try os_regs(d);
    return .{ .pc = regs.rip, .rsp = regs.r[4], .rbp = regs.r[5], .regs = regs.r, .known = 0xffff };
}

/// pc 所在的函数里叫 name 的变量从哪一行起有值（现在还没走到那里）；没有是 null
pub fn os_local_line(d: *Debugger, s: *Symbols, out: mem.Allocator, pc: u64, name: []const u8) ?u32 {
    if (s.image == null or s.pdb == null or pc < s.base or pc - s.base > 0xffffffff) return null;
    const spot = s.image.locate(#trunc(u32, pc - s.base)) ?? return null;
    const from = (s.pdb.local_start(spot.isect, spot.off, name) catch return null) ?? return null;
    const loc = d.visible(out, addr_of(s, spot.isect, from) ?? return null) ?? return null;
    return loc.line;
}

pub fn os_locals(
    d: *Debugger, s: *Symbols, out: mem.Allocator, pc_now: u64, frame: *const StackFrame, site: usize
) ![]LocalValue {
    if (s.image == null or s.pdb == null) return error.no_symbols;
    if (pc_now < s.base or pc_now - s.base > 0xffffffff) return error.not_found;
    const spot = s.image.locate(#trunc(u32, pc_now - s.base)) ?? return error.not_found;
    const db = &s.pdb.!;
    const found = (db.locals_at(
        out, spot.isect, spot.off, site
    ) catch return error.no_symbols) ?? return error.not_found;
    var vals = List(LocalValue).init(out);
    for l in found.items {
        const info = db.type_info(out, l.type_index) catch return error.no_symbols;
        // 闭包捕获的外部变量在 CodeView 中是引用。后续显示、字段展开和表达式都使用实际地址。
        const ref = info.is_reference and info.size == 8;
        const index = if (ref) info.target else l.type_index;
        const ti = if (ref) db.type_info(out, index) catch return error.no_symbols else info;
        const gone = lost_value(s, l.name, l.is_param, ti, index);
        if (l.lost) {
            vals.push(gone);
            continue;
        }
        if (l.halves[0]) |first| {
            const a = cv_register(first);
            const b = cv_register(l.halves[1].!);
            if (a == null or b == null or !holds(frame, a) or !holds(frame, b)) {
                vals.push(gone);
                continue;
            }
            vals.push(register_pair(d, s, out, l.name, l.is_param, ti, index, frame.regs[a], frame.regs[b]));
            continue;
        }
        if (l.reg) |code| {
            const ri = cv_register(code);
            if (ri == null or !holds(frame, ri)) { // 外层帧里易失寄存器的旧值不可恢复
                vals.push(gone);
                continue;
            }
            const bits = frame.regs[ri];
            if (ref and bits == 0) {
                vals.push(gone);
                continue;
            }
            const value = if (ref) read_value(d, s, out, l.name, l.is_param, bits, ti, index)
                else register_value(
                    d, s, out, l.name, l.is_param, ti, index, bits, if (frame.known == 0xffff) #trunc(u8, ri) else null
                );
            vals.push(value);
            continue;
        }
        var base: u64 = 0;
        if (l.base_reg) |code| {
            const ri = if (code < 328 or code >= 344) 16 else cv_register(code) ?? 16; // 地址只接受 64 位通用寄存器
            if (ri >= 16) {
                vals.push(gone);
                continue;
            } else if (ri == 4) {
                base = frame.rsp;
            } else if (ri == 5) {
                base = frame.rbp;
            } else {
                if (!holds(frame, ri)) {
                    vals.push(gone);
                    continue;
                }
                base = frame.regs[ri];
            }
        } else {
            const base_kind = if (l.is_param) found.param_base else found.local_base;
            base = switch (base_kind) {
                1 => frame.rsp,
                2 => frame.rbp,
                else => continue,
            };
        }
        const slot = local_address(d, base, l.offset, l.indirect);
        const addr = if (ref and slot != null) local_address(d, slot, 0, 0) else slot;
        vals.push(if (addr) |at| read_value(d, s, out, l.name, l.is_param, at, ti, index) else gone);
    }
    return vals.to_owned_slice();
}

pub fn os_type_info(d: *Symbols, out: mem.Allocator, ti: u32) !TypeInfo {
    if (d.pdb == null) return error.no_symbols;
    return d.pdb.type_info(out, ti) catch return error.no_symbols;
}

pub fn os_fields(d: *Symbols, out: mem.Allocator, ti: u32) ![]Field {
    if (d.pdb == null) return error.no_symbols;
    return d.pdb.fields(out, ti) catch return error.no_symbols;
}

// 枚举类型里值是 value 的成员叫什么；名字指着调试信息，不用拷
pub fn os_enum_name(d: *Symbols, ti: u32, value: u64) ?[]const u8 {
    if (d.pdb == null) return null;
    return d.pdb.enum_name(ti, value) catch null;
}

// 反过来：叫这个名字的成员的值
pub fn os_enum_value(d: *Symbols, ti: u32, name: []const u8) ?u64 {
    if (d.pdb == null) return null;
    return d.pdb.enum_value(ti, name) catch null;
}

// 函数体的开头：函数入口之后的第一条行记录（跳过序言）
pub fn os_body_addr(d: *Symbols, entry: u64) !?u64 {
    if (d.pdb == null or d.image == null) return error.no_symbols;
    if (entry < d.base) return null;
    const spot = d.image.locate(#trunc(u32, entry - d.base)) ?? return null;
    const off = (d.pdb.next_row_after(spot.isect, spot.off) catch return error.no_symbols) ?? return null;
    return addr_of(d, spot.isect, off);
}

// 观察点：DR0～3 放地址，DR7 开这一个槽（本地启用位 2*slot、条件和长度在 16 + 4*slot 起的四位）
pub fn os_set_watch(d: *Debugger, w: Watch, on: bool) !void {
    for h in d.thandles.items { (try set_watch_thread(d, w, on, h)); }
}

fn set_watch_thread(d: *Debugger, w: Watch, on: bool, h: isize) !void {
    var arena = mem.Arena.init(d.a);
    defer arena.deinit();
    const ctx = try ctx_buf(arena.allocator());
    try get_ctx(d, h, ctx);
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
    if (SetThreadContext(h, ctx.ptr) == 0) return error.system_error;
}

// 单步异常：看 DR6 的低 4 位是不是某个观察点触发的；是的话清掉返回它的编号
fn watch_hit(d: *Debugger) ?u32 {
    if (d.watches.items.len == 0) return null;
    var arena = mem.Arena.init(d.a);
    defer arena.deinit();
    const ctx = ctx_buf(arena.allocator()) catch return null;
    const h = thread_handle(d);
    get_ctx(d, h, ctx) catch return null;
    const dr6 = rd64(ctx, 0x68);
    var found: ?u32 = null;
    for w in d.watches.items {
        if ((dr6 >> w.slot) & 1 == 1) found = w.id;
    }
    if (found != null) {
        wr64(ctx, 0x68, 0);
        _ = SetThreadContext(h, ctx.ptr);
    }
    return found;
}

/// 下一条要执行的指令换成 addr（选中的线程）
pub fn os_set_pc(d: *Debugger, addr: u64) !void {
    if (d.dump != null) return error.read_only;
    return set_rip(d, thread_handle(d), addr, null);
}

// 改选中线程的一个通用寄存器（下标照 StackFrame.regs：CONTEXT 里 rax 起的先后）
pub fn os_set_reg(d: *Debugger, index: u8, value: u64) !void {
    if (d.dump != null or index >= 16) return error.read_only;
    var arena = mem.Arena.init(d.a);
    defer arena.deinit();
    const ctx = try ctx_buf(arena.allocator());
    const h = thread_handle(d);
    try get_ctx(d, h, ctx);
    wr64(ctx, 0x78 + index as usize * 8, value);
    if (SetThreadContext(h, ctx.ptr) == 0) return error.system_error;
}

// 改正在看的进程（observe 打开的）的几个字节：平时只开着读的权限，要写时另开
pub fn os_poke(d: *Debugger, addr: u64, bytes: []const u8) !void {
    if (d.dump != null) return error.unsupported;
    const h = OpenProcess(0x0028, 0, d.pid); // VM_OPERATION、VM_WRITE
    if (h == 0) return error.access_denied;
    defer _ = CloseHandle(h);
    var wrote: usize = 0;
    if (WriteProcessMemory(h, #ptr_from_int(*u8, addr as usize), bytes.ptr, bytes.len, &wrote) == 0)
        return error.access_denied;
}

// ---------------------------------------------------------------- 调用被调试程序里的函数（call.bsl）

/// 停着的线程的全部寄存器（含浮点），原样存起来、改几个、放回去。a 是区（给的那块是对齐过的一段，不单独还）
pub fn os_thread_state(d: *Debugger, a: mem.Allocator) ![]u8 {
    if (d.dump != null) return error.unsupported;
    const ctx = try ctx_buf(a);
    try get_ctx(d, thread_handle(d), ctx);
    return ctx;
}

pub fn os_set_thread_state(d: *Debugger, state: []const u8) !void {
    if (SetThreadContext(thread_handle(d), state.ptr) == 0) return error.system_error;
}

/// 寄存器在那一块里的位置（CONTEXT 的偏移）
pub fn os_state_at(r: CallReg) usize {
    return switch (r) {
        .rax => 0x78, .rcx => 0x80, .rdx => 0x88, .rsp => 0x98, .rsi => 0xa8, .rdi => 0xb0, .r8 => 0xb8, .r9 => 0xc0,
        .rip => 0xf8,
        .xmm0 => 0x1a0,
    };
}

/// 改成去调用以前这个系统还要动的：没有
pub fn os_state_for_call(state: []u8) void {
    _ = state;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.core.time;
import std.io;
import std.thread;

@inline(.never)
test fn lingering_marker(x: u32) u32 {
    return #black_box(x) + 1;
}

test "被调的目标 lingering marker fixture" {
    try #expect(lingering_marker(2) == 3);
}

test "调试器：这个线程上一个会话的进程退出得晚，它的事件不算到新会话头上（Windows）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const me = (try io.process.exe_path(a)).!;
    var old = try launch(a, me, "lingering marker fixture");
    defer old.deinit();
    _ = try old.break_function("lingering_marker");
    try #expect((try old.resume()) == .breakpoint);
    var d = try launch(a, me, "lingering marker fixture");
    defer d.deinit();
    const id = try d.break_function("lingering_marker");
    // 结束旧的、放它走，但不收它的退出事件：新会话下一次等事件时它已经在这个线程的队列里了
    // （os_close 等了两秒没等到、下一个会话都起来了它才到，就是这样）
    _ = TerminateProcess(old.process, 7);
    _ = ContinueDebugEvent(old.pid, old.event_tid, dbg_continue);
    old.done = true;
    thread.sleep(time.Duration.from_ms(300));
    const ev = try d.resume();
    if (ev == .exited) io.eprintln($"the new session saw 'exited with code {ev.exited}'");
    try #expect(ev == .breakpoint and ev.breakpoint == id);
}
