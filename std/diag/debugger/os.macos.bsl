// macOS arm64：进程控制经 Xcode 自带的 debugserver，本地协议见 debugserver.bsl。
// .bsl 的断点、行号、类型和变量仍由调试器自己从 Mach-O 与 dSYM 解出。
import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList};
import std.io;
import std.io.process;
import std.sys.posix;
import .debugserver as remote_protocol;
import ..sym.frame.{Frame, TypeInfo, Field, Signature};
import ..sym.unwind;

pub fn os_load_symbols(d: *Symbols, exe: []const u8) !void {
    load_macho(d, exe, null) catch |e| {
        io.eprintln($"error: reading Mach-O and dSYM for {exe}: {#error_name(e)}");
        return e;
    };
}

extern fn kill(pid: i32, sig: i32) i32;

fn loaded_images(s: *remote_protocol.Session, a: mem.Allocator) ![]const remote_protocol.LoadedImage {
    const raw = s.request(
        a, "jGetLoadedDynamicLibrariesInfos:{\"fetch_all_solibs\":true}"
    ) catch return error.system_error;
    return remote_protocol.images(a, raw) catch return error.no_symbols;
}

// 与 Xcode 的 LLDB 和 build.sh 使用同一个系统签名的服务，兼容只安装命令行工具的机器。
fn server_path(a: mem.Allocator) ![]const u8 {
    const fs = io.blocking();
    if (process.env_var(a, "LLDB_DEBUGSERVER_PATH") catch null) |path| {
        if (path.starts_with("/") and io.exists(fs, path)) return path;
    }
    if (process.run(fs, a, .{
        .argv = &.{ "/usr/bin/xcrun", "--find", "debugserver" },
        .stdout = .pipe,
        .stderr = .pipe
    })) |found| {
        var server = found;
        defer server.deinit(a);
        const path = server.stdout.trim();
        if (server.code == 0 and path.len != 0 and io.exists(fs, path)) return mem.dupe(a, u8, path);
    } else |_| {}
    var sdk = process.run(fs, a, .{
        .argv = &.{ "/usr/bin/xcode-select", "-p" },
        .stdout = .pipe,
        .stderr = .pipe
    }) catch return error.unsupported;
    defer sdk.deinit(a);
    if (sdk.code != 0) return error.unsupported;
    for rel in ([_][]const u8{
        "../SharedFrameworks/LLDB.framework/Versions/A/Resources/debugserver",
        "../SharedFrameworks/LLDB.framework/Resources/debugserver",
        "Library/PrivateFrameworks/LLDB.framework/Resources/debugserver",
        "usr/libexec/debugserver",
    }) {
        const path = fmt.alloc_print(a, $"{sdk.stdout.trim()}/{rel}");
        if (io.exists(fs, path)) return path;
    }
    io.eprintln("error: cannot find Xcode debugserver (set LLDB_DEBUGSERVER_PATH)");
    return error.unsupported;
}

fn handshake(s: *remote_protocol.Session, a: mem.Allocator, packet: []const u8) ![]const u8 {
    const reply = s.request(a, packet) catch |e| {
        io.eprintln($"error: debugserver {packet}: {#error_name(e)}");
        return error.launch_failed;
    };
    if (reply.starts_with("E")) {
        io.eprintln($"error: debugserver {packet}: {reply}");
        return error.launch_failed;
    }
    return reply;
}

pub fn os_launch(d: *Debugger, exe: []const u8, args: []const u8, how: *const Launch) !void {
    var scratch = mem.Arena.init(mem.c_allocator());
    defer scratch.deinit();
    const a = scratch.allocator();
    const tool = try server_path(a);
    const line = fmt.alloc_print(a, $"_ {args}");
    var parsed = process.split_command_line(a, line) catch return error.out_of_memory;
    defer parsed.deinit(a);
    const s = mem.create(d.a, remote_protocol.Session);
    s.* = remote_protocol.Session.launch(a, tool, exe, parsed.list[1..], how.cwd, how.env) catch |e| {
        mem.destroy(d.a, s);
        io.eprintln($"error: starting {tool}: {#error_name(e)}");
        return error.launch_failed;
    };
    d.remote = s; // 之后都由 os_close 收
    if (d.capture) {
        var fds: [2]i32 = undefined;
        if (posix.pipe_cloexec(&fds) != 0) return error.system_error;
        d.output = .{ .handle = fds[0] as i64 };
        s.output = .{ .handle = fds[1] as i64 };
    }
    // 已连接的 fd 上，debugserver 启动目标后的第一个请求应为 qLaunchSuccess。
    // 先读启动错误，避免把后续的断开连接误报为查不到进程号。
    _ = try handshake(s, a, "qLaunchSuccess");
    try adopt(d, s, a);
}

