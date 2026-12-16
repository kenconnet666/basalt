// macOS arm64：进程控制经 Xcode 自带的 debugserver，本地协议见 debugserver.bsl。
// .bsl 的断点、行号、类型和变量仍由调试器自己从 Mach-O 与 dSYM 解出。
import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import std.io;
import std.io.process;
import std.sys.posix;
import .debugserver as remote_protocol;
import .sym.frame.{Frame, TypeInfo, Field};
import .sym.unwind;

pub fn os_read_file(a: mem.Allocator, path: []const u8) ?[]u8 {
    return io.read_file(io.blocking(), a, path) catch null;
}

pub fn os_load_symbols(d: *Symbols, exe: []const u8) DebugError!void {
    load_macho(d, exe, null) catch |e| {
        io.eprintln($"error: reading Mach-O and dSYM for {exe}: {#error_name(e)}");
        return e;
    };
}

fn loaded_images(s: *remote_protocol.Session, a: mem.Allocator) DebugError![]const remote_protocol.LoadedImage {
    const raw = s.request(a, "jGetLoadedDynamicLibrariesInfos:{\"fetch_all_solibs\":true}") catch return error.system_error;
    return remote_protocol.images(a, raw) catch return error.no_symbols;
}

// 与 Xcode 的 LLDB 和 build.sh 使用同一个系统签名的服务，兼容只安装命令行工具的机器。
fn server_path(a: mem.Allocator) DebugError![]const u8 {
    const fs = io.blocking();
    if (process.env_var(a, "LLDB_DEBUGSERVER_PATH") catch null) |path| {
        if (path.starts_with("/") and io.exists(fs, path)) return path;
    }
    if (process.run(fs, a, .{ .argv = &.{ "/usr/bin/xcrun", "--find", "debugserver" }, .stdout = .pipe, .stderr = .pipe })) |found| {
        var server = found;
        const path = server.stdout.trim();
        if (server.code == 0 and path.len != 0 and io.exists(fs, path)) { const exit_value: DebugError![]const u8 = mem.dupe(a, u8, path) catch { server.deinit(a); return error.out_of_memory; }; server.deinit(a); return exit_value; };
        server.deinit(a);
    } else |_| {}
    var sdk = process.run(fs, a, .{ .argv = &.{ "/usr/bin/xcode-select", "-p" }, .stdout = .pipe, .stderr = .pipe }) catch return error.unsupported;
    const outcome: DebugError![]const u8 = finish: {
        if (sdk.code != 0) break :finish error.unsupported;
        for ([_][]const u8{
            "../SharedFrameworks/LLDB.framework/Versions/A/Resources/debugserver",
            "../SharedFrameworks/LLDB.framework/Resources/debugserver",
            "Library/PrivateFrameworks/LLDB.framework/Resources/debugserver",
            "usr/libexec/debugserver",
        }) |rel| {
            const path = fmt.alloc_print(a, $"{sdk.stdout.trim()}/{rel}") catch break :finish error.out_of_memory;
            if (io.exists(fs, path)) break :finish path;
        }
        io.eprintln("error: cannot find Xcode debugserver (set LLDB_DEBUGSERVER_PATH)");
        break :finish error.unsupported;
    };
    sdk.deinit(a);
    return outcome;
}

