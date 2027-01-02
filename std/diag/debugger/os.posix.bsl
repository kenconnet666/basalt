// Linux x86_64 的 ptrace 后端。Apple ARM64 选用 debugger_os.macos.bsl。
// 符号读 ELF 的 DWARF（sym/dwarf.bsl）；起程序用 fork + PTRACE_TRACEME + execve（关掉地址随机化）；断点是 int3；寄存器 PTRACE_GETREGS；内存读 /proc/<pid>/mem

import builtin;
import std.core.mem;
import std.core.fmt;
import std.io;
import std.core.collections.{List, RawList};
import std.sys.posix;
import ..sym.frame.{Frame, TypeInfo, Field, Signature};
import ..sym.unwind;
import ..sym.elf;
import ..sym.eh_frame;
import ..sym.dwarf.{Dwarf};
import ..sym.symbolizer_os.{os_read_file};

extern fn dup2(fd: i32, target: i32) i32;
extern fn fork() i32;
extern fn execve(path: [*:0]const u8, argv: [*]const ?[*:0]const u8, env: ?[*]const ?[*:0]const u8) i32;
extern fn chdir(path: [*:0]const u8) i32;
extern fn waitpid(pid: i32, status: *i32, options: i32) i32;
extern fn readlink(path: [*:0]const u8, buf: [*]u8, n: usize) isize;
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

const pt_traceme: i32 = 0;
const pt_peek: i32 = 1;
const pt_poke: i32 = 4;
const pt_cont: i32 = 7;
const pt_singlestep: i32 = 9;
const pt_peekuser: i32 = 3;
const pt_pokeuser: i32 = 6;
const pt_getregs: i32 = 12;
const pt_setregs: i32 = 13;
const pt_getfpregs: i32 = 14;
const pt_setfpregs: i32 = 15;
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

pub fn os_load_symbols(d: *Symbols, exe: []const u8) !void {
    if (posix.darwin) return error.unsupported;
    const bytes = os_read_file(d.a, exe) ?? return error.launch_failed;
    d.files.push(d.a, bytes);
    const img = elf.parse(bytes) catch return error.launch_failed;
    d.elf_image = img;
    const secs = img.dwarf_sections(d.a, &d.files) catch return error.no_symbols;
    d.dwarf = Dwarf.open(d.a, secs) catch return error.no_symbols;
    d.elf_dyn = bytes.len > 17 and bytes[16] == 3; // ET_DYN（PIE）：加载偏移要看进程的映射
}

// 起程序：fork 出的子进程声明被跟踪、关地址随机化、execve；它在 exec 后收到 SIGTRAP 停下，父进程等到这一停
pub fn os_launch(d: *Debugger, exe: []const u8, args: []const u8, how: *const Launch) !void {
    if (!supported_host) return error.unsupported;
    const a = d.a;
    // launch 的字符串参数和 Windows 共用同一套引号规则；占位的程序名不参与普通参数的转义。
    var scratch = mem.Arena.init(a);
    defer scratch.deinit();
    const t = scratch.allocator();
    const line = fmt.alloc_print(t, $"_ {args}");
    var parsed = io.process.split_command_line(t, line) catch return error.out_of_memory;
    defer parsed.deinit(t);
    const path_z = dup_z(t, exe) ?? return error.out_of_memory;
    const argv = mem.alloc(t, ?[*:0]const u8, parsed.list.len + 1);
    argv[0] = path_z;
    for arg, k in parsed.list[1..], [1..) { argv[k] = dup_z(t, arg) ?? return error.out_of_memory; }
    argv[parsed.list.len] = null;
    const dir: ?[*:0]const u8 = if (how.cwd.len == 0) null else dup_z(t, how.cwd) ?? return error.out_of_memory;
    var envp = posix.environment();
    if (how.env.len != 0) { // fork 以前拼好：子进程里不能分配
        const all = io.process.child_env(t, how.env) catch return error.launch_failed;
        const table = mem.alloc(t, ?[*:0]const u8, all.len + 1);
        for x, k in all, [0..) { table[k] = dup_z(t, x) ?? return error.out_of_memory; }
        table[all.len] = null;
        envp = table.ptr;
    }
    var fds: [2]i32 = .{ -1, -1 };
    var in_fds: [2]i32 = .{ -1, -1 }; // 它的标准输入：send_input 往 in_fds[1] 写
    if (d.capture) {
        if (posix.pipe_cloexec(&fds) != 0) return error.launch_failed;
        d.output = .{ .handle = fds[0] as i64 };
        if (posix.pipe_cloexec(&in_fds) != 0) return error.launch_failed;
        d.input = .{ .handle = in_fds[1] as i64 };
    }
    defer if (fds[1] >= 0) _ = close(fds[1]);
    defer if (in_fds[0] >= 0) _ = close(in_fds[0]);
    const pid = fork();
    if (pid < 0) return error.launch_failed;
    if (pid == 0) { // 子进程：只调异步信号安全的函数
        if (d.capture) {
            if (dup2(in_fds[0], 0) < 0 or dup2(fds[1], 1) < 0 or dup2(fds[1], 2) < 0) _exit(127);
        }
        _ = setpgid(0, 0); // 自己一个进程组：之后按组等（waitpid(-组号)）只收这个被调试程序的各个线程的事件，不会和同一个进程里别的调试器抢
        _ = ptrace(pt_traceme, 0, 0, 0);
        _ = personality(0x0040000); // ADDR_NO_RANDOMIZE
        if (dir) |x| { if (chdir(x) != 0) _exit(127); }
        _ = execve(path_z, argv.ptr, envp);
        _exit(127);
    }
    d.pid = pid as u32;
    d.tid = d.pid;
    d.main_tid = d.pid;
    var status: i32 = 0;
    if (waitpid(pid, &status, 0) != pid or (status & 0xff) != 0x7f) return error.launch_failed; // 要停在 exec 后
    _ = ptrace(pt_setoptions, pid, 0, 0x100000 | 0x8); // PTRACE_O_EXITKILL：调试器没了子进程跟着死；PTRACE_O_TRACECLONE：新线程也被跟踪
    d.tids.push(a, d.pid);
    // /proc/<pid>/mem 读内存
    var path_buf: [32]u8 = undefined; // /proc/<pid>/mem 和结尾的 0：放在栈上，不分配
    const mp = (fmt.buf_print(
        &path_buf, $"/proc/{d.pid}/mem\x00"
    ) catch return error.out_of_memory).ptr as [*:0]const u8;
    d.mem_fd = posix.open(mp, 2, 0); // O_RDWR
    if (d.mem_fd < 0) d.mem_fd = posix.open(mp, 0, 0);
    if (d.mem_fd < 0) return error.launch_failed;
    d.primary.base = if (d.primary.elf_dyn) (try main_map_base(a, d.pid, exe)) else 0;
}