// 停在头一次停下的地方：进程号、线程、装着哪些映像。附加上去的，程序的符号照它报的路径读
fn adopt(d: *Debugger, s: *remote_protocol.Session, a: mem.Allocator) !void {
    _ = try handshake(s, a, "qSupported:");
    const info = try handshake(s, a, "qProcessInfo");
    const pid = remote_protocol.field(info, "pid");
    if (pid == null) {
        io.eprintln("error: debugserver qProcessInfo returned no process id");
        return error.launch_failed;
    }
    d.pid = fmt.parse_int(u32, pid, 16) catch {
        io.eprintln("error: debugserver qProcessInfo returned an invalid process id");
        return error.launch_failed;
    };
    const stop = try handshake(s, a, "?");
    try threads_at_stop(d, a, stop);
    d.main_tid = d.tid;
    const loaded = try loaded_images(s, a);
    const exe_image = remote_protocol.executable(loaded) ?? return error.no_symbols;
    if (d.attached) os_load_symbols(&d.primary, exe_image.pathname) catch { // 没有符号也能看寄存器
        refresh_macho(d, loaded);
        return;
    };
    try relocate_macho(&d.primary, exe_image);
    refresh_macho(d, loaded);
}

/// 附加：debugserver 去附加，之后和它起的一样
pub fn os_attach(d: *Debugger, pid: u32) !void {
    if (kill(pid as i32, 0) != 0) return if (posix.errno() == 3) error.not_found else error.access_denied;
    var scratch = mem.Arena.init(mem.c_allocator());
    defer scratch.deinit();
    const a = scratch.allocator();
    const tool = try server_path(a);
    const s = mem.create(d.a, remote_protocol.Session);
    s.* = remote_protocol.Session.attach(a, tool, pid) catch {
        mem.destroy(d.a, s);
        return error.launch_failed;
    };
    d.remote = s; // 之后都由 os_close 收
    _ = s.request(a, "qSupported:") catch return error.access_denied; // 附加不上时服务器已经退了
    try adopt(d, s, a);
}

pub fn os_close(d: *Debugger) void {
    if (d.remote) |s| {
        if (d.attached and !d.done) {
            for *b in d.bps.items { os_remove(d, b); }
            for w in d.watches.items { os_set_watch(d, w, false) catch {}; }
            s.detach(d.a);
        }
        s.deinit();
        mem.destroy(d.a, s);
        d.remote = null;
    }
}

pub fn os_refresh(d: *Debugger) void {
    if (d.done or d.eh_loaded) return;
    const s = d.remote ?? return;
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const loaded = loaded_images(s, arena.allocator()) catch return;
    refresh_macho(d, loaded);
}

fn threads_at_stop(d: *Debugger, a: mem.Allocator, reply: []const u8) !void {
    if (reply.len < 3 or (reply[0] != 'T' and reply[0] != 'S')) return error.bad_state;
    const list = d.remote.!.request(a, "qfThreadInfo") catch return error.system_error;
    if (list.len < 2 or list[0] != 'm') return error.system_error;
    d.tids.clear();
    var rest = list[1..];
    while (rest.len > 0) {
        const end = rest.index_of_byte(',') ?? rest.len;
        const id = fmt.parse_int(u32, rest[0..end], 16) catch return error.system_error;
        d.tids.push(d.a, id);
        if (end == rest.len) break;
        rest = rest[end + 1 ..];
    }
    d.tid = if (remote_protocol.field(
        reply[3..], "thread"
    )) |id| fmt.parse_int(u32, id, 16) catch return error.system_error
        else d.tids.items[0];
}

pub fn os_interrupt(d: *Debugger) bool {
    return d.remote.!.interrupt();
}

