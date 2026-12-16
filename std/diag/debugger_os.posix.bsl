// Linux x86_64 的 ptrace 后端。Apple ARM64 选用 debugger_os.macos.bsl。
// 符号读 ELF 的 DWARF（sym/dwarf.bsl）；起程序用 fork + PTRACE_TRACEME + execv（关掉地址随机化）；断点是 int3；寄存器 PTRACE_GETREGS；内存读 /proc/<pid>/mem

import builtin;
import std.core.mem;
import std.core.fmt;
import std.io;
import std.core.collections.{List};
import std.sys.posix;
import .sym.frame.{Frame, TypeInfo, Field};
import .sym.unwind;
import .sym.elf;
import .sym.eh_frame;
import .sym.dwarf.{Dwarf};

extern fn dup2(fd: i32, target: i32) i32;
extern fn fork() i32;
extern fn execv(path: [*:0]const u8, argv: [*]const ?[*:0]const u8) i32;
extern fn waitpid(pid: i32, status: *i32, options: i32) i32;
// musl 没有独立的 tgkill 包装。系统调用号来自 x86_64 的 asm/unistd_64.h。
const supported_host = builtin.os == .linux and builtin.arch == "x86_64";
const sys_tgkill: isize = 234;
extern fn syscall(n: isize, ...) isize;
extern fn kill(pid: i32, sig: i32) i32;
extern fn _exit(code: i32) void;
extern fn setpgid(pid: i32, pgid: i32) i32;
extern fn ptrace(req: i32, ...) i64;
extern fn personality(p: u64) i32;
extern fn close(fd: i32) i32;
extern fn read(fd: i32, buf: [*]u8, n: usize) isize;

const pt_traceme: i32 = 0;
const pt_peek: i32 = 1;
const pt_poke: i32 = 4;
const pt_cont: i32 = 7;
const pt_kill: i32 = 8;
const pt_singlestep: i32 = 9;
const pt_peekuser: i32 = 3;
const pt_pokeuser: i32 = 6;
const pt_getregs: i32 = 12;
const pt_setregs: i32 = 13;
const pt_setoptions: i32 = 0x4200;
const pt_geteventmsg: i32 = 0x4201;
const wall: i32 = 0x40000000; // __WALL：等所有线程（克隆出来的也算）
const sigtrap: u32 = 5;

// user_regs_struct 里的下标（8 字节一个）
const r_rbp = 4;
const r_rbx = 5;
const r_rax = 10;
const r_rcx = 11;
const r_rdx = 12;
const r_rsi = 13;
const r_rdi = 14;
const r_rip = 16;
const r_eflags = 18;
const r_rsp = 19;

pub fn os_read_file(a: mem.Allocator, path: []const u8) ?[]u8 {
    if (posix.darwin) return null;
    const z = mem.alloc(a, u8, path.len + 1) catch return null;
    for (path, 0..) |c, i| z[i] = c;
    z[path.len] = 0;
    const fd = posix.open(z.ptr as [*:0]const u8, 0, 0);
    if (fd < 0) { mem.free(a, z); return null; };
    const size = posix.lseek(fd, 0, 2); // SEEK_END：普通文件一次分配、直接读进去；/proc 下问不出大小的按块追加
    if (size > 0 and size < (1 << 31)) {
        _ = posix.lseek(fd, 0, 0);
        const total = size as usize;
        const out = mem.alloc(a, u8, total) catch { _ = close(fd); mem.free(a, z); return null; };
        var at: usize = 0;
        while (at < total) {
            const n = read(fd, out[at..].ptr, total - at);
            if (n <= 0) break;
            at += n as usize;
        }
        if (at == total) { const exit_value = out; _ = close(fd); mem.free(a, z); return exit_value; };
        mem.free(a, out);
    }
    _ = posix.lseek(fd, 0, 0);
    var out: List(u8) = .{};
    const buf = mem.alloc(a, u8, 65536) catch { _ = close(fd); mem.free(a, z); return null; };
    const outcome: ?[]u8 = finish: {
        while (true) {
            const n = read(fd, buf.ptr, 65536);
            if (n < 0) {
                out.deinit(a);
                break :finish null;
            }
            if (n == 0) break;
            out.append_slice(a, buf[0 .. n as usize]) catch {
                out.deinit(a);
                break :finish null;
            };
        }
        break :finish out.to_owned_slice(a) catch null;
    };
    mem.free(a, buf);
    _ = close(fd);
    mem.free(a, z);
    return outcome;
}

pub fn os_load_symbols(d: *Symbols, exe: []const u8) DebugError!void {
    if (posix.darwin) return error.unsupported;
    const bytes = os_read_file(d.a, exe) orelse return error.launch_failed;
    d.files.push(d.a, bytes) catch return error.out_of_memory;
    const img = elf.parse(bytes) catch return error.launch_failed;
    const secs = img.dwarf_sections() catch return error.no_symbols;
    d.dwarf = Dwarf.open(d.a, secs) catch return error.no_symbols;
    d.elf_dyn = bytes.len > 17 and bytes[16] == 3; // ET_DYN（PIE）：加载偏移要看进程的映射
}