fn dup_z(a: mem.Allocator, s: []const u8) ?[*:0]const u8 {
    const z = mem.alloc(a, u8, s.len + 1);
    for c, i in s, [0..) { z[i] = c; }
    z[s.len] = 0;
    return z.ptr as [*:0]const u8;
}

fn push_num(buf: *RawList(u8), a: mem.Allocator, v: u32) void {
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
        buf.push(a, tmp[n]);
    }
}

// PIE 的加载地址：/proc/<pid>/maps 里这个可执行文件偏移 0 的那一行的起始地址（取最小的）
fn main_map_base(a: mem.Allocator, pid: u32, exe: []const u8) !u64 {
    var p: RawList(u8) = .{};
    defer p.deinit(a);
    p.append_slice(a, "/proc/");
    push_num(&p, a, pid);
    p.append_slice(a, "/maps");
    const maps = os_read_file(a, p.items) ?? return error.launch_failed;
    defer mem.free(a, maps);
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
        for c in line[0..dash] { v = v * 16 + hex_val(c); }
        if (best == null or v < best) best = v;
    }
    return best ?? return error.launch_failed;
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

// ---------------------------------------------------------------- 从外面看一个正在跑的进程

/// 打开 pid：读内存、看线程，每次只停住一个线程一小会儿（PTRACE_ATTACH / DETACH）
pub fn os_observe(d: *Debugger, pid: u32) !void {
    if (!supported_host) return error.unsupported;
    d.done = true; // os_close 时不结束它
    d.pid = pid;
    d.tid = pid;
    var arena = mem.Arena.init(d.a);
    defer arena.deinit();
    const t = arena.allocator();
    const path = fmt.alloc_print(t, $"/proc/{pid}/mem\x00").ptr as [*:0]const u8;
    d.mem_fd = posix.open(path, 0, 0);
    if (d.mem_fd < 0) return if (posix.errno() == 2) error.not_found else error.access_denied;
    const link = fmt.alloc_print(t, $"/proc/{pid}/exe\x00").ptr as [*:0]const u8;
    var buf: [4096]u8 = undefined;
    const n = readlink(link, &buf, buf.len);
    if (n <= 0) return error.access_denied;
    const exe = buf[0 .. n as usize];
    os_load_symbols(&d.primary, exe) catch {};
    if (d.primary.elf_dyn) d.primary.base = main_map_base(d.a, pid, exe) catch 0;
}

/// 看着的进程里新装上的模块
pub fn os_find_modules(d: *Debugger) !void {
    d.eh_loaded = false;
    os_refresh(d);
}

/// 附加：一个个线程停住（PTRACE_ATTACH），数到没有新起的为止；停在主线程上
pub fn os_attach(d: *Debugger, pid: u32) !void {
    if (!supported_host) return error.unsupported;
    var arena = mem.Arena.init(d.a);
    defer arena.deinit();
    const t = arena.allocator();
    const link = fmt.alloc_print(t, $"/proc/{pid}/exe\x00").ptr as [*:0]const u8;
    var buf: [4096]u8 = undefined;
    const n = readlink(link, &buf, buf.len);
    if (n <= 0) return if (posix.errno() == 2) error.not_found else error.access_denied;
    const exe = buf[0 .. n as usize];
    os_load_symbols(&d.primary, exe) catch {}; // 没有符号也能看寄存器、反汇编
    d.pid = pid;
    d.tid = pid;
    d.main_tid = pid;
    var fresh = true;
    while (fresh) {
        fresh = false;
        const all = io.blocking().read_dir(t, fmt.alloc_print(t, $"/proc/{pid}/task")) catch return error.not_found;
        for e in all {
            const tid = fmt.parse_int(u32, e.name, 10) catch continue;
            if (d.tids.items.contains(tid)) continue;
            if (ptrace(16, tid as i32, 0, 0) != 0) { // PTRACE_ATTACH
                if (posix.errno() == 3) continue; // 刚退了
                return error.access_denied;
            }
            fresh = true;
            var status: i32 = 0;
            if (wait_thread(tid as i32, &status) < 0 or (status & 0xff) != 0x7f) continue;
            d.tids.push(d.a, tid);
            _ = ptrace(pt_setoptions, tid as i32, 0, 0x8); // PTRACE_O_TRACECLONE；不要 EXITKILL：我们没了它照样跑
            const sig = #trunc(u32, (status >> 8) & 0xff);
            if (sig != 19) { // 正好先到了别的信号：我们的 SIGSTOP 还在路上
                d.stop_sent.push(d.a, tid);
                if (tid == pid) { d.pending_exception = true; d.pending_sig = sig; }
                else d.delayed.push(d.a, .{ .tid, .status });
            } else if (tid != pid) d.parked.push(d.a, tid);
        }
    }
    if (!d.tids.items.contains(pid)) return error.not_found;
    const path = fmt.alloc_print(t, $"/proc/{pid}/mem\x00").ptr as [*:0]const u8;
    d.mem_fd = posix.open(path, 2, 0); // O_RDWR
    if (d.mem_fd < 0) return error.access_denied;
    if (d.primary.elf_dyn) d.primary.base = main_map_base(d.a, pid, exe) catch 0;
}