fn handshake(s: *remote_protocol.Session, a: mem.Allocator, packet: []const u8) DebugError![]const u8 {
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

pub fn os_launch(d: *Debugger, exe: []const u8, args: []const u8) DebugError!void {
    var scratch = mem.Arena.init(mem.c_allocator());
    const a = scratch.allocator();
    const tool = server_path(a) catch |err| { scratch.deinit(); return err; };
    const line = fmt.alloc_print(a, $"_ {args}") catch { scratch.deinit(); return error.out_of_memory; };
    var parsed = process.split_command_line(a, line) catch { scratch.deinit(); return error.out_of_memory; };
    const failed_with: ?DebugError = finish: {
        const s = mem.create(d.a, remote_protocol.Session) catch break :finish error.out_of_memory;
        s.* = remote_protocol.Session.launch(a, tool, exe, parsed.list[1..]) catch |e| {
            io.eprintln($"error: starting {tool}: {#error_name(e)}");
            mem.destroy(d.a, s);
            break :finish error.launch_failed;
        };
        d.remote = s;
        if (d.capture) {
            var fds: [2]i32 = undefined;
            if (posix.pipe_cloexec(&fds) != 0) break :finish error.system_error;
            d.output = .{ .handle = fds[0] as i64 };
            s.output = .{ .handle = fds[1] as i64 };
        }
        // 已连接的 fd 上，debugserver 启动目标后的第一个请求应为 qLaunchSuccess。
        // 先读启动错误，避免把后续的断开连接误报为查不到进程号。
        _ = handshake(s, a, "qLaunchSuccess") catch |err| break :finish err;
        _ = handshake(s, a, "qSupported:") catch |err| break :finish err;
        const info = handshake(s, a, "qProcessInfo") catch |err| break :finish err;
        const pid = remote_protocol.field(info, "pid") orelse {
            io.eprintln("error: debugserver qProcessInfo returned no process id");
            break :finish error.launch_failed;
        };
        d.pid = fmt.parse_int(u32, pid, 16) catch {
            io.eprintln("error: debugserver qProcessInfo returned an invalid process id");
            break :finish error.launch_failed;
        };
        const stop = handshake(s, a, "?") catch |err| break :finish err;
        threads_at_stop(d, a, stop) catch |err| break :finish err;
        d.main_tid = d.tid;
        const loaded = loaded_images(s, a) catch |err| break :finish err;
        const exe_image = remote_protocol.executable(loaded) orelse break :finish error.no_symbols;
        relocate_macho(&d.primary, exe_image) catch |err| break :finish err;
        refresh_macho(d, loaded);
        break :finish null;
    };
    parsed.deinit(a);
    scratch.deinit();
    if (failed_with) |failure| return failure;
}

pub fn os_close(d: *Debugger) void {
    if (d.remote) |s| {
        s.deinit();
        mem.destroy(d.a, s);
        d.remote = null;
    }
}

pub fn os_refresh(d: *Debugger) void {
    if (d.done or d.eh_loaded) return;
    const s = d.remote orelse return;
    var arena = mem.Arena.init(mem.c_allocator());
    const loaded = loaded_images(s, arena.allocator()) catch { arena.deinit(); return; };
    refresh_macho(d, loaded);
    arena.deinit();
}

fn threads_at_stop(d: *Debugger, a: mem.Allocator, reply: []const u8) DebugError!void {
    if (reply.len < 3 or (reply[0] != 'T' and reply[0] != 'S')) return error.bad_state;
    const list = d.remote.?.request(a, "qfThreadInfo") catch return error.system_error;
    if (list.len < 2 or list[0] != 'm') return error.system_error;
    d.tids.clear();
    var rest = list[1..];
    while (rest.len > 0) {
        const end = rest.index_of_byte(',') orelse rest.len;
        const id = fmt.parse_int(u32, rest[0..end], 16) catch return error.system_error;
        d.tids.push(d.a, id) catch return error.out_of_memory;
        if (end == rest.len) break;
        rest = rest[end + 1 ..];
    }
    d.tid = if (remote_protocol.field(reply[3..], "thread")) |id| fmt.parse_int(u32, id, 16) catch return error.system_error else d.tids.items[0];
}

pub fn os_interrupt(d: *Debugger) bool {
    return d.remote.?.interrupt();
}

pub fn os_mem_read(d: *Debugger, addr: u64, buf: []u8) bool {
    var arena = mem.Arena.init(mem.c_allocator());
    const outcome: bool = finish: {
        const a = arena.allocator();
        var i: usize = 0;
        while (i < buf.len) {
            const n = #min(1024, buf.len - i);
            const at = #checked_add(addr, i as u64) orelse break :finish false;
            const cmd = fmt.alloc_print(a, $"m{at:x},{n:x}") catch break :finish false;
            const reply = d.remote.?.request(a, cmd) catch break :finish false;
            remote_protocol.decode(reply, buf[i .. i + n]) catch break :finish false;
            i += n;
        }
        break :finish true;
    };
    arena.deinit();
    return outcome;
}

pub fn os_read(d: *Debugger, a: mem.Allocator, addr: u64, n: usize) DebugError![]u8 {
    const buf = mem.alloc(a, u8, n) catch return error.out_of_memory;
    const outcome: DebugError![]u8 = finish: {
        if (!os_mem_read(d, addr, buf)) break :finish error.system_error;
        break :finish buf;
    };
    if (outcome) |_| {} else |_| { mem.free(a, buf); }
    return outcome;
}

// debugserver 在 arm64 上按 x0..x28、fp、lr、sp、pc、cpsr 报通用寄存器。
fn read_reg(d: *Debugger, index: u32) DebugError!u64 {
    var arena = mem.Arena.init(mem.c_allocator());
    const outcome: DebugError!u64 = finish: {
        const a = arena.allocator();
        const s = d.remote.?;
        s.ok(a, fmt.alloc_print(a, $"Hg{d.tid:x}").!) catch break :finish error.system_error;
        const reply = s.request(a, fmt.alloc_print(a, $"p{index:x}").!) catch break :finish error.system_error;
        if (reply.len != 16 and reply.len != 8) break :finish error.system_error;
        var b = #zero([8]u8);
        remote_protocol.decode(reply, b[0 .. reply.len / 2]) catch break :finish error.system_error;
        break :finish mem.read(u64, &b, .little);
    };
    arena.deinit();
    return outcome;
}

pub fn os_reg(d: *Debugger, r: Reg) DebugError!u64 {
    const index: u32 = switch (r) {
        .rip => 32,
        .rsp => 31,
        .rbp => 29,
        .eflags => 33,
        else => return error.unsupported,
    };
    return read_reg(d, index);
}

pub fn os_regs(d: *Debugger) DebugError!unwind.Regs {
    var regs = unwind.Regs.init();
    regs.rip = read_reg(d, 32) catch |err| return err;
    regs.r[4] = read_reg(d, 31) catch |err| return err;
    regs.r[5] = read_reg(d, 29) catch |err| return err;
    return regs;
}

fn change(d: *Debugger, set: bool, kind: u8, addr: u64, size: u8) DebugError!void {
    const a = mem.c_allocator();
    const prefix = if (set) "Z" else "z";
    const cmd = fmt.alloc_print(a, $"{prefix}{kind},{addr:x},{size:x}") catch return error.out_of_memory;
    d.remote.?.ok(a, cmd) catch { mem.free(a, cmd); return error.system_error; };
    mem.free(a, cmd);
}

pub fn os_insert(d: *Debugger, bp: *Breakpoint) DebugError!void {
    change(d, true, 0, bp.addr, 4) catch |err| return err;
    bp.inserted = true;
}

pub fn os_remove(d: *Debugger, bp: *Breakpoint) void {
    if (!bp.inserted or d.done) return;
    change(d, false, 0, bp.addr, 4) catch return;
    bp.inserted = false;
}

pub fn os_set_watch(d: *Debugger, w: Watch, on: bool) DebugError!void {
    return change(d, on, if (w.kind == .write) 2 else 4, w.addr, w.len);
}

fn advance_remote(d: *Debugger, single: bool) DebugError!Event {
    var scratch = mem.Arena.init(mem.c_allocator());
    const outcome: DebugError!Event = finish: {
        const t = scratch.allocator();
        const cmd = if (single) fmt.alloc_print(t, $"vCont;s:{d.tid:x}").! else "c";
        const reply = d.remote.?.request(t, cmd) catch break :finish error.system_error;
        if (reply.len < 3) break :finish error.system_error;
        const code = fmt.parse_int(u32, reply[1..3], 16) catch break :finish error.system_error;
        if (reply[0] == 'W' or reply[0] == 'X') {
            d.done = true;
            break :finish .{ .exited = if (reply[0] == 'X') 128 + code else code };
        }
        threads_at_stop(d, t, reply) catch |err| break :finish err;
        if (#atomic_rmw(&d.interrupt_pending, .xchg, 0, .acq_rel) != 0) break :finish .paused;
        const pc = d.pc() catch |err| break :finish err;
        if (code == 5) {
            for (d.bps.items) |*bp| {
                if (bp.addr == pc and bp.inserted) {
                    os_remove(d, bp);
                    if (bp.inserted) break :finish error.system_error;
                    d.at_bp = bp.addr;
                    break :finish .{ .breakpoint = bp.id };
                }
            }
            if (remote_protocol.field(reply[3..], "watch")) |raw| {
                const at = remote_protocol.number(raw) catch break :finish error.system_error;
                for (d.watches.items) |w| {
                    if (at >= w.addr and at - w.addr < w.len) break :finish .{ .watchpoint = w.id };
                }
            }
            if (single) break :finish .stepped;
            // LLVM 的 debugtrap 是 brk #0xf000，ARM64 的异常 PC 还在这条指令上。
            // 只越过这一种，不能跳过普通断点、单步目标或 trap 生成的其他 brk。
            var insn: [4]u8 = undefined;
            d.pending_exception = os_mem_read(d, pc, &insn) and mem.read(u32, &insn, .little) == 0xd43e0000;
        }
        break :finish .{ .exception = .{ .code, .address = pc, .first_chance = true } };
    };
    scratch.deinit();
    return outcome;
}

pub fn os_resume(d: *Debugger, single: bool) DebugError!Event {
    if (d.done) return error.bad_state;
    if (d.pending_exception) {
        // 等继续时再改 PC，检查堆栈时仍能看到真正的停点。read_reg 选择事件线程。
        const pc = read_reg(d, 32) catch |err| return err;
        const next = #checked_add(pc, 4) orelse return error.bad_state;
        d.remote.?.write_pc(d.a, 32, next) catch return error.system_error;
        d.pending_exception = false;
    }
    if (d.at_bp) |stopped| {
        d.at_bp = null;
        if (d.break_at(stopped) != null) {
            const ev = advance_remote(d, true) catch |err| return err;
            if (!d.done) {
                for (d.bps.items) |*bp| if (bp.addr == stopped) (os_insert(d, bp) catch |err| return err);
            }
            if (single or ev != .stepped) return ev;
        }
    }
    return advance_remote(d, single);
}

// arm64 帧记录是上一帧的 x29 和返回地址。只在对齐、地址递增时继续，避开损坏的帧链。
pub fn os_stack(d: *Debugger, a: mem.Allocator, max: usize) DebugError![]StackFrame {
    const regs = os_regs(d) catch |err| return err;
    var cur = StackFrame{ .pc = regs.rip, .rsp = regs.r[4], .rbp = regs.r[5] };
    var stack: List(StackFrame) = .{};
    const outcome: DebugError![]StackFrame = finish: {
        while (stack.items.len < max) {
            stack.push(a, cur) catch break :finish error.out_of_memory;
            if (cur.rbp == 0 or cur.rbp % 16 != 0 or cur.rbp < cur.rsp) break;
            var buf: [16]u8 = undefined;
            if (!os_mem_read(d, cur.rbp, &buf)) break;
            const fp = mem.read(u64, &buf, .little);
            const caller = mem.read(u64, buf[8..].ptr, .little);
            if (caller == 0 or (fp != 0 and fp <= cur.rbp)) break;
            cur = .{ .pc = caller, .rsp = cur.rbp +% 16, .rbp = fp };
        }
        break :finish stack.to_owned_slice(a) catch break :finish error.out_of_memory;
    };
    stack.deinit(a);
    return outcome;
}

pub fn os_locals(d: *Debugger, s: *Symbols, out: mem.Allocator, pc_now: u64, rsp: u64, rbp: u64, current: bool, site: usize) DebugError![]LocalValue {
    if (s.dwarf == null or pc_now < s.base) return error.no_symbols;
    const vars = s.dwarf.?.locals_at(out, pc_now - s.base, site) catch return error.no_symbols;
    var vals: List(LocalValue) = .{};
    const outcome: DebugError![]LocalValue = finish: {
        for (vars) |v| {
            const ti = os_type_info(s, out, v.type_ref) catch continue;
            if (v.reg) |code| {
                if (!current) continue;
                const bits = read_reg(d, code) catch continue;
                const value = register_value(d, s, out, v.name, v.is_param, ti, v.type_ref, bits) orelse continue;
                vals.push(out, value) catch break :finish error.out_of_memory;
            } else {
                // 栈回溯保存每层的 fp 和 sp，其余通用寄存器只有当前帧可读。
                var base = rbp;
                if (v.base_reg) |reg| {
                    if (reg == 31) {
                        base = rsp;
                    } else if (reg != 29) {
                        if (!current) continue;
                        base = read_reg(d, reg) catch continue;
                    }
                }
                const addr = local_address(d, base, v.fbreg, v.indirect) orelse continue;
                vals.push(out, read_value(d, s, out, v.name, v.is_param, addr, ti, v.type_ref)) catch break :finish error.out_of_memory;
            }
        }
        break :finish vals.to_owned_slice(out) catch break :finish error.out_of_memory;
    };
    vals.deinit(out);
    return outcome;
}

pub fn os_locations(d: *Symbols, out: mem.Allocator, addr: u64, frames: *List(Frame)) bool {
    if (d.dwarf == null or addr < d.base) return false;
    return d.dwarf.?.lookup(out, addr - d.base, frames) catch false;
}

pub fn os_find_function(d: *Symbols, name: []const u8) DebugError!?u64 {
    if (d.dwarf == null) return error.no_symbols;
    const at = (d.dwarf.?.find_function(name) catch return error.no_symbols) orelse return null;
    return at + d.base;
}

pub fn os_find_line(d: *Symbols, file: []const u8, line: u32, a: mem.Allocator, all: *List(u64)) DebugError!?u64 {
    if (d.dwarf == null) return error.no_symbols;
    const at = (d.dwarf.?.find_line(a, file, line, all) catch return error.no_symbols) orelse return null;
    for (all.items) |*addr| addr.* += d.base;
    return at + d.base;
}

pub fn os_type_info(d: *Symbols, out: mem.Allocator, ti: u32) DebugError!TypeInfo {
    if (d.dwarf == null) return error.no_symbols;
    return d.dwarf.?.type_info(out, ti) catch return error.no_symbols;
}

pub fn os_fields(d: *Symbols, out: mem.Allocator, ti: u32) DebugError![]Field {
    if (d.dwarf == null) return error.no_symbols;
    return d.dwarf.?.fields(out, ti) catch return error.no_symbols;
}

pub fn os_body_addr(d: *Symbols, entry: u64) DebugError!?u64 {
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