pub fn os_mem_read(d: *Debugger, addr: u64, buf: []u8) bool {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var i: usize = 0;
    while (i < buf.len) {
        const n = #min(1024, buf.len - i);
        const at = #checked_add(addr, i as u64) ?? return false;
        const cmd = fmt.alloc_print(a, $"m{at:x},{n:x}");
        const reply = d.remote.!.request(a, cmd) catch return false;
        remote_protocol.decode(reply, buf[i .. i + n]) catch return false;
        i += n;
    }
    return true;
}

pub fn os_read(d: *Debugger, a: mem.Allocator, addr: u64, n: usize) ![]u8 {
    const buf = mem.alloc(a, u8, n);
    errdefer mem.free(a, buf);
    if (!os_mem_read(d, addr, buf)) return error.system_error;
    return buf;
}

// debugserver 在 arm64 上按 x0..x28、fp、lr、sp、pc、cpsr 报通用寄存器。
fn read_reg(d: *Debugger, index: u32) !u64 {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const s = d.remote.!;
    s.ok(a, fmt.alloc_print(a, $"Hg{d.tid:x}")) catch return error.system_error;
    const reply = s.request(a, fmt.alloc_print(a, $"p{index:x}")) catch return error.system_error;
    if (reply.len != 16 and reply.len != 8) return error.system_error;
    var b = #zero([8]u8);
    remote_protocol.decode(reply, b[0 .. reply.len / 2]) catch return error.system_error;
    return mem.read(u64, &b, .little);
}

pub fn os_reg(d: *Debugger, r: Reg) !u64 {
    const index: u32 = switch (r) {
        .rip => 32,
        .rsp => 31,
        .rbp => 29,
        .eflags => 33,
        else => return error.unsupported,
    };
    return read_reg(d, index);
}

pub fn os_regs(d: *Debugger) !unwind.Regs {
    var regs = unwind.Regs.init();
    regs.rip = try read_reg(d, 32);
    regs.r[4] = try read_reg(d, 31);
    regs.r[5] = try read_reg(d, 29);
    return regs;
}

fn change(d: *Debugger, set: bool, kind: u8, addr: u64, size: u8) !void {
    const a = mem.c_allocator();
    const prefix = if (set) "Z" else "z";
    const cmd = fmt.alloc_print(a, $"{prefix}{kind},{addr:x},{size:x}");
    defer mem.free(a, cmd);
    d.remote.!.ok(a, cmd) catch return error.system_error;
}

pub fn os_insert(d: *Debugger, bp: *Breakpoint) !void {
    try change(d, true, 0, bp.addr, 4);
    bp.inserted = true;
}

pub fn os_remove(d: *Debugger, bp: *Breakpoint) void {
    if (!bp.inserted or d.done) return;
    change(d, false, 0, bp.addr, 4) catch return;
    bp.inserted = false;
}

pub fn os_set_watch(d: *Debugger, w: Watch, on: bool) !void {
    return change(d, on, if (w.kind == .write) 2 else 4, w.addr, w.len);
}