// 放手：断点、观察点都拿掉，撞上了还没报的退回去重跑那条指令，信号还给它，然后它就和没附加过一样接着跑
fn let_go(d: *Debugger) void {
    for *b in d.bps.items { os_remove(d, b); }
    const stopped = d.tid;
    for tid in d.tids.items {
        const id = tid as i32;
        for w in d.watches.items { set_watch_thread(id, w, false) catch {}; }
        var sig: u32 = if (tid == stopped and d.pending_exception) d.pending_sig else 0;
        for s in d.delayed.items {
            if (s.tid != tid) continue;
            const got = #trunc(u32, (s.status >> 8) & 0xff);
            if (got == sigtrap) {
                d.tid = tid;
                const at = os_reg(d, .rip) catch 0;
                if (at != 0 and bp_at(d, at - 1) != null) set_rip(d, at - 1) catch {};
            } else if (got != 19) sig = got;
        }
        if (remove_tid(&d.stop_sent, tid)) { // 我们发的 SIGSTOP 它还没收到：等它到了再放，不然一放开就停住了
            var status: i32 = 0;
            var pass = sig;
            sig = 0;
            while (ptrace(pt_cont, id, 0, pass as u64) == 0
                    and wait_thread(id, &status) > 0
                    and (status & 0xff) == 0x7f) {
                const got = #trunc(u32, (status >> 8) & 0xff);
                if (got == 19) break;
                pass = if (got == sigtrap) 0 else got;
            }
        }
        _ = ptrace(17, id, 0, sig as u64); // PTRACE_DETACH
    }
}

// 这个会话里下一个停下的线程。自己起的在自己的进程组里，按组等；附加上去的可能和我们、和我们别的孩子一个组，
// 按组等会把它们的退出收走：一个个问，没有就睡一会儿
fn wait_session(d: *Debugger, status: *i32) i32 {
    if (!d.attached) return wait_thread(0 - (d.pid as i32), status);
    var nap: u64 = 50; // 微秒
    while (true) {
        var alive = false;
        for tid in d.tids.items {
            const got = waitpid(tid as i32, status, wall | 1); // WNOHANG
            if (got > 0) return got;
            alive = alive or got == 0 or posix.errno() == 4;
        }
        if (!alive) return -1;
        io.blocking().sleep(.from_us(nap)) catch {};
        nap = #min(nap * 2, 2000);
    }
}

/// 现在有哪些线程（重新数一遍）
pub fn os_list_threads(d: *Debugger) !void {
    d.tids.clear();
    var arena = mem.Arena.init(d.a);
    defer arena.deinit();
    const t = arena.allocator();
    const all = try io.blocking().read_dir(t, fmt.alloc_print(t, $"/proc/{d.pid}/task"));
    for e in all { d.tids.push(d.a, fmt.parse_int(u32, e.name, 10) catch continue); }
    if (all.len != 1) return;
    // 结束了、起它的还没收尸（wait）的：只剩主线程这一条，状态是 Z。当作没有线程了
    const text = os_read_file(t, fmt.alloc_print(t, $"/proc/{d.pid}/stat")) ?? "";
    const shut = text.last_index_of(")") ?? return;
    if (text[shut..].starts_with(") Z") or text[shut..].starts_with(") X")) d.tids.clear();
}

pub fn os_hold(d: *Debugger) bool {
    if (ptrace(16, d.tid as i32, 0, 0) != 0) return false; // PTRACE_ATTACH
    var status: i32 = 0;
    return waitpid(d.tid as i32, &status, wall) == d.tid as i32;
}

pub fn os_release(d: *Debugger) void {
    _ = ptrace(17, d.tid as i32, 0, 0); // PTRACE_DETACH
}

pub fn os_thread_info(d: *Debugger, a: mem.Allocator) ThreadInfo {
    var out = ThreadInfo{ .tid = d.tid };
    const text = os_read_file(a, fmt.alloc_print(a, $"/proc/{d.pid}/task/{d.tid}/stat")) ?? return out;
    const open = text.index_of("(") ?? return out; // 号 (名字) 状态 …：名字里可能有空格、括号
    const shut = text.last_index_of(")") ?? return out;
    out.name = text[open + 1 .. shut];
    var words = text[shut + 1 ..].split(" ");
    var i: usize = 0;
    var ticks: u64 = 0;
    while (words.next()) |w| {
        if (w.len == 0) continue;
        i += 1;
        if (i == 12 or i == 13) ticks += fmt.parse_int(u64, w, 10) catch 0; // utime、stime，1/100 秒
    }
    out.cpu = ticks as f64 / 100;
    return out;
}

pub const os_busy_min: u64 = 30_000; // 纳秒

/// 选中的线程一共跑了多少纳秒：两次一样就是中间没跑过
pub fn os_busy(d: *Debugger) ?u64 {
    var path: [80]u8 = undefined;
    const text = fmt.buf_print(&path, $"/proc/{d.pid}/task/{d.tid}/schedstat\x00") catch return null;
    const fd = posix.open(text.ptr as [*:0]const u8, 0, 0);
    if (fd < 0) return null;
    defer _ = close(fd);
    var buf: [96]u8 = undefined;
    const n = posix.pread(fd, &buf, buf.len, 0);
    if (n <= 0) return null;
    const line = buf[0 .. n as usize];
    return fmt.parse_int(u64, line[0 .. line.index_of(" ") ?? return null], 10) catch null;
}

/// 选中的线程此刻是不是在跑（排着队等处理器的也算）。停一下、放开也要它自己跑一点，机器满载时这一点会超过 os_busy_min：
/// 只看跑了多久的话，睡着的线程采过一次就一轮接一轮地当成在跑
pub fn os_running(d: *Debugger) bool {
    var path: [80]u8 = undefined;
    const text = fmt.buf_print(&path, $"/proc/{d.pid}/task/{d.tid}/stat\x00") catch return true;
    const fd = posix.open(text.ptr as [*:0]const u8, 0, 0);
    if (fd < 0) return false;
    defer _ = close(fd);
    var buf: [128]u8 = undefined; // 号 (名字) 状态 …：名字最多 15 个字节
    const n = posix.pread(fd, &buf, buf.len, 0);
    if (n <= 0) return false;
    const line = buf[0 .. n as usize];
    return line[line.last_index_of(")") ?? return true ..].starts_with(") R");
}