// 起程序：fork 出的子进程声明被跟踪、关地址随机化、execv；它在 exec 后收到 SIGTRAP 停下，父进程等到这一停
pub fn os_launch(d: *Debugger, exe: []const u8, args: []const u8) DebugError!void {
    if (!supported_host) return error.unsupported;
    const a = d.a;
    // launch 的字符串参数和 Windows 共用同一套引号规则；占位的程序名不参与普通参数的转义。
    var scratch = mem.Arena.init(a);
    const t = scratch.allocator();
    const line = fmt.alloc_print(t, $"_ {args}") catch { scratch.deinit(); return error.out_of_memory; };
    var parsed = io.process.split_command_line(t, line) catch { scratch.deinit(); return error.out_of_memory; };
    const path_z = dup_z(t, exe) orelse { parsed.deinit(t); scratch.deinit(); return error.out_of_memory; };
    const argv = mem.alloc(t, ?[*:0]const u8, parsed.list.len + 1) catch { parsed.deinit(t); scratch.deinit(); return error.out_of_memory; };
    argv[0] = path_z;
    for (parsed.list[1..], 1..) |arg, k| argv[k] = dup_z(t, arg) orelse { parsed.deinit(t); scratch.deinit(); return error.out_of_memory; };
    argv[parsed.list.len] = null;
    var fds: [2]i32 = .{ -1, -1 };
    if (d.capture) {
        if (posix.pipe_cloexec(&fds) != 0) { parsed.deinit(t); scratch.deinit(); return error.launch_failed; };
        d.output = .{ .handle = fds[0] as i64 };
    }
    const failed_with: ?DebugError = finish: {
        const pid = fork();
        if (pid < 0) break :finish error.launch_failed;
        if (pid == 0) { // 子进程：只调异步信号安全的函数
            if (d.capture) {
                const nul = posix.open("/dev/null", 0, 0);
                if (nul < 0 or dup2(nul, 0) < 0 or dup2(fds[1], 1) < 0 or dup2(fds[1], 2) < 0) _exit(127);
                _ = close(nul);
            }
            _ = setpgid(0, 0); // 自己一个进程组：之后按组等（waitpid(-组号)）只收这个被调试程序的各个线程的事件，不会和同一个进程里别的调试器抢
            _ = ptrace(pt_traceme, 0, 0, 0);
            _ = personality(0x0040000); // ADDR_NO_RANDOMIZE
            _ = execv(path_z, argv.ptr);
            _exit(127);
        }
        d.pid = pid as u32;
        d.tid = d.pid;
        d.main_tid = d.pid;
        var status: i32 = 0;
        if (waitpid(pid, &status, 0) != pid or (status & 0xff) != 0x7f) break :finish error.launch_failed; // 要停在 exec 后
        _ = ptrace(pt_setoptions, pid, 0, 0x100000 | 0x8); // PTRACE_O_EXITKILL：调试器没了子进程跟着死；PTRACE_O_TRACECLONE：新线程也被跟踪
        d.tids.push(a, d.pid) catch break :finish error.out_of_memory;
        // /proc/<pid>/mem 读内存
        const mp = mem_path(a, d.pid) orelse break :finish error.out_of_memory;
        d.mem_fd = posix.open(mp, 2, 0); // O_RDWR
        if (d.mem_fd < 0) d.mem_fd = posix.open(mp, 0, 0);
        if (d.mem_fd < 0) break :finish error.launch_failed;
        d.primary.base = if (d.primary.elf_dyn) (main_map_base(a, d.pid, exe) catch |err| break :finish err) else 0;
        break :finish null;
    };
    if (fds[1] >= 0) _ = close(fds[1]);
    parsed.deinit(t);
    scratch.deinit();
    if (failed_with) |failure| return failure;
}

fn dup_z(a: mem.Allocator, s: []const u8) ?[*:0]const u8 {
    const z = mem.alloc(a, u8, s.len + 1) catch return null;
    for (s, 0..) |c, i| z[i] = c;
    z[s.len] = 0;
    return z.ptr as [*:0]const u8;
}

fn mem_path(a: mem.Allocator, pid: u32) ?[*:0]const u8 {
    var buf: List(u8) = .{};
    const outcome: ?[*:0]const u8 = finish: {
        buf.append_slice(a, "/proc/") catch break :finish null;
        push_num(&buf, a, pid) catch break :finish null;
        buf.append_slice(a, "/mem") catch break :finish null;
        break :finish dup_z(a, buf.items);
    };
    buf.deinit(a);
    return outcome;
}

fn push_num(buf: *List(u8), a: mem.Allocator, v: u32) anyerror!void {
    var tmp: [10]u8 = undefined;
    var n: usize = 0;
    var x = v;
    if (x == 0) {
        tmp[0] = '0';
        n = 1;
    }
    while (x != 0) : (x /= 10) {
        tmp[n] = #trunc(u8, '0' + x % 10);
        n += 1;
    }
    while (n > 0) {
        n -= 1;
        buf.push(a, tmp[n]) catch return error.out_of_memory;
    }
}