fn advance_remote(d: *Debugger, single: bool) !Event {
    var scratch = mem.Arena.init(mem.c_allocator());
    defer scratch.deinit();
    const t = scratch.allocator();
    const cmd = if (single) fmt.alloc_print(t, $"vCont;s:{d.tid:x}") else "c";
    const reply = d.remote.!.request(t, cmd) catch return error.system_error;
    if (reply.len < 3) return error.system_error;
    const code = fmt.parse_int(u32, reply[1..3], 16) catch return error.system_error;
    if (reply[0] == 'W' or reply[0] == 'X') {
        d.done = true;
        return .{ .exited = if (reply[0] == 'X') 128 + code else code };
    }
    try threads_at_stop(d, t, reply);
    if (#atomic_rmw(&d.interrupt_pending, .xchg, 0, .acq_rel) != 0) return .paused;
    const pc = try d.pc();
    if (code == 5) {
        for *bp in d.bps.items {
            if (bp.addr == pc and bp.inserted) {
                os_remove(d, bp);
                if (bp.inserted) return error.system_error;
                d.at_bp = bp.addr;
                return .{ .breakpoint = bp.id };
            }
        }
        if (remote_protocol.field(reply[3..], "watch")) |raw| {
            const at = remote_protocol.number(raw) catch return error.system_error;
            for w in d.watches.items {
                if (at >= w.addr and at - w.addr < w.len) return .{ .watchpoint = w.id };
            }
        }
        if (single) return .stepped;
        // LLVM 的 debugtrap 是 brk #0xf000，ARM64 的异常 PC 还在这条指令上。
        // 只越过这一种，不能跳过普通断点、单步目标或 trap 生成的其他 brk。
        var insn: [4]u8 = undefined;
        d.pending_exception = os_mem_read(d, pc, &insn) and mem.read(u32, &insn, .little) == 0xd43e0000;
    }
    return .{ .exception = .{ .code, .address = pc, .first_chance = true } };
}

pub fn os_resume(d: *Debugger, single: bool) !Event {
    if (d.done) return error.bad_state;
    if (d.pending_exception) {
        // 等继续时再改 PC，检查堆栈时仍能看到真正的停点。read_reg 选择事件线程。
        const pc = try read_reg(d, 32);
        const next = #checked_add(pc, 4) ?? return error.bad_state;
        d.remote.!.write_pc(d.a, 32, next) catch return error.system_error;
        d.pending_exception = false;
    }
    if (d.at_bp) |stopped| {
        d.at_bp = null;
        if (d.break_at(stopped) != null) {
            const ev = try advance_remote(d, true);
            if (!d.done) {
                for *bp in d.bps.items { if (bp.addr == stopped) (try os_insert(d, bp)); }
            }
            if (single or ev != .stepped) return ev;
        }
    }
    return advance_remote(d, single);
}

// arm64 帧记录是上一帧的 x29 和返回地址。只在对齐、地址递增时继续，避开损坏的帧链。
pub fn os_stack(d: *Debugger, a: mem.Allocator, max: usize) ![]StackFrame {
    return os_unwind(d, a, try os_frame(d), max);
}

/// 从 top 起一层层往外（停着的协程也走这里）
pub fn os_unwind(d: *Debugger, a: mem.Allocator, top: StackFrame, max: usize) ![]StackFrame {
    var cur = top;
    var stack = List(StackFrame).init(a);
    defer stack.deinit();
    while (stack.items.len < max) {
        stack.push(cur);
        if (cur.rbp == 0 or cur.rbp % 16 != 0 or cur.rbp < cur.rsp) break;
        var buf: [16]u8 = undefined;
        if (!os_mem_read(d, cur.rbp, &buf)) break;
        const fp = mem.read(u64, &buf, .little);
        const caller = mem.read(u64, buf[8..].ptr, .little);
        if (caller == 0 or (fp != 0 and fp <= cur.rbp)) break;
        cur = .{ .pc = caller, .rsp = cur.rbp +% 16, .rbp = fp };
    }
    return stack.to_owned_slice();
}

// 通用寄存器此刻的值：只有当前帧的还在，外层帧里的已经被覆盖
fn live_reg(d: *Debugger, code: u8, current: bool) ?u64 {
    if (!current) return null;
    return read_reg(d, code) catch null;
}

pub fn os_frame(d: *Debugger) !StackFrame {
    const regs = try os_regs(d);
    return .{ .pc = regs.rip, .rsp = regs.r[4], .rbp = regs.r[5], .known = 0xffff };
}

/// pc 所在的函数里叫 name 的变量声明在哪一行（现在还没走到那里）；没有是 null
pub fn os_local_line(d: *Debugger, s: *Symbols, out: mem.Allocator, pc: u64, name: []const u8) ?u32 {
    _ = .{ d, out };
    return if (s.dwarf == null or pc < s.base) null else s.dwarf.local_line(pc - s.base, name);
}

pub fn os_locals(
    d: *Debugger, s: *Symbols, @arena out: mem.Allocator, pc_now: u64, frame: *const StackFrame, site: usize
) ![]LocalValue {
    if (s.dwarf == null or pc_now < s.base) return error.no_symbols;
    const current = frame.known != 0; // 外层的寄存器还没还原，只有最里层的能读
    const vars = s.dwarf.locals_at(out, pc_now - s.base, site) catch return error.no_symbols;
    var vals = List(LocalValue).init(out);
    defer vals.deinit();
    for v in vars {
        const ti = os_type_info(s, out, v.type_ref) catch continue;
        const gone = lost_value(s, v.name, v.is_param, ti, v.type_ref);
        if (v.lost) {
            vals.push(gone);
        } else if (v.constant) |bits| {
            vals.push(register_value(d, s, out, v.name, v.is_param, ti, v.type_ref, bits));
        } else if (v.halves) |two| {
            const lo = live_reg(d, two[0], current);
            const hi = live_reg(d, two[1], current);
            vals.push(if (lo == null or hi == null) gone
                else register_pair(d, s, out, v.name, v.is_param, ti, v.type_ref, lo, hi));
        } else if (v.reg) |code| {
            // 最里面那一帧的寄存器现在就能写：带上下标，改值写回它（x0..x28、fp、lr）
            vals.push(if (live_reg(d, code, current)) |bits| register_value(
                d, s, out, v.name, v.is_param, ti, v.type_ref, bits, if (code <= 30) code else null
            )
                else gone);
        } else {
            // 栈回溯保存每层的 fp 和 sp，其余通用寄存器只有当前帧可读。
            var base = frame.rbp;
            if (v.base_reg) |reg| {
                if (reg == 31) {
                    base = frame.rsp;
                } else if (reg != 29) {
                    base = live_reg(d, reg, current) ?? {
                        vals.push(gone);
                        continue;
                    };
                }
            }
            const addr = local_address(d, base, v.fbreg, v.indirect);
            vals.push(if (addr) |at| read_value(d, s, out, v.name, v.is_param, at, ti, v.type_ref) else gone);
        }
    }
    return vals.to_owned_slice();
}

pub fn os_locations(d: *Symbols, out: mem.Allocator, addr: u64, frames: *RawList(Frame)) bool {
    if (addr < d.base) return false;
    const relative = addr - d.base;
    if (d.dwarf != null) {
        if (d.dwarf.lookup(out, relative, frames) catch false) return true;
        frames.clear();
    }
    // 没有 DWARF 的函数（运行时里汇编写的协程跳板 bs_ctx_start 等）退回 dSYM 的符号表：只有名字，没有行号
    if (d.macho_image) |*img| {
        const name = img.function_at(relative) ?? img.object_at(relative) ?? return false;
        frames.push(out, .{ .func = mem.dupe(out, u8, name) });
        return true;
    }
    return false;
}

// 对得上这个名字的函数的入口（frame.name_match），都加进 all
pub fn os_find_functions(
    d: *Symbols, name: []const u8, a: mem.Allocator, all: *RawList(u64), inlined: ?*RawList(u64) = null
) !void {
    if (d.dwarf == null) return error.no_symbols;
    d.dwarf.functions_named(a, name, all, inlined) catch return error.no_symbols;
    for *addr in all.items { addr.* += d.base; }
    if (inlined) |x| { for *addr in x.items { addr.* += d.base; } }
}

// 全局变量：地址（进程里的）和类型号
// 最后一段是 typed 开头的函数的名字
pub fn os_functions_like(
    d: *Symbols, a: mem.Allocator, typed: []const u8, most: usize, names: *RawList([]const u8)
) !void {
    if (d.dwarf == null) return error.no_symbols;
    d.dwarf.functions_like(a, typed, most, names) catch return error.no_symbols;
}

pub fn os_find_global(d: *Symbols, name: []const u8) !?DataAt {
    if (d.dwarf == null) return error.no_symbols;
    const v = (d.dwarf.find_global(name) catch return error.no_symbols) ?? return null;
    return .{ .address = v.address + d.base, .type_index = v.type_ref };
}

pub fn os_find_line(d: *Symbols, file: []const u8, line: u32, a: mem.Allocator, all: *RawList(u64)) !?u64 {
    if (d.dwarf == null) return error.no_symbols;
    const at = (d.dwarf.find_line(a, file, line, all) catch return error.no_symbols) ?? return null;
    for *addr in all.items { addr.* += d.base; }
    return at + d.base;
}

pub fn os_type_info(d: *Symbols, out: mem.Allocator, ti: u32) !TypeInfo {
    if (d.dwarf == null) return error.no_symbols;
    return d.dwarf.type_info(out, ti) catch return error.no_symbols;
}

pub fn os_fields(d: *Symbols, out: mem.Allocator, ti: u32) ![]Field {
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

pub fn os_body_addr(d: *Symbols, entry: u64) !?u64 {
    if (d.dwarf == null) return error.no_symbols;
    if (entry < d.base) return null;
    var arena = mem.Arena.init(d.a);
    defer arena.deinit();
    const at = (d.dwarf.next_row_after(arena.allocator(), entry - d.base) catch return error.no_symbols);
    if (at == null) return null;
    return at + d.base;
}

// 从外面看正在跑的进程：要 task_for_pid 的授权，还没做
pub fn os_observe(d: *Debugger, pid: u32) !void {
    d.pid = pid;
    return error.unsupported;
}

pub fn os_find_modules(d: *Debugger) !void {
    os_refresh(d);
}

pub fn os_list_threads(d: *Debugger) !void {
    _ = d;
    return error.unsupported;
}

pub fn os_hold(d: *Debugger) bool {
    _ = d;
    return false;
}

pub fn os_release(d: *Debugger) void {
    _ = d;
}

pub fn os_thread_info(d: *Debugger, a: mem.Allocator) ThreadInfo {
    _ = a;
    return .{ .tid = d.tid };
}

pub fn os_prepare(d: *Debugger) void {
    _ = d;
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

// 调用被调试程序里的函数（call.bsl）：没做（要远程协议的 G / P 包，ARM64 的调用约定）
pub fn os_signature(d: *Symbols, out: mem.Allocator, name: []const u8, entry: u64) !?Signature {
    _ = d;
    _ = out;
    _ = name;
    _ = entry;
    return error.unsupported;
}

pub fn os_thread_state(d: *Debugger, a: mem.Allocator) ![]u8 {
    _ = d;
    _ = a;
    return error.unsupported;
}

pub fn os_set_thread_state(d: *Debugger, state: []const u8) !void {
    _ = d;
    _ = state;
    return error.unsupported;
}

pub fn os_state_at(r: CallReg) usize {
    _ = r;
    return 0;
}

pub fn os_state_for_call(state: []u8) void {
    _ = state;
}

/// 下一条要执行的指令换成 addr（选中的线程）
pub fn os_set_pc(d: *Debugger, addr: u64) !void {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const s = d.remote.!;
    s.ok(a, fmt.alloc_print(a, $"Hg{d.tid:x}")) catch return error.system_error;
    s.write_pc(a, 32, addr) catch return error.system_error;
}

// 改选中线程的一个通用寄存器：远程协议的 P 包。下标是 DWARF 的编号，arm64 上和 debugserver 报的次序一样
// （x0..x28、fp、lr）；sp、pc 不从这里改
pub fn os_set_reg(d: *Debugger, index: u8, value: u64) !void {
    if (index > 30) return error.read_only;
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const s = d.remote.!;
    s.ok(a, fmt.alloc_print(a, $"Hg{d.tid:x}")) catch return error.system_error;
    s.write_pc(a, index, value) catch return error.system_error; // 名字叫 write_pc，写的是 index 那个寄存器
}

// 改被调试进程的几个字节：远程协议的 M 包（地址、长度、十六进制的内容），一次最多 512 个字节
pub fn os_poke(d: *Debugger, addr: u64, bytes: []const u8) !void {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const digits = "0123456789abcdef";
    var i: usize = 0;
    while (i < bytes.len) {
        const n = #min(512, bytes.len - i);
        const at = #checked_add(addr, i as u64) ?? return error.access_denied;
        const head = fmt.alloc_print(a, $"M{at:x},{n:x}:");
        const packet = mem.alloc(a, u8, head.len + n * 2);
        mem.copy(packet[0..head.len], head);
        for b, k in bytes[i .. i + n], [0..) {
            packet[head.len + k * 2] = digits[b >> 4];
            packet[head.len + k * 2 + 1] = digits[b & 15];
        }
        d.remote.!.ok(a, packet) catch return error.access_denied;
        i += n;
    }
}

// addr 所在的函数从哪到哪：照调试信息（没有调试信息的库要读 __unwind_info，还没接）
pub fn os_function_range(d: *Debugger, addr: u64) ?[2]u64 {
    const s = d.symbols(addr);
    if (s.dwarf == null or addr < s.base) return null;
    const r = s.dwarf.function_range(addr - s.base) ?? return null;
    return .{ s.base + r[0], s.base + r[1] };
}

pub const os_busy_min: u64 = 1;

pub fn os_busy(d: *Debugger) ?u64 {
    _ = d;
    return null;
}

pub fn os_running(d: *Debugger) bool {
    _ = d;
    return true;
}

pub fn os_copy_stack(d: *Debugger, sp: u64, buf: []u8) usize {
    _ = d;
    _ = sp;
    _ = buf;
    return 0;
}