/// 从 sp 起把栈拷进 buf，给拷了多少
pub fn os_copy_stack(d: *Debugger, sp: u64, buf: []u8) usize {
    const n = posix.pread(d.mem_fd, buf.ptr, buf.len, #bit_cast(i64, sp));
    return if (n > 0) n as usize else 0;
}

pub fn os_prepare(d: *Debugger) void {
    os_refresh(d);
}

pub fn os_close(d: *Debugger) void {
    if (posix.darwin) return;
    if (d.attached and d.pid != 0 and !d.done) {
        let_go(d);
        d.done = true;
    }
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

pub fn os_insert(d: *Debugger, bp: *Breakpoint) !void {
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

fn get_regs(d: *Debugger, regs: *[27]u64) !void {
    if (ptrace(pt_getregs, d.tid as i32, 0, #int_from_ptr(regs)) != 0) return error.system_error;
}

fn set_rip(d: *Debugger, rip: u64) !void {
    var regs: [27]u64 = undefined;
    try get_regs(d, &regs);
    regs[r_rip] = rip;
    if (ptrace(pt_setregs, d.tid as i32, 0, #int_from_ptr(&regs)) != 0) return error.system_error;
}

pub fn os_reg(d: *Debugger, r: Reg) !u64 {
    if (posix.darwin) return error.unsupported;
    var regs: [27]u64 = undefined;
    try get_regs(d, &regs);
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

pub fn os_read(d: *Debugger, a: mem.Allocator, addr: u64, n: usize) ![]u8 {
    const buf = mem.alloc(a, u8, n);
    errdefer mem.free(a, buf);
    if (!os_mem_read(d, addr, buf)) {
        return error.system_error;
    }
    return buf;
}

fn bp_at(d: *Debugger, addr: u64) ?usize {
    for b, i in d.bps.items, [0..) { if (b.addr == addr) return i; }
    return null;
}

pub fn os_interrupt(d: *Debugger) bool {
    if (posix.darwin) return false;
    return kill(d.pid as i32, 19) == 0;
}

fn remove_tid(ids: *RawList(u32), tid: u32) bool {
    for id, i in ids.items, [0..) {
        if (id == tid) {
            ids.swap_remove(i);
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
fn park_peers(d: *Debugger) !void {
    if (!supported_host) return error.unsupported;
    var i: usize = 0;
    while (i < d.tids.items.len) {
        const id = d.tids.items[i];
        var held = id == d.tid;
        for t in d.parked.items { held = held or t == id; }
        for s in d.delayed.items { held = held or s.tid == id; }
        if (held) {
            i += 1;
            continue;
        }
        var fresh = false;
        for t in d.fresh_tids.items { fresh = fresh or t == id; }
        var sent = false;
        for t in d.stop_sent.items { sent = sent or t == id; }
        if (!fresh and !sent) {
            if (syscall(sys_tgkill, d.pid as isize, id as isize, 19 as isize) == 0) {
                d.stop_sent.push(d.a, id);
            } else if (posix.errno() != 3) return error.system_error;
        }
        var status: i32 = 0;
        const got = wait_thread(id as i32, &status);
        if (got < 0 and posix.errno() != 10) return error.system_error;
        if (got < 0 or (status & 0xff) != 0x7f) {
            _ = remove_tid(&d.fresh_tids, id);
            _ = remove_tid(&d.stop_sent, id);
            d.tids.swap_remove(i);
            continue;
        }
        if ((status >> 8) & 0xff == 19) {
            _ = remove_tid(&d.stop_sent, id);
            if (remove_tid(&d.fresh_tids, id)) {
                for w in d.watches.items { (try set_watch_thread(id as i32, w, true)); }
            }
            d.parked.push(d.a, id);
        } else {
            d.delayed.push(d.a, .{ .tid = id, .status });
        }
        i += 1;
    }
}

fn release_peers(d: *Debugger) !void {
    while (d.parked.pop()) |id| {
        if (ptrace(pt_cont, id as i32, 0, 0) != 0 and posix.errno() != 3) return error.system_error;
    }
}

// 等子进程的下一次停下，翻成事件。single：这是单步请求之后
fn wait_event(d: *Debugger, single: bool) !Event {
    var status: i32 = 0;
    var tid: i32 = 0;
    wait: while (true) {
        if (!single and d.delayed.items.len != 0) {
            const saved = d.delayed.remove(0);
            tid = saved.tid as i32;
            status = saved.status;
        } else {
            // 越过 int3 时只等当前线程。新线程的初始停顿可能先于父线程的 clone 事件到，不能提前放它跑过断点。
            tid = if (single) wait_thread(d.tid as i32, &status) else wait_session(d, &status);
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
            for t in d.tids.items { known = known or t == nt; }
            if (!known) {
                d.tids.push(d.a, nt);
                d.fresh_tids.push(d.a, nt); // 它的初始 SIGSTOP 还没到
                for w in d.watches.items { set_watch_thread(nt as i32, w, true) catch {}; }
            }
            if (single) {
                d.tid = tid as u32;
                try park_peers(d);
                return .stepped;
            }
            _ = ptrace(pt_cont, tid, 0, 0);
            continue;
        }
        var is_new = true; // 新线程初始的 SIGSTOP（有可能比 clone 事件先到）
        for t in d.tids.items { is_new = is_new and t != tid as u32; }
        if (sig_here == 19 and is_new) { // SIGSTOP
            d.tids.push(d.a, tid as u32);
            for w in d.watches.items { set_watch_thread(tid, w, true) catch {}; }
            _ = ptrace(pt_cont, tid, 0, 0);
            continue;
        }
        if (sig_here == 19) { // clone 事件先到过的新线程，它初始的 SIGSTOP 现在才到：放行
            for t, i in d.fresh_tids.items, [0..) {
                if (t == tid as u32) {
                    d.fresh_tids.swap_remove(i);
                    for w in d.watches.items { (try set_watch_thread(tid, w, true)); }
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
        try park_peers(d);
        if (sig_here == 19 and #atomic_rmw(&d.interrupt_pending, .xchg, 0, .acq_rel) != 0) return .paused;
        const sig = sig_here;
        var regs: [27]u64 = undefined;
        try get_regs(d, &regs);
        const rip = regs[r_rip];
        if (sig == sigtrap) {
            if (watch_hit(d)) |wid| return .{ .watchpoint = wid };
            if (bp_at(d, rip - 1)) |i| { // 执行了断点的 int3：rip 退回它的地址、拿掉 int3
                const bp = &d.bps.items[i];
                if (bp.inserted) {
                    os_remove(d, bp);
                    try set_rip(d, bp.addr);
                    d.at_bp = bp.addr;
                    return .{ .breakpoint = bp.id };
                }
            }
            if (single) return .stepped;
            var op: [1]u8 = .{0};
            if (unwind_read(d, rip - 1, &op) and op[0] == 0xcc) d.past_trap = rip; // 程序自己的 int3
            return .{ .exception = .{ .code = sig, .address = rip, .first_chance = true } };
        }
        d.pending_exception = true;
        d.pending_sig = sig;
        return .{ .exception = .{ .code = sig, .address = rip, .first_chance = true } };
    }
}

pub fn os_resume(d: *Debugger, single: bool) !Event {
    if (posix.darwin) return error.unsupported;
    if (d.done) return error.bad_state;
    var sig: u64 = 0;
    if (d.pending_exception) sig = d.pending_sig as u64;
    d.pending_exception = false;
    d.past_trap = 0;
    var cur: ?usize = null; // 停着的断点：先拿掉 int3 单步越过它，再插回去
    if (d.at_bp) |stopped| {
        for b, i in d.bps.items, [0..) {
            if (b.addr == stopped) cur = i;
        }
    }
    d.at_bp = null;
    if (cur) |idx| {
        const stopped = d.bps.items[idx].addr;
        os_remove(d, &d.bps.items[idx]); // 已经拿掉了（命中时），再拿一次无害
        if (ptrace(pt_singlestep, d.tid as i32, 0, sig) != 0) return error.system_error;
        sig = 0;
        const ev = try wait_event(d, true);
        if (!d.done) {
            for *b in d.bps.items {
                if (b.addr == stopped) (try os_insert(d, b));
            }
        }
        if (single) return ev;
        switch (ev) {
            .stepped => {},
            else => return ev,
        }
    } else if (single) {
        if (ptrace(pt_singlestep, d.tid as i32, 0, sig) != 0) return error.system_error;
        return try wait_event(d, true);
    }
    try release_peers(d);
    if (ptrace(pt_cont, d.tid as i32, 0, sig) != 0) return error.system_error;
    return try wait_event(d, false);
}

// ---------------------------------------------------------------- 符号（DWARF）和栈

pub fn os_locations(d: *Symbols, out: mem.Allocator, addr: u64, frames: *RawList(Frame)) bool {
    if (posix.darwin) return false;
    if (addr < d.base) return false;
    const relative = addr - d.base;
    if (d.dwarf != null) {
        if (d.dwarf.lookup(out, relative, frames) catch false) return true;
        frames.clear();
    }
    // 没有 DWARF 的函数（运行时里汇编写的协程跳板 bs_ctx_start 等）退回 ELF 符号表：只有名字，没有行号
    const img = d.elf_image ?? return false;
    // 不在代码里的：全局变量、接口的表（同 PDB 的公共符号）
    const name = (if (img.contains_code(relative)) img.function_at(relative)
        else if (img.loads(relative, false)) img.object_at(relative) else null) ?? return false;
    frames.push(out, .{ .func = mem.dupe(out, u8, name) });
    return true;
}

// 对得上这个名字的函数的入口（frame.name_match），都加进 all
pub fn os_find_functions(
    d: *Symbols, name: []const u8, a: mem.Allocator, all: *RawList(u64), inlined: ?*RawList(u64) = null
) !void {
    if (posix.darwin) return error.unsupported;
    if (d.dwarf == null) return error.no_symbols;
    d.dwarf.functions_named(a, name, all, inlined) catch return error.no_symbols;
    for *addr in all.items { addr.* += d.base; }
    if (inlined) |x| { for *addr in x.items { addr.* += d.base; } }
}

// 最后一段是 typed 开头的函数的名字
pub fn os_functions_like(
    d: *Symbols, a: mem.Allocator, typed: []const u8, most: usize, names: *RawList([]const u8)
) !void {
    if (posix.darwin) return error.unsupported;
    if (d.dwarf == null) return error.no_symbols;
    d.dwarf.functions_like(a, typed, most, names) catch return error.no_symbols;
}

// 入口在 entry 的函数的签名（name 在 PDB 那边用，这里按地址找就够）
pub fn os_signature(d: *Symbols, out: mem.Allocator, name: []const u8, entry: u64) !?Signature {
    _ = name;
    if (posix.darwin) return error.unsupported;
    if (d.dwarf == null) return error.no_symbols;
    return d.dwarf.signature_at(out, entry - d.base) catch return error.no_symbols;
}

// 全局变量：地址（进程里的）和类型号
pub fn os_find_global(d: *Symbols, name: []const u8) !?DataAt {
    if (d.dwarf == null) return error.no_symbols;
    const v = (d.dwarf.find_global(name) catch return error.no_symbols) ?? return null;
    return .{ .address = v.address + d.base, .type_index = v.type_ref };
}

pub fn os_find_line(d: *Symbols, file: []const u8, line: u32, a: mem.Allocator, all: *RawList(u64)) !?u64 {
    if (posix.darwin) return error.unsupported;
    if (d.dwarf == null) return error.no_symbols;
    const at = (d.dwarf.find_line(a, file, line, all) catch return error.no_symbols) ?? return null;
    for *addr in all.items { addr.* += d.base; }
    return at + d.base;
}

fn mem_callback(ctx: ?*anyopaque, addr: u64, buf: []u8) bool {
    const d: *Debugger = #ptr_from_int(*Debugger, #int_from_ptr(ctx.!));
    return unwind_read(d, addr, buf);
}

// 按 /proc/<pid>/maps 把每个文件映射的映像（主程序、libc、ld.so……）的 .eh_frame 读进来
pub fn os_refresh(d: *Debugger) void {
    if (posix.darwin or d.eh_loaded or (d.done and !d.observing)) return;
    d.eh_loaded = true;
    const a = mem.c_allocator();
    var p: RawList(u8) = .{};
    defer p.deinit(a);
    p.append_slice(a, "/proc/");
    push_num(&p, a, d.pid);
    p.append_slice(a, "/maps");
    const maps = os_read_file(a, p.items) ?? return;
    for *mod in d.eh_mods.items { mod.live = false; }
    var seen = List([]const u8).init(a); // 已经处理过的路径（切片指回 maps）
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
        for sp in seen.items {
            if (sp == path) dup = true;
        }
        if (dup) continue;
        seen.push(path);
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
            for c in l2[0..dash] { s0 = s0 * 16 + hex_val(c); }
            var e0: u64 = 0;
            for c in l2[dash + 1 .. sp] { e0 = e0 * 16 + hex_val(c); }
            if (s0 < lo) lo = s0;
            if (e0 > hi) hi = e0;
        }
        if (!executable) continue;
        var known = false;
        for *m in d.eh_mods.items {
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
        for lib, j in d.libraries.items, [0..) {
            if (lib.lo == old.lo) {
                d.libraries.swap_remove(j);
                lib.deinit();
                mem.destroy(a, lib);
                break;
            }
        }
        mem.free(a, old.path);
        mem.free(a, old.bytes);
    }
    seen.deinit();
    mem.free(a, maps);
}

// 所有的 FDE 按起点排好：一个栈要查几十次，每次从头扫太慢（12-23：0.4 秒只采到 7 个栈）
fn sorted_fdes(a: mem.Allocator, s: eh_frame.Section) []eh_frame.Fde {
    var out: RawList(eh_frame.Fde) = .{};
    var at: usize = 0;
    while (true) {
        const e = eh_frame.fde_at(s, at);
        if (e.begin) |b| out.push(a, .{ .begin = b, .at = at as u32 });
        if (e.next == 0) break;
        at = e.next;
    }
    out.items.sort_by(|x, y| => x.begin < y.begin);
    return out.to_owned_slice(a);
}

fn add_image(d: *Debugger, a: mem.Allocator, path: []const u8, lo: u64, hi: u64) !void {
    const bytes = os_read_file(a, path) ?? return error.not_found;
    errdefer mem.free(a, bytes);
    const img = elf.parse(bytes) catch return error.no_symbols;
    const bias = img.load_bias(lo) catch return error.no_symbols;
    const name = mem.dupe(a, u8, path);
    var m = EhMod{ .lo, .hi, .path = name, .bytes };
    const data = img.section(".eh_frame") catch "";
    if (data.len != 0) {
        if (img.section_addr(".eh_frame") catch null) |addr| {
            m.section = .{ .data, .addr, .bias };
            m.fdes = sorted_fdes(a, m.section);
            m.section.fdes = m.fdes;
        }
    }
    d.eh_mods.push(d.a, m);
    if (bias == d.primary.base) return;
    var inflated: RawList([]u8) = .{}; // 解压出来的调试段：交给这个库的 Symbols（它放）
    var kept = false;
    defer if (!kept) {
        for b in inflated.items { mem.free(a, b); }
        inflated.deinit(a);
    };
    const secs = img.dwarf_sections(a, &inflated) catch return;
    if (secs.info.len == 0) return;
    const lib = mem.create(a, Symbols);
    lib.* = .{ .a, .lo, .hi, .base = bias, .elf_image = img };
    lib.dwarf = Dwarf.open(a, secs) catch {
        mem.destroy(a, lib);
        return;
    };
    lib.files = inflated;
    kept = true;
    d.libraries.push(d.a, lib);
}

// 调用栈：先按 .eh_frame 的 CFI 展开（穿过没有帧指针的 libc）；某一层没有 CFI 的退回帧指针链（第一层还处理函数入口、push rbp 之后、ret 这几个帧指针还没建好的位置）
pub fn os_stack(d: *Debugger, a: mem.Allocator, max: usize) ![]StackFrame {
    if (posix.darwin) return error.unsupported;
    return os_unwind(d, a, try os_frame(d), max);
}

// 从最里面那一层 top 起展开
pub fn os_unwind(d: *Debugger, a: mem.Allocator, top: StackFrame, max: usize) ![]StackFrame {
    if (posix.darwin) return error.unsupported;
    os_refresh(d);
    var others = top.regs;
    var regs = eh_frame.Regs{ .rip = top.pc, .rsp = top.rsp, .rbp = top.rbp, .others = &others };
    const m = unwind.Mem{ .ctx = d, .read = mem_callback };
    var out = List(StackFrame).init(a);
    var first = true;
    while (out.items.len < max) {
        others[6] = regs.rbp;
        others[7] = regs.rsp;
        // 调用以后还在的：rbx、rbp、rsp、r12 … r15
        const known: u16 = if (first) top.known else 0xf0c8;
        out.push(.{
            .pc = regs.rip,
            .rsp = regs.rsp,
            .rbp = regs.rbp,
            .regs = others,
            .known,
            .past = first and top.past
        });
        if (out.items.len == max) break;
        var ok = false;
        const inside = first and top.known == 0xffff; // 停在这条指令上；协程的栈顶是切走时的返回地址，同外层的
        const probe = if (inside) regs.rip else regs.rip - 1;
        for em in d.eh_mods.items {
            if (probe >= em.lo and probe < em.hi) {
                if (em.section) |section| ok = eh_frame.step(section, m, &regs, !inside);
                break;
            }
        }
        if (!ok) ok = frame_chain_step(d, m, &regs, first); // 没有 CFI：帧指针链
        first = false;
        if (!ok or regs.rip == 0) break;
    }
    return out.to_owned_slice();
}

// 帧指针链的一步：函数入口 / push rbp / ret 上返回地址在栈上的位置不同（只有第一层会碰到）；其余 [rbp] 是上一层的 rbp、[rbp+8] 是返回地址
fn frame_chain_step(d: *Debugger, m: unwind.Mem, regs: *eh_frame.Regs, first: bool) bool {
    var w: [16]u8 = undefined;
    if (first) {
        var code: [3]u8 = undefined;
        if (os_mem_read(d, regs.rip, &code)) {
            var ra_at: u64 = 0;
            if (code[0] == 0x55 or code[0] == 0xc3) ra_at = regs.rsp
            else if (code[0] == 0x48 and code[1] == 0x89 and code[2] == 0xe5) ra_at = regs.rsp + 8;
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

pub fn os_type_info(d: *Symbols, out: mem.Allocator, ti: u32) !TypeInfo {
    if (posix.darwin) return error.unsupported;
    if (d.dwarf == null) return error.no_symbols;
    return d.dwarf.type_info(out, ti) catch return error.no_symbols;
}

pub fn os_fields(d: *Symbols, out: mem.Allocator, ti: u32) ![]Field {
    if (posix.darwin) return error.unsupported;
    if (d.dwarf == null) return error.no_symbols;
    return d.dwarf.fields(out, ti) catch return error.no_symbols;
}

// 枚举类型里值是 value 的成员叫什么；名字指着调试信息，不用拷
pub fn os_enum_name(d: *Symbols, ti: u32, value: u64) ?[]const u8 {
    if (d.dwarf == null) return null;
    return d.dwarf.enum_name(ti, value) catch null;
}

// 反过来：叫这个名字的成员的值
pub fn os_enum_value(d: *Symbols, ti: u32, name: []const u8) ?u64 {
    if (d.dwarf == null) return null;
    return d.dwarf.enum_value(ti, name) catch null;
}

// pc_now 已由上层把非顶帧的返回地址移回调用指令，查展开规则时不再减一。
fn locals_cfa(d: *Debugger, pc_now: u64, rsp: u64, rbp: u64) ?u64 {
    os_refresh(d);
    for em in d.eh_mods.items {
        if (pc_now >= em.lo and pc_now < em.hi) {
            return eh_frame.frame_address(em.section ?? return null, .{ .rip = pc_now, .rsp, .rbp });
        }
    }
    return null;
}

// addr 所在的函数从哪到哪：照 .eh_frame，没有调试信息的库也有
pub fn os_function_range(d: *Debugger, addr: u64) ?[2]u64 {
    os_refresh(d);
    for em in d.eh_mods.items {
        if (addr >= em.lo and addr < em.hi) return eh_frame.function_at(em.section ?? return null, addr);
    }
    return null;
}

// DWARF 编号的寄存器在 user_regs_struct 里的下标
const dwarf_regs = [_]usize{ r_rax, r_rdx, r_rcx, r_rbx, r_rsi, r_rdi, r_rbp, r_rsp, 9, 8, 7, 6, 3, 2, 1, 0 };

fn holds(frame: *const StackFrame, i: usize) bool {
    return i < 16 and frame.known >> #trunc(u4, i) & 1 != 0;
}

// 选中的线程最里面那一层
pub fn os_frame(d: *Debugger) !StackFrame {
    if (posix.darwin) return error.unsupported;
    var raw: [27]u64 = undefined;
    try get_regs(d, &raw);
    var out = StackFrame{
        .pc = raw[r_rip], .rsp = raw[r_rsp], .rbp = raw[r_rbp], .known = 0xffff, .past = d.past_trap == raw[r_rip]
    };
    for *x, i in &out.regs, [0..) { x.* = raw[dwarf_regs[i]]; }
    return out;
}

/// pc 所在的函数里叫 name 的变量声明在哪一行（现在还没走到那里）；没有是 null
pub fn os_local_line(d: *Debugger, s: *Symbols, out: mem.Allocator, pc: u64, name: []const u8) ?u32 {
    _ = .{ d, out };
    return if (s.dwarf == null or pc < s.base) null else s.dwarf.local_line(pc - s.base, name);
}

// 帧基址按 DW_AT_frame_base 选择，寄存器按 AMD64 psABI 的 DWARF 编号取。
pub fn os_locals(
    d: *Debugger, s: *Symbols, @arena out: mem.Allocator, pc_now: u64, frame: *const StackFrame, site: usize
) ![]LocalValue {
    if (posix.darwin) return error.unsupported;
    if (s.dwarf == null) return error.no_symbols;
    if (pc_now < s.base) return error.not_found;
    const vars = s.dwarf.locals_at(out, pc_now - s.base, site) catch return error.no_symbols;
    var vals = List(LocalValue).init(out);
    var cfa: ?u64 = null;
    for v in vars {
        const ti = os_type_info(s, out, v.type_ref) catch continue;
        const gone = lost_value(s, v.name, v.is_param, ti, v.type_ref);
        if (v.lost) {
            vals.push(gone);
            continue;
        }
        if (v.constant) |bits| {
            vals.push(register_value(d, s, out, v.name, v.is_param, ti, v.type_ref, bits));
            continue;
        }
        if (v.halves) |two| {
            if (!holds(frame, two[0]) or !holds(frame, two[1])) {
                vals.push(gone);
                continue;
            }
            vals.push(register_pair(
                d, s, out, v.name, v.is_param, ti, v.type_ref, frame.regs[two[0]], frame.regs[two[1]]
            ));
            continue;
        }
        var base = frame.rbp;
        if (v.frame_cfa) {
            if (cfa == null) cfa = locals_cfa(d, pc_now, frame.rsp, frame.rbp);
            if (cfa == null) {
                vals.push(gone);
                continue;
            }
            base = cfa;
        } else if (v.reg ?? v.base_reg) |code| {
            if (!holds(frame, code)) {
                vals.push(gone);
                continue;
            }
            base = frame.regs[code];
            if (v.reg != null) {
                vals.push(register_value(
                    d, s, out, v.name, v.is_param, ti, v.type_ref, base,
                    if (frame.known == 0xffff) #trunc(u8, code as usize) else null
                ));
                continue;
            }
        }
        const addr = local_address(d, base, v.fbreg, v.indirect);
        vals.push(if (addr) |at| read_value(d, s, out, v.name, v.is_param, at, ti, v.type_ref) else gone);
    }
    return vals.to_owned_slice();
}

pub fn os_regs(d: *Debugger) !unwind.Regs {
    var regs: [27]u64 = undefined;
    try get_regs(d, &regs);
    var r = unwind.Regs.init();
    r.rip = regs[r_rip];
    r.r[4] = regs[r_rsp];
    r.r[5] = regs[r_rbp];
    return r;
}

// 函数体的开头：函数入口之后的第一条行记录（跳过序言）
pub fn os_body_addr(d: *Symbols, entry: u64) !?u64 {
    if (posix.darwin) return error.unsupported;
    if (d.dwarf == null) return error.no_symbols;
    if (entry < d.base) return null;
    var arena = mem.Arena.init(d.a);
    defer arena.deinit();
    const at = (d.dwarf.next_row_after(arena.allocator(), entry - d.base) catch return error.no_symbols);
    if (at == null) return null;
    return at + d.base;
}

// 观察点：struct user 里 u_debugreg 在偏移 848，PTRACE_POKEUSER 写 DR0～3、DR7
const dr_base: u64 = 848;

pub fn os_set_watch(d: *Debugger, w: Watch, on: bool) !void {
    if (posix.darwin) return error.unsupported;
    try set_watch_thread(d.tid as i32, w, on); // 停着的这个线程必须成功
    for t in d.tids.items {
        if (t != d.tid) (try set_watch_thread(t as i32, w, on));
    }
}

fn set_watch_thread(pid: i32, w: Watch, on: bool) !void {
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
    for w in d.watches.items {
        if ((dr6 >> w.slot) & 1 == 1) found = w.id;
    }
    if (found != null) _ = ptrace(pt_pokeuser, pid, dr_base + 6 * 8, 0);
    return found;
}

pub fn os_observe_dump(d: *Debugger) void {
    _ = d;
}

pub fn os_export_name(d: *Debugger, out: mem.Allocator, addr: u64) ?[]const u8 {
    _ = d;
    _ = out;
    _ = addr;
    return null; // ELF、Mach-O 的符号表在 os_locations 里看过了
}

/// 下一条要执行的指令换成 addr（选中的线程）
pub fn os_set_pc(d: *Debugger, addr: u64) !void {
    if (posix.darwin) return error.unsupported;
    return set_rip(d, addr);
}

// 改选中线程的一个通用寄存器（下标照 StackFrame.regs：DWARF 的编号）
pub fn os_set_reg(d: *Debugger, index: u8, value: u64) !void {
    if (posix.darwin) return error.unsupported;
    if (index >= 16) return error.read_only;
    var regs: [27]u64 = undefined;
    try get_regs(d, &regs);
    regs[dwarf_regs[index]] = value;
    if (ptrace(pt_setregs, d.tid as i32, 0, #int_from_ptr(&regs)) != 0) return error.system_error;
}

// 改正在看的进程（observe 打开的）的几个字节
pub fn os_poke(d: *Debugger, addr: u64, bytes: []const u8) !void {
    var path: [64]u8 = undefined;
    const text = try fmt.buf_print(&path, $"/proc/{d.pid}/mem\x00");
    const fd = posix.open(text.ptr as [*:0]const u8, 1, 0); // O_WRONLY
    if (fd < 0) return error.access_denied;
    defer _ = close(fd);
    if (posix.pwrite(fd, bytes.ptr, bytes.len, addr as i64) != bytes.len as isize) return error.access_denied;
}

// ---------------------------------------------------------------- 调用被调试程序里的函数（call.bsl）

const regs_size = 27 * 8; // user_regs_struct
const fp_size = 512; // user_fpregs_struct（FXSAVE 的样子：xmm0 在 160）

/// 停着的线程的全部寄存器（含浮点），原样存起来、改几个、放回去
pub fn os_thread_state(d: *Debugger, a: mem.Allocator) ![]u8 {
    if (posix.darwin or d.dump != null) return error.unsupported;
    const b = mem.alloc(a, u8, regs_size + fp_size);
    errdefer mem.free(a, b);
    if (ptrace(pt_getregs, d.tid as i32, 0, #int_from_ptr(b.ptr)) != 0) return error.system_error;
    if (ptrace(pt_getfpregs, d.tid as i32, 0, #int_from_ptr(b.ptr) + regs_size) != 0) return error.system_error;
    return b;
}

pub fn os_set_thread_state(d: *Debugger, state: []const u8) !void {
    if (posix.darwin) return error.unsupported;
    if (ptrace(pt_setregs, d.tid as i32, 0, #int_from_ptr(state.ptr)) != 0) return error.system_error;
    if (ptrace(pt_setfpregs, d.tid as i32, 0, #int_from_ptr(state.ptr) + regs_size) != 0) return error.system_error;
}

/// 寄存器在那一块里的位置
pub fn os_state_at(r: CallReg) usize {
    return switch (r) {
        .rax => r_rax * 8, .rcx => r_rcx * 8, .rdx => r_rdx * 8, .rsp => r_rsp * 8, .rsi => r_rsi * 8,
        .rdi => r_rdi * 8,
        .r8 => 9 * 8,
        .r9 => 8 * 8,
        .rip => r_rip * 8,
        .xmm0 => regs_size + 160,
    };
}

/// 改成去调用以前这个系统还要动的：orig_rax 写成 -1。停在被信号打断的系统调用里时，内核继续前会看它决定要不要
/// 把 rip 退回去重做那次系统调用——我们改了 rip，不能让它退（放回原来的寄存器以后照旧重做）
pub fn os_state_for_call(state: []u8) void {
    mem.write(u64, state[15 * 8 ..].ptr, ~(0 as u64), .little);
}