// PIE 的加载地址：/proc/<pid>/maps 里这个可执行文件偏移 0 的那一行的起始地址（取最小的）
fn main_map_base(a: mem.Allocator, pid: u32, exe: []const u8) DebugError!u64 {
    var p: List(u8) = .{};
    p.append_slice(a, "/proc/") catch { p.deinit(a); return error.out_of_memory; };
    push_num(&p, a, pid) catch { p.deinit(a); return error.out_of_memory; };
    p.append_slice(a, "/maps") catch { p.deinit(a); return error.out_of_memory; };
    const maps = os_read_file(a, p.items) orelse { p.deinit(a); return error.launch_failed; };
    const outcome: DebugError!u64 = finish: {
        var best: ?u64 = null;
        var it: usize = 0;
        while (it < maps.len) {
            var e = it;
            while (e < maps.len and maps[e] != '\n') e += 1;
            const line = maps[it..e];
            it = e + 1;
            if (!line.ends_with(exe_tail(exe))) continue;
            var dash: usize = 0;
            while (dash < line.len and line[dash] != '-') dash += 1;
            var v: u64 = 0;
            for (line[0..dash]) |c| v = v * 16 + hex_val(c);
            if (best == null or v < best.?) best = v;
        }
        break :finish best orelse break :finish error.launch_failed;
    };
    mem.free(a, maps);
    p.deinit(a);
    return outcome;
}

fn exe_tail(exe: []const u8) []const u8 {
    var i = exe.len;
    while (i > 0 and exe[i - 1] != '/') i -= 1;
    return exe[i..];
}

fn hex_val(c: u8) u64 {
    if (c >= '0' and c <= '9') return (c - '0') as u64;
    if (c >= 'a' and c <= 'f') return (c - 'a' + 10) as u64;
    return 0;
}

pub fn os_close(d: *Debugger) void {
    if (posix.darwin) return;
    if (d.mem_fd >= 0) _ = close(d.mem_fd);
    d.mem_fd = -1;
    if (d.pid != 0 and !d.done) {
        _ = kill(d.pid as i32, 9);
        // 被跟踪的线程退出后都要由我们 wait 掉，线程组长的退出才会报告：一直等到组长（或者没有子进程了）
        var status: i32 = 0;
        var n: u32 = 0;
        while (n < 100000) : (n += 1) {
            const got = waitpid(0 - (d.pid as i32), &status, wall);
            if (got < 0 or got == d.pid as i32) {
                if (got < 0 or (status & 0x7f) == 0 or (status & 0xff) != 0x7f) break;
            }
        }
    }
    d.pid = 0;
}

// 读 / 写进程内存
pub fn os_mem_read(d: *Debugger, addr: u64, buf: []u8) bool {
    if (posix.darwin) return false;
    const n = posix.pread(d.mem_fd, buf.ptr, buf.len, #bit_cast(i64, addr));
    return n == buf.len as isize;
}

fn mem_poke(d: *Debugger, addr: u64, byte: u8) bool {
    const word = ptrace(pt_peek, d.tid as i32, addr, 0);
    const w: u64 = #bit_cast(u64, word);
    const nw = (w & ~(0xff as u64)) | byte as u64;
    return ptrace(pt_poke, d.tid as i32, addr, nw) == 0;
}

pub fn os_insert(d: *Debugger, bp: *Breakpoint) DebugError!void {
    if (posix.darwin) return error.unsupported;
    var one: [1]u8 = undefined;
    if (!os_mem_read(d, bp.addr, &one)) return error.system_error;
    bp.saved = one[0];
    if (!mem_poke(d, bp.addr, 0xcc)) return error.system_error;
    bp.inserted = true;
}

pub fn os_remove(d: *Debugger, bp: *Breakpoint) void {
    if (posix.darwin) return;
    if (!bp.inserted) return;
    _ = mem_poke(d, bp.addr, bp.saved);
    bp.inserted = false;
}

fn get_regs(d: *Debugger, regs: *[27]u64) DebugError!void {
    if (ptrace(pt_getregs, d.tid as i32, 0, #int_from_ptr(regs)) != 0) return error.system_error;
}

fn set_rip(d: *Debugger, rip: u64) DebugError!void {
    var regs: [27]u64 = undefined;
    get_regs(d, &regs) catch |err| return err;
    regs[r_rip] = rip;
    if (ptrace(pt_setregs, d.tid as i32, 0, #int_from_ptr(&regs)) != 0) return error.system_error;
}

pub fn os_reg(d: *Debugger, r: Reg) DebugError!u64 {
    if (posix.darwin) return error.unsupported;
    var regs: [27]u64 = undefined;
    get_regs(d, &regs) catch |err| return err;
    return switch (r) {
        .rax => regs[r_rax],
        .rbx => regs[r_rbx],
        .rcx => regs[r_rcx],
        .rdx => regs[r_rdx],
        .rsi => regs[r_rsi],
        .rdi => regs[r_rdi],
        .rbp => regs[r_rbp],
        .rsp => regs[r_rsp],
        .rip => regs[r_rip],
        .eflags => regs[r_eflags],
    };
}

pub fn os_read(d: *Debugger, a: mem.Allocator, addr: u64, n: usize) DebugError![]u8 {
    const buf = mem.alloc(a, u8, n) catch return error.out_of_memory;
    if (!os_mem_read(d, addr, buf)) {
        mem.free(a, buf);
        return error.system_error;
    }
    return buf;
}

fn bp_at(d: *Debugger, addr: u64) ?usize {
    for (d.bps.items, 0..) |b, i| if (b.addr == addr) return i;
    return null;
}

pub fn os_interrupt(d: *Debugger) bool {
    if (posix.darwin) return false;
    return kill(d.pid as i32, 19) == 0;
}

fn remove_tid(ids: *List(u32), tid: u32) bool {
    for (ids.items, 0..) |id, i| {
        if (id == tid) {
            _ = ids.swap_remove(i);
            return true;
        }
    }
    return false;
}

fn wait_thread(tid: i32, status: *i32) i32 {
    while (true) {
        const got = waitpid(tid, status, wall);
        if (got >= 0 or posix.errno() != 4) return got;
    }
}

// 和 Delve 一样，给每个其他线程单独发 SIGSTOP，在信号交给目标以前截住。
// 先收齐再撤 int3，否则工作线程会穿过临时还原的断点。撞上真实事件时保存现场，不能吞掉它。
fn park_peers(d: *Debugger) DebugError!void {
    if (!supported_host) return error.unsupported;
    var i: usize = 0;
    while (i < d.tids.items.len) {
        const id = d.tids.items[i];
        var held = id == d.tid;
        for (d.parked.items) |t| held = held or t == id;
        for (d.delayed.items) |s| held = held or s.tid == id;
        if (held) {
            i += 1;
            continue;
        }
        var fresh = false;
        for (d.fresh_tids.items) |t| fresh = fresh or t == id;
        var sent = false;
        for (d.stop_sent.items) |t| sent = sent or t == id;
        if (!fresh and !sent) {
            if (syscall(sys_tgkill, d.pid as isize, id as isize, 19 as isize) == 0) {
                d.stop_sent.push(d.a, id) catch return error.out_of_memory;
            } else if (posix.errno() != 3) return error.system_error;
        }
        var status: i32 = 0;
        const got = wait_thread(id as i32, &status);
        if (got < 0 and posix.errno() != 10) return error.system_error;
        if (got < 0 or (status & 0xff) != 0x7f) {
            _ = remove_tid(&d.fresh_tids, id);
            _ = remove_tid(&d.stop_sent, id);
            _ = d.tids.swap_remove(i);
            continue;
        }
        if ((status >> 8) & 0xff == 19) {
            _ = remove_tid(&d.stop_sent, id);
            if (remove_tid(&d.fresh_tids, id)) {
                for (d.watches.items) |w| (set_watch_thread(id as i32, w, true) catch |err| return err);
            }
            d.parked.push(d.a, id) catch return error.out_of_memory;
        } else {
            d.delayed.push(d.a, .{ .tid = id, .status }) catch return error.out_of_memory;
        }
        i += 1;
    }
}

fn release_peers(d: *Debugger) DebugError!void {
    while (d.parked.pop()) |id| {
        if (ptrace(pt_cont, id as i32, 0, 0) != 0 and posix.errno() != 3) return error.system_error;
    }
}

// 等子进程的下一次停下，翻成事件。single：这是单步请求之后
fn wait_event(d: *Debugger, single: bool) DebugError!Event {
    var status: i32 = 0;
    var tid: i32 = 0;
    wait: while (true) {
        if (!single and d.delayed.items.len != 0) {
            const saved = d.delayed.remove(0);
            tid = saved.tid as i32;
            status = saved.status;
        } else {
            // 越过 int3 时只等当前线程。新线程的初始停顿可能先于父线程的 clone 事件到，不能提前放它跑过断点。
            tid = wait_thread(if (single) d.tid as i32 else 0 - (d.pid as i32), &status);
        }
        if (tid < 0) return error.system_error;
        const low = status & 0x7f;
        if (low == 0 or (status & 0xff) != 0x7f) { // 有线程退出了
            if (tid as u32 == d.pid) { // 主线程（线程组长）退出：整个进程结束
                d.done = true;
                if (low == 0) return .{ .exited = #trunc(u32, (status >> 8) & 0xff) };
                return .{ .exited = 128 + #trunc(u32, low) };
            }
            _ = remove_tid(&d.tids, tid as u32);
            _ = remove_tid(&d.stop_sent, tid as u32);
            _ = remove_tid(&d.fresh_tids, tid as u32);
            continue;
        }
        const sig_here = #trunc(u32, (status >> 8) & 0xff);
        const event = #trunc(u32, (status >> 16) & 0xff);
        if (sig_here == sigtrap and event == 3) { // PTRACE_EVENT_CLONE：新线程。它自己的第一个 SIGSTOP 随后到，两个都放行
            var msg: u64 = 0;
            _ = ptrace(pt_geteventmsg, tid, 0, #int_from_ptr(&msg));
            const nt = #trunc(u32, msg);
            var known = false;
            for (d.tids.items) |t| known = known or t == nt;
            if (!known) {
                d.tids.push(d.a, nt) catch return error.out_of_memory;
                d.fresh_tids.push(d.a, nt) catch return error.out_of_memory; // 它的初始 SIGSTOP 还没到
                for (d.watches.items) |w| set_watch_thread(nt as i32, w, true) catch {};
            }
            if (single) {
                d.tid = tid as u32;
                park_peers(d) catch |err| return err;
                return .stepped;
            }
            _ = ptrace(pt_cont, tid, 0, 0);
            continue;
        }
        var is_new = true; // 新线程初始的 SIGSTOP（有可能比 clone 事件先到）
        for (d.tids.items) |t| is_new = is_new and t != tid as u32;
        if (sig_here == 19 and is_new) { // SIGSTOP
            d.tids.push(d.a, tid as u32) catch return error.out_of_memory;
            for (d.watches.items) |w| set_watch_thread(tid, w, true) catch {};
            _ = ptrace(pt_cont, tid, 0, 0);
            continue;
        }
        if (sig_here == 19) { // clone 事件先到过的新线程，它初始的 SIGSTOP 现在才到：放行
            for (d.fresh_tids.items, 0..) |t, i| {
                if (t == tid as u32) {
                    _ = d.fresh_tids.swap_remove(i);
                    for (d.watches.items) |w| (set_watch_thread(tid, w, true) catch |err| return err);
                    _ = ptrace(pt_cont, tid, 0, 0);
                    continue :wait;
                }
            }
        }
        if (sig_here == 19 and remove_tid(&d.stop_sent, tid as u32)) {
            if (ptrace(if (single) pt_singlestep else pt_cont, tid, 0, 0) != 0) return error.system_error;
            continue;
        }
        d.tid = tid as u32;
        park_peers(d) catch |err| return err;
        if (sig_here == 19 and #atomic_rmw(&d.interrupt_pending, .xchg, 0, .acq_rel) != 0) return .paused;
        const sig = sig_here;
        var regs: [27]u64 = undefined;
        get_regs(d, &regs) catch |err| return err;
        const rip = regs[r_rip];
        if (sig == sigtrap) {
            if (watch_hit(d)) |wid| return .{ .watchpoint = wid };
            if (bp_at(d, rip - 1)) |i| { // 执行了断点的 int3：rip 退回它的地址、拿掉 int3
                const bp = &d.bps.items[i];
                if (bp.inserted) {
                    os_remove(d, bp);
                    set_rip(d, bp.addr) catch |err| return err;
                    d.at_bp = bp.addr;
                    return .{ .breakpoint = bp.id };
                }
            }
            if (single) return .stepped;
            return .{ .exception = .{ .code = sig, .address = rip, .first_chance = true } };
        }
        d.pending_exception = true;
        d.pending_sig = sig;
        return .{ .exception = .{ .code = sig, .address = rip, .first_chance = true } };
    }
}

pub fn os_resume(d: *Debugger, single: bool) DebugError!Event {
    if (posix.darwin) return error.unsupported;
    if (d.done) return error.bad_state;
    var sig: u64 = 0;
    if (d.pending_exception) sig = d.pending_sig as u64;
    d.pending_exception = false;
    var cur: ?usize = null; // 停着的断点：先拿掉 int3 单步越过它，再插回去
    if (d.at_bp) |stopped| {
        for (d.bps.items, 0..) |b, i| {
            if (b.addr == stopped) cur = i;
        }
    }
    d.at_bp = null;
    if (cur) |idx| {
        const stopped = d.bps.items[idx].addr;
        os_remove(d, &d.bps.items[idx]); // 已经拿掉了（命中时），再拿一次无害
        if (ptrace(pt_singlestep, d.tid as i32, 0, sig) != 0) return error.system_error;
        sig = 0;
        const ev = wait_event(d, true) catch |err| return err;
        if (!d.done) {
            for (d.bps.items) |*b| {
                if (b.addr == stopped) (os_insert(d, b) catch |err| return err);
            }
        }
        if (single) return ev;
        switch (ev) {
            .stepped => {},
            else => return ev,
        }
    } else if (single) {
        if (ptrace(pt_singlestep, d.tid as i32, 0, sig) != 0) return error.system_error;
        return wait_event(d, true) catch |err| return err;
    }
    release_peers(d) catch |err| return err;
    if (ptrace(pt_cont, d.tid as i32, 0, sig) != 0) return error.system_error;
    return wait_event(d, false) catch |err| return err;
}

// ---------------------------------------------------------------- 符号（DWARF）和栈

pub fn os_locations(d: *Symbols, out: mem.Allocator, addr: u64, frames: *List(Frame)) bool {
    if (posix.darwin) return false;
    if (d.dwarf == null or addr < d.base) return false;
    return d.dwarf.?.lookup(out, addr - d.base, frames) catch false;
}

pub fn os_find_function(d: *Symbols, name: []const u8) DebugError!?u64 {
    if (posix.darwin) return error.unsupported;
    if (d.dwarf == null) return error.no_symbols;
    const at = (d.dwarf.?.find_function(name) catch return error.no_symbols) orelse return null;
    return at + d.base;
}

pub fn os_find_line(d: *Symbols, file: []const u8, line: u32, a: mem.Allocator, all: *List(u64)) DebugError!?u64 {
    if (posix.darwin) return error.unsupported;
    if (d.dwarf == null) return error.no_symbols;
    const at = (d.dwarf.?.find_line(a, file, line, all) catch return error.no_symbols) orelse return null;
    for (all.items) |*addr| addr.* += d.base;
    return at + d.base;
}

fn mem_callback(ctx: ?*anyopaque, addr: u64, buf: []u8) bool {
    const d: *Debugger = #ptr_from_int(*Debugger, #int_from_ptr(ctx.?));
    return os_mem_read(d, addr, buf);
}

// 按 /proc/<pid>/maps 把每个文件映射的映像（主程序、libc、ld.so……）的 .eh_frame 读进来
pub fn os_refresh(d: *Debugger) void {
    if (posix.darwin or d.eh_loaded or d.done) return;
    d.eh_loaded = true;
    const a = mem.c_allocator();
    var p: List(u8) = .{};
    p.append_slice(a, "/proc/") catch { p.deinit(a); return; };
    push_num(&p, a, d.pid) catch { p.deinit(a); return; };
    p.append_slice(a, "/maps") catch { p.deinit(a); return; };
    const maps = os_read_file(a, p.items) orelse { p.deinit(a); return; };
    for (d.eh_mods.items) |*mod| mod.live = false;
    var seen: List([]const u8) = .{}; // 已经处理过的路径（切片指回 maps）
    var it: usize = 0;
    while (it < maps.len) {
        var e = it;
        while (e < maps.len and maps[e] != '\n') e += 1;
        const line = maps[it..e];
        it = e + 1;
        // 格式：start-end perms offset dev inode        path
        var slash: usize = 0;
        while (slash < line.len and line[slash] != '/') slash += 1;
        if (slash >= line.len) continue; // [stack]、[vdso]、匿名映射
        const path = line[slash..];
        var dup = false;
        for (seen.items) |sp| {
            if (sp == path) dup = true;
        }
        if (dup) continue;
        seen.push(a, path) catch { seen.deinit(a); mem.free(a, maps); p.deinit(a); return; };
        // 这个路径的所有映射：最低的起始地址、最高的结束地址
        var executable = false;
        var lo: u64 = 0xffffffffffffffff;
        var hi: u64 = 0;
        var k: usize = 0;
        while (k < maps.len) {
            var ke = k;
            while (ke < maps.len and maps[ke] != '\n') ke += 1;
            const l2 = maps[k..ke];
            k = ke + 1;
            if (!l2.ends_with(path)) continue;
            var dash: usize = 0;
            while (dash < l2.len and l2[dash] != '-') dash += 1;
            var sp: usize = dash;
            while (sp < l2.len and l2[sp] != ' ') sp += 1;
            if (sp + 3 < l2.len and l2[sp + 3] == 'x') executable = true;
            var s0: u64 = 0;
            for (l2[0..dash]) |c| s0 = s0 * 16 + hex_val(c);
            var e0: u64 = 0;
            for (l2[dash + 1 .. sp]) |c| e0 = e0 * 16 + hex_val(c);
            if (s0 < lo) lo = s0;
            if (e0 > hi) hi = e0;
        }
        if (!executable) continue;
        var known = false;
        for (d.eh_mods.items) |*m| {
            if (m.lo == lo and m.path == path) {
                m.live = true;
                known = true;
                break;
            }
        }
        if (!known) add_image(d, a, path, lo, hi) catch continue;
    }
    var i: usize = 0;
    while (i < d.eh_mods.items.len) {
        if (d.eh_mods.items[i].live) {
            i += 1;
            continue;
        }
        const old = d.eh_mods.swap_remove(i);
        d.forget_range(old.lo, old.hi);
        for (d.libraries.items, 0..) |lib, j| {
            if (lib.lo == old.lo) {
                _ = d.libraries.swap_remove(j);
                lib.deinit();
                mem.destroy(a, lib);
                break;
            }
        }
        mem.free(a, old.path);
        mem.free(a, old.bytes);
    }
    seen.deinit(a);
    mem.free(a, maps);
    p.deinit(a);
}

fn add_image(d: *Debugger, a: mem.Allocator, path: []const u8, lo: u64, hi: u64) DebugError!void {
    const bytes = os_read_file(a, path) orelse return error.not_found;
    const img = elf.parse(bytes) catch { mem.free(a, bytes); return error.no_symbols; };
    const bias = img.load_bias(lo) catch { mem.free(a, bytes); return error.no_symbols; };
    const name = mem.dupe(a, u8, path) catch { mem.free(a, bytes); return error.out_of_memory; };
    var m = EhMod{ .lo, .hi, .path = name, .bytes };
    const data = img.section(".eh_frame") catch "";
    if (data.len != 0) {
        if (img.section_addr(".eh_frame") catch null) |addr| m.section = .{ .data, .addr, .bias };
    }
    d.eh_mods.push(d.a, m) catch { mem.free(a, name); mem.free(a, bytes); return error.out_of_memory; };
    if (bias == d.primary.base) return;
    const secs = img.dwarf_sections() catch return;
    if (secs.info.len == 0) return;
    const lib = mem.create(a, Symbols) catch return;
    lib.* = .{ .a, .lo, .hi, .base = bias };
    lib.dwarf = Dwarf.open(a, secs) catch {
        mem.destroy(a, lib);
        return;
    };
    d.libraries.push(d.a, lib) catch {
        lib.deinit();
        mem.destroy(a, lib);
    };
}

// 调用栈：先按 .eh_frame 的 CFI 展开（穿过没有帧指针的 libc）；某一层没有 CFI 的退回帧指针链（第一层还处理函数入口、push rbp 之后、ret 这几个帧指针还没建好的位置）
pub fn os_stack(d: *Debugger, a: mem.Allocator, max: usize) DebugError![]StackFrame {
    if (posix.darwin) return error.unsupported;
    os_refresh(d);
    var raw: [27]u64 = undefined;
    get_regs(d, &raw) catch |err| return err;
    var regs = eh_frame.Regs{ .rip = raw[r_rip], .rsp = raw[r_rsp], .rbp = raw[r_rbp] };
    const m = unwind.Mem{ .ctx = d, .read = mem_callback };
    var out: List(StackFrame) = .{};
    const outcome: DebugError![]StackFrame = finish: {
        var first = true;
        while (out.items.len < max) {
            out.push(a, .{ .pc = regs.rip, .rsp = regs.rsp, .rbp = regs.rbp }) catch break :finish error.out_of_memory;
            if (out.items.len == max) break;
            var ok = false;
            const probe = if (first) regs.rip else regs.rip - 1;
            for (d.eh_mods.items) |em| {
                if (probe >= em.lo and probe < em.hi) {
                    if (em.section) |section| ok = eh_frame.step(section, m, &regs, !first);
                    break;
                }
            }
            if (!ok) ok = frame_chain_step(d, m, &regs, first); // 没有 CFI：帧指针链
            first = false;
            if (!ok or regs.rip == 0) break;
        }
        break :finish out.to_owned_slice(a) catch break :finish error.out_of_memory;
    };
    if (outcome) |_| {} else |_| { out.deinit(a); }
    return outcome;
}

// 帧指针链的一步：函数入口 / push rbp / ret 上返回地址在栈上的位置不同（只有第一层会碰到）；其余 [rbp] 是上一层的 rbp、[rbp+8] 是返回地址
fn frame_chain_step(d: *Debugger, m: unwind.Mem, regs: *eh_frame.Regs, first: bool) bool {
    var w: [16]u8 = undefined;
    if (first) {
        var code: [3]u8 = undefined;
        if (os_mem_read(d, regs.rip, &code)) {
            var ra_at: u64 = 0;
            if (code[0] == 0x55 or code[0] == 0xc3) ra_at = regs.rsp else if (code[0] == 0x48 and code[1] == 0x89 and code[2] == 0xe5) ra_at = regs.rsp + 8;
            if (ra_at != 0) {
                if (!m.read(m.ctx, ra_at, w[0..8])) return false;
                regs.rip = mem.read(u64, w[0..8].ptr, .little);
                regs.rsp = ra_at + 8;
                return regs.rip != 0;
            }
        }
    }
    if (regs.rbp == 0 or !m.read(m.ctx, regs.rbp, &w)) return false;
    const next_rbp = mem.read(u64, w[0..8].ptr, .little);
    regs.rip = mem.read(u64, w[8..16].ptr, .little);
    regs.rsp = regs.rbp + 16;
    if (next_rbp <= regs.rbp) regs.rbp = 0 else regs.rbp = next_rbp;
    return regs.rip != 0;
}

pub fn os_type_info(d: *Symbols, out: mem.Allocator, ti: u32) DebugError!TypeInfo {
    if (posix.darwin) return error.unsupported;
    if (d.dwarf == null) return error.no_symbols;
    return d.dwarf.?.type_info(out, ti) catch return error.no_symbols;
}

pub fn os_fields(d: *Symbols, out: mem.Allocator, ti: u32) DebugError![]Field {
    if (posix.darwin) return error.unsupported;
    if (d.dwarf == null) return error.no_symbols;
    return d.dwarf.?.fields(out, ti) catch return error.no_symbols;
}

// pc_now 已由上层把非顶帧的返回地址移回调用指令，查展开规则时不再减一。
fn locals_cfa(d: *Debugger, pc_now: u64, rsp: u64, rbp: u64) ?u64 {
    os_refresh(d);
    for (d.eh_mods.items) |em| {
        if (pc_now >= em.lo and pc_now < em.hi) {
            return eh_frame.frame_address(em.section orelse return null, .{ .rip = pc_now, .rsp, .rbp });
        }
    }
    return null;
}

// 帧基址按 DW_AT_frame_base 选择，寄存器按 AMD64 psABI 的 DWARF 编号取。
pub fn os_locals(d: *Debugger, s: *Symbols, out: mem.Allocator, pc_now: u64, rsp: u64, rbp: u64, current: bool, site: usize) DebugError![]LocalValue {
    if (posix.darwin) return error.unsupported;
    if (s.dwarf == null) return error.no_symbols;
    if (pc_now < s.base) return error.not_found;
    const vars = s.dwarf.?.locals_at(out, pc_now - s.base, site) catch return error.no_symbols;
    var vals: List(LocalValue) = .{};
    var raw: [27]u64 = undefined;
    var loaded = false;
    var cfa: ?u64 = null;
    const indices = [_]usize{ r_rax, r_rdx, r_rcx, r_rbx, r_rsi, r_rdi, r_rbp, r_rsp, 9, 8, 7, 6, 3, 2, 1, 0 };
    for (vars) |v| {
        const ti = os_type_info(s, out, v.type_ref) catch continue;
        var base = rbp;
        if (v.frame_cfa) {
            if (cfa == null) cfa = locals_cfa(d, pc_now, rsp, rbp);
            base = cfa orelse continue;
        } else if (v.reg orelse v.base_reg) |code| {
            if (code >= indices.len) continue;
            if (code == 6) {
                base = rbp;
            } else if (code == 7) {
                base = rsp;
            } else {
                if (!current) continue;
                if (!loaded) (get_regs(d, &raw) catch |err| return err);
                loaded = true;
                base = raw[indices[code]];
            }
            if (v.reg != null) {
                const value = register_value(d, s, out, v.name, v.is_param, ti, v.type_ref, base) orelse continue;
                vals.push(out, value) catch return error.out_of_memory;
                continue;
            }
        }
        const addr = local_address(d, base, v.fbreg, v.indirect) orelse continue;
        vals.push(out, read_value(d, s, out, v.name, v.is_param, addr, ti, v.type_ref)) catch return error.out_of_memory;
    }
    return vals.to_owned_slice(out) catch return error.out_of_memory;
}

pub fn os_regs(d: *Debugger) DebugError!unwind.Regs {
    var regs: [27]u64 = undefined;
    get_regs(d, &regs) catch |err| return err;
    var r = unwind.Regs.init();
    r.rip = regs[r_rip];
    r.r[4] = regs[r_rsp];
    r.r[5] = regs[r_rbp];
    return r;
}

// 函数体的开头：函数入口之后的第一条行记录（跳过序言）
pub fn os_body_addr(d: *Symbols, entry: u64) DebugError!?u64 {
    if (posix.darwin) return error.unsupported;
    if (d.dwarf == null) return error.no_symbols;
    if (entry < d.base) return null;
    var arena = mem.Arena.init(d.a);
    const outcome: DebugError!?u64 = finish: {
        const at = (d.dwarf.?.next_row_after(arena.allocator(), entry - d.base) catch break :finish error.no_symbols) orelse break :finish null;
        break :finish at + d.base;
    };
    arena.deinit();
    return outcome;
}

// 观察点：struct user 里 u_debugreg 在偏移 848，PTRACE_POKEUSER 写 DR0～3、DR7
const dr_base: u64 = 848;

pub fn os_set_watch(d: *Debugger, w: Watch, on: bool) DebugError!void {
    if (posix.darwin) return error.unsupported;
    set_watch_thread(d.tid as i32, w, on) catch |err| return err; // 停着的这个线程必须成功
    for (d.tids.items) |t| {
        if (t != d.tid) (set_watch_thread(t as i32, w, on) catch |err| return err);
    }
}

fn set_watch_thread(pid: i32, w: Watch, on: bool) DebugError!void {
    const cur = #bit_cast(u64, ptrace(pt_peekuser, pid, dr_base + 7 * 8, 0));
    var dr7 = cur;
    const shift: u6 = #trunc(u6, 16 + 4 * w.slot as u32);
    dr7 &= ~((0xf as u64) << shift);
    dr7 &= ~((3 as u64) << #trunc(u6, 2 * w.slot as u32));
    if (!on) {
        if (ptrace(pt_pokeuser, pid, dr_base + 7 * 8, dr7) != 0) return error.system_error;
        return;
    }
    if (ptrace(pt_pokeuser, pid, dr_base + w.slot as u64 * 8, w.addr) != 0) return error.system_error;
    const rw: u64 = if (w.kind == .write) 1 else 3;
    const len: u64 = switch (w.len) {
        1 => 0,
        2 => 1,
        4 => 3,
        else => 2,
    };
    dr7 |= (rw | (len << 2)) << shift;
    dr7 |= (1 as u64) << #trunc(u6, 2 * w.slot as u32);
    if (ptrace(pt_pokeuser, pid, dr_base + 7 * 8, dr7) != 0) return error.system_error;
}

fn watch_hit(d: *Debugger) ?u32 {
    if (d.watches.items.len == 0) return null;
    const pid = d.tid as i32;
    const dr6 = #bit_cast(u64, ptrace(pt_peekuser, pid, dr_base + 6 * 8, 0));
    var found: ?u32 = null;
    for (d.watches.items) |w| {
        if ((dr6 >> w.slot) & 1 == 1) found = w.id;
    }
    if (found != null) _ = ptrace(pt_pokeuser, pid, dr_base + 6 * 8, 0);
    return found;
}
