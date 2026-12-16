//*
调试器的命令行前端（命令解释器）：一行一条命令，结果写进一个缓冲区；交互的 REPL、脚本、将来的 DAP 服务端都能套在它外面。
和 std.diag.debugger 一起：Windows 和 Linux x86_64 同一套命令（macOS 等 Mach 接口的调试器做完）。

    var d = try debugger.launch(a, "app", "");
    var cli = Cli.init(a, &d);
    // 用完后调用 cli.deinit()，提前返回也要释放。
    const r = try cli.execute("break main");   // r.text 是要打给人看的、r.quit 为真时结束
    _ = try cli.execute("continue");
    _ = try cli.execute("locals");

命令（括号里是短名）：
  break FUNC | FILE:LINE（b）  在函数体开头 / 源文件的某一行下断点        cond ID x >= 2   给断点加条件        ignore ID N   前 N 次命中不停
  delete ID（d）               删断点                                     watch NAME       盯住局部变量（硬件观察点，写时停）
  continue（c）  step（s）单条指令  into（i）步入  next（n）步过  finish（f）跳出
  bt（where）  locals（l）  threads  thread TID  reg 名字（rax rbx rcx rdx rsi rdi rbp rsp rip eflags）
  quit（q）
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import .debugger.{Debugger, DebugError, Event, Reg, LocalValue, SourceFrame};

pub const Result = struct { text: []const u8, quit: bool = false };

pub const Cli = struct {
    a: mem.Allocator,
    d: *Debugger,
    exit_code: ?u32 = null,
    frame: usize = 0,
    out: List(u8) = .{}, // 最近一条命令的输出（下一条命令开头清掉）

    pub fn init(a: mem.Allocator, d: *Debugger) Cli {
        return .{ .a, .d };
    }

    pub fn deinit(self: *Cli) void {
        self.out.deinit(self.a);
    }

    fn put(self: *Cli, s: []const u8) void {
        self.out.append_slice(self.a, s) catch {};
    }

    fn putf(self: *Cli, s: []const u8) void {
        self.put(s);
        self.put("\n");
    }

    // 执行一条命令；出错的命令把原因写进文本、不返回错误（命令行里敲错一条不该结束会话）
    pub fn execute(self: *Cli, line: []const u8) DebugError!Result {
        self.out.clear();
        var pos: usize = 0;
        const cmd = next_word(line, &pos);
        const arg = rest(line, pos);
        var arena = mem.Arena.init(self.a);
        const outcome: DebugError!Result = finish_value: {
            const t = arena.allocator();
            if (cmd.len == 0) break :finish_value .{ .text = "" };
            if (cmd == "quit" or cmd == "q") break :finish_value .{ .text = "", .quit = true };
            if (cmd == "help" or cmd == "h" or cmd == "?") {
                self.putf("break FUNC|FILE:LINE (b)   cond ID NAME >= N   ignore ID COUNT   delete ID (d)   breaks");
                self.putf("p NAME.frame   inspect a coroutine handle   p NAME.frame.LOCAL   read its saved variable");
                self.putf("continue (c)   step (s, instruction)   into (i)   next (n)   finish (f)   quit (q)");
                self.putf("bt (where)   frame N   list   locals (l)   print EXPR (p)   watch NAME   threads   thread TID   reg NAME");
            } else if (cmd == "breaks") {
                for (self.d.bps.items) |b| if (!b.secondary) self.putf(fmt.alloc_print(t, $"breakpoint {b.id} at 0x{b.addr:x}, hits {b.hits}, ignore {b.ignore}") catch "");
                for (self.d.watches.items) |w| self.putf(fmt.alloc_print(t, $"watchpoint {w.id} at 0x{w.addr:x}, {w.len} bytes") catch "");
                if (self.d.bps.items.len + self.d.watches.items.len == 0) self.putf("no breakpoints");
            } else if (cmd == "break" or cmd == "b") {
                self.cmd_break(t, arg);
            } else if (cmd == "cond") {
                var p: usize = 0;
                const id = fmt.parse_int(u32, next_word(arg, &p), 10) catch 0;
                if (self.d.set_condition(id, rest(arg, p))) |_| self.putf("ok") else |_| self.putf("error: no such breakpoint or bad condition (write: cond ID name >= 5)");
            } else if (cmd == "ignore") {
                var p: usize = 0;
                const id = fmt.parse_int(u32, next_word(arg, &p), 10) catch 0;
                const n = fmt.parse_int(u32, rest(arg, p), 10) catch null;
                if (n == null or self.d.break_addr(id) == null) {
                    self.putf("error: ignore ID COUNT requires an existing breakpoint and a non-negative count");
                } else {
                    self.d.set_ignore(id, n.?);
                    self.putf("ok");
                }
            } else if (cmd == "delete" or cmd == "d") {
                const id = fmt.parse_int(u32, arg, 10) catch 0;
                const before = self.d.bps.items.len + self.d.watches.items.len;
                self.d.clear_break(id);
                self.d.clear_watch(id);
                self.putf(if (before == self.d.bps.items.len + self.d.watches.items.len) "error: no such breakpoint or watchpoint" else "ok");
            } else if (cmd == "continue" or cmd == "c") {
                self.report(t, self.d.resume());
            } else if ((cmd == "step" or cmd == "s" or cmd == "next" or cmd == "n" or cmd == "i" or cmd == "into" or cmd == "f" or cmd == "finish") and self.d.tid != self.d.event_tid) {
                self.putf(fmt.alloc_print(t, $"error: select the stopped thread first (thread {self.d.event_tid})") catch "error: wrong thread");
            } else if (cmd == "step" or cmd == "s") {
                self.report(t, self.d.step());
            } else if (cmd == "next" or cmd == "n") {
                self.report(t, self.d.next_line(t));
            } else if (cmd == "into" or cmd == "i") {
                self.report(t, self.d.step_line(t));
            } else if (cmd == "finish" or cmd == "f") {
                self.report(t, self.d.step_out(t));
            } else if (cmd == "bt" or cmd == "where") {
                self.cmd_bt(t);
            } else if (cmd == "list") {
                self.source(t);
            } else if (cmd == "frame") {
                const n = fmt.parse_int(usize, arg, 10) catch 128;
                const frames = self.d.source_stack(t, 128) catch &.{};
                if (n >= frames.len) {
                    self.putf("error: no such frame (use bt)");
                } else {
                    self.frame = n;
                    self.show_frame(t, n, frames[n]);
                }
            } else if (cmd == "locals" or cmd == "l") {
                self.cmd_locals(t, "");
            } else if (cmd == "print" or cmd == "p") {
                if (arg.len == 0) self.putf("error: print EXPR") else self.cmd_locals(t, arg);
            } else if (cmd == "threads") {
                self.cmd_threads(t);
            } else if (cmd == "thread") {
                const tid = fmt.parse_int(u32, arg, 10) catch 0;
                if (self.d.select_thread(tid)) |_| {
                    self.frame = 0;
                    self.putf("ok");
                } else |_| self.putf("error: no such thread");
            } else if (cmd == "reg") {
                self.cmd_reg(t, arg);
            } else if (cmd == "watch") {
                self.cmd_watch(t, arg);
            } else {
                self.put("error: unknown command '");
                self.put(cmd);
                self.putf("' (try help)");
            }
            break :finish_value .{ .text = self.out.items };
        };
        arena.deinit();
        return outcome;
    }

    fn cmd_break(self: *Cli, t: mem.Allocator, arg: []const u8) void {
        if (arg.len == 0) {
            self.putf("error: break FUNC or break FILE:LINE");
            return;
        }
        var colon: ?usize = null;
        for (arg, 0..) |c, i| {
            if (c == ':' and i > 1) colon = i; // 跳过 C:\ 这样的盘符
        }
        const id = if (colon) |ci| blk: {
            const line = fmt.parse_int(u32, arg[ci + 1 ..], 10) catch {
                self.putf("error: bad line number");
                return;
            };
            break :blk self.d.break_line(arg[0..ci], line);
        } else self.d.break_function_body(arg);
        if (id) |n| {
            self.put(fmt.alloc_print(t, $"breakpoint {n} at 0x") catch "");
            self.putf(fmt.alloc_print(t, $"{self.d.break_addr(n).?:x}") catch "");
        } else |_| {
            self.putf("error: not found (is the program built with debug info?)");
        }
    }

    // 停下以后打印：为什么停、停在哪
    fn report(self: *Cli, t: mem.Allocator, r: DebugError!Event) void {
        const ev = r catch {
            self.putf("error: the program can't continue");
            return;
        };
        self.frame = 0;
        switch (ev) {
            .breakpoint => |id| self.put(fmt.alloc_print(t, $"breakpoint {id}, ") catch ""),
            .watchpoint => |id| self.put(fmt.alloc_print(t, $"watchpoint {id}, ") catch ""),
            .stepped, .paused => {},
            .exception => |x| {
                self.put(fmt.alloc_print(t, $"exception 0x{x.code:x} at 0x{x.address:x}, ") catch "");
            },
            .exited => |code| {
                self.exit_code = code;
                self.putf(fmt.alloc_print(t, $"exited with code {code}") catch "exited");
                return;
            },
        }
        self.put_location(t);
    }

    fn put_location(self: *Cli, t: mem.Allocator) void {
        if (self.d.location(t)) |f| {
            self.put(f.func);
            if (f.line != 0) self.put(fmt.alloc_print(t, $" {f.file}:{f.line}") catch "");
            self.put("\n");
        } else {
            const pc = self.d.pc() catch 0;
            self.putf(fmt.alloc_print(t, $"at 0x{pc:x} (no symbols)") catch "");
        }
    }

    fn cmd_bt(self: *Cli, t: mem.Allocator) void {
        const frames = self.d.source_stack(t, 128) catch {
            self.putf("error: can't unwind the stack");
            return;
        };
        for (frames, 0..) |f, i| self.show_frame(t, i, f);
    }

    fn show_frame(self: *Cli, t: mem.Allocator, i: usize, frame: SourceFrame) void {
        const pc = frame.state.source_pc(frame.physical);
        if (frame.loc) |fr| {
            const suffix = if (fr.inlined) " [inlined]" else "";
            self.putf(fmt.alloc_print(t, $"#{i} {fr.func} {fr.file}:{fr.line}{suffix}") catch "");
        } else {
            self.putf(fmt.alloc_print(t, $"#{i} 0x{pc:x}") catch "");
        }
    }

    // 按选中的帧显示前后各两行，源码已移动时给出原路径。
    fn source(self: *Cli, t: mem.Allocator) void {
        const frames = self.d.source_stack(t, self.frame + 1) catch &.{};
        if (frames.len <= self.frame) {
            self.putf("error: cannot read the stack frame");
            return;
        }
        const loc = frames[self.frame].loc orelse {
            self.putf("error: no source location");
            return;
        };
        if (loc.line == 0 or loc.file.len == 0) {
            self.putf("error: no source location");
            return;
        }
        const bytes = io.read_file(io.blocking(), t, loc.file) catch {
            self.put("error: cannot read ");
            self.putf(loc.file);
            return;
        };
        const focus = loc.line as usize;
        var start: usize = 0;
        var line: usize = 1;
        while (start < bytes.len and line <= focus + 2) : (line += 1) {
            const end = start + (bytes[start..].index_of_byte('\n') orelse (bytes.len - start));
            if (line + 2 >= focus) {
                const stop = if (end > start and bytes[end - 1] == '\r') end - 1 else end;
                self.put(if (line == focus) "-> " else "   ");
                self.put(fmt.alloc_print(t, $"{line}  ") catch "");
                self.putf(bytes[start..stop]);
            }
            start = end + 1;
        }
        if (line <= focus) self.putf("error: source has changed since the build");
    }

    fn cmd_locals(self: *Cli, t: mem.Allocator, name: []const u8) void {
        const vars = self.selected_locals(t) catch {
            self.putf("error: no locals here");
            return;
        };
        if (name.len != 0) {
            const v = self.d.expression(t, vars, name) catch {
                self.putf("error: unknown value or invalid expression");
                return;
            };
            const kind = if (v.local) |local| (if (local.is_param) "param" else "local") else "value";
            self.putf(fmt.alloc_print(t, $"{kind} {name}: {v.type_name} = {v.text}") catch "");
            return;
        }
        for (vars) |v| {
            const kind = if (v.is_param) "param" else "local";
            self.putf(fmt.alloc_print(t, $"{kind} {v.name}: {v.type_name} = {v.text}") catch "");
        }
        if (self.out.items.len == 0) self.putf("no locals here");
    }

    fn selected_locals(self: *Cli, t: mem.Allocator) DebugError![]LocalValue {
        if (self.frame == 0) return self.d.locals(t);
        const frames = self.d.source_stack(t, self.frame + 1) catch |err| return err;
        if (self.frame >= frames.len) return error.not_found;
        const selected = frames[self.frame];
        return self.d.locals_at(t, selected.state, selected.physical, selected.site());
    }

    fn cmd_threads(self: *Cli, t: mem.Allocator) void {
        const ids = self.d.threads(t) catch return;
        const cur = self.d.current_thread();
        for (ids) |id| {
            const mark = if (id == cur) "*" else " ";
            self.putf(fmt.alloc_print(t, $"{mark} {id}") catch "");
        }
    }

    fn cmd_reg(self: *Cli, t: mem.Allocator, arg: []const u8) void {
        const r: Reg = if (posix.darwin) arm: {
            if (arg == "pc") break :arm .rip;
            if (arg == "sp") break :arm .rsp;
            if (arg == "fp") break :arm .rbp;
            if (arg == "cpsr") break :arm .eflags;
            self.putf("error: reg pc sp fp cpsr");
            return;
        } else if (arg == "rax") .rax else if (arg == "rbx") .rbx else if (arg == "rcx") .rcx else if (arg == "rdx") .rdx else if (arg == "rsi") .rsi else if (arg == "rdi") .rdi else if (arg == "rbp") .rbp else if (arg == "rsp") .rsp else if (arg == "rip") .rip else if (arg == "eflags") .eflags else {
            self.putf("error: reg rax rbx rcx rdx rsi rdi rbp rsp rip eflags");
            return;
        };
        const v = self.d.reg(r) catch {
            self.putf("error: can't read the register");
            return;
        };
        self.putf(fmt.alloc_print(t, $"{arg} = 0x{v:x} ({v})") catch "");
    }

    // 硬件观察点的长度取调试信息中的真实大小，拒绝截断大结构体。
    fn cmd_watch(self: *Cli, t: mem.Allocator, arg: []const u8) void {
        const vars = self.selected_locals(t) catch {
            self.putf("error: no locals here");
            return;
        };
        const v = self.d.evaluate(t, vars, arg) catch {
            self.putf("error: no such local or field");
            return;
        };
        if (v.in_register) {
            self.putf("error: a register value has no memory address to watch");
            return;
        }
        const len = v.ref.size;
        if (len != 1 and len != 2 and len != 4 and len != 8) {
            self.putf("error: select a 1, 2, 4 or 8 byte value");
            return;
        }
        if (self.d.watch(v.address, #trunc(u8, len), .write)) |id| {
            self.putf(fmt.alloc_print(t, $"watchpoint {id} on {arg} ({len} bytes)") catch "");
        } else |_| {
            self.putf("error: can't set the watchpoint (4 at most, aligned)");
        }
    }
};

fn next_word(s: []const u8, pos: *usize) []const u8 {
    var i = pos.*;
    while (i < s.len and s[i] == ' ') i += 1;
    const start = i;
    while (i < s.len and s[i] != ' ') i += 1;
    pos.* = i;
    return s[start..i];
}

fn rest(s: []const u8, pos: usize) []const u8 {
    var i = pos;
    while (i < s.len and s[i] == ' ') i += 1;
    var e = s.len;
    while (e > i and s[e - 1] == ' ') e -= 1;
    return s[i..e];
}

// ---------------------------------------------------------------- 测试：脚本化的会话，被调试的目标是 debugger.bsl 里的测试（名字片段 debuggee target）

import std.core.testing;
import std.io;
import std.sys.posix;
import .debugger.{launch};

fn contains(text: []const u8, want: []const u8) bool {
    return text.contains(want);
}

test "调试器命令行：下断点、运行、局部变量、调用栈、按行单步、条件、退出（Windows、Linux）" {
    if (posix.darwin) return; // macOS 的调试接口还没做
    var arena = mem.Arena.init(testing.allocator());
    const a = arena.allocator();
    const me = (io.process.exe_path(a) catch |err| { arena.deinit(); return err; }).?;
    var d = launch(a, me, "debuggee target") catch |err| { arena.deinit(); return err; };
    var cli = Cli.init(a, &d);
    const failed_with: ?anyerror = finish_value: {
        #expect(contains((cli.execute("help") catch |err| break :finish_value err).text, "break FUNC")) catch |err| break :finish_value err;
        #expect(contains((cli.execute("delete 42") catch |err| break :finish_value err).text, "error:")) catch |err| break :finish_value err;
        #expect(contains((cli.execute("ignore 1 abc") catch |err| break :finish_value err).text, "error:")) catch |err| break :finish_value err;
        // 错的命令不结束会话
        #expect(contains((cli.execute("nonsense") catch |err| break :finish_value err).text, "unknown command")) catch |err| break :finish_value err;
        #expect(contains((cli.execute("break no_such_function_here") catch |err| break :finish_value err).text, "not found")) catch |err| break :finish_value err;
        // 在 debuggee_two 的函数体开头下断点，加条件，运行：停在那里
        #expect(contains((cli.execute("b debuggee_two") catch |err| break :finish_value err).text, "breakpoint 1 at 0x")) catch |err| break :finish_value err;
        #expect(contains((cli.execute("cond 1 x >= 2") catch |err| break :finish_value err).text, "ok")) catch |err| break :finish_value err;
        const stop = (cli.execute("continue") catch |err| break :finish_value err).text;
        #expect(contains(stop, "breakpoint 1, ")) catch |err| break :finish_value err;
        #expect(contains(stop, "debuggee_two")) catch |err| break :finish_value err;
        #expect(contains(stop, "debugger.bsl:")) catch |err| break :finish_value err;
        // 形参、调用栈、线程
        #expect(contains((cli.execute("locals") catch |err| break :finish_value err).text, "param x: u32 = 2")) catch |err| break :finish_value err;
        #expect(contains((cli.execute("p x") catch |err| break :finish_value err).text, "param x: u32 = 2")) catch |err| break :finish_value err;
        #expect(contains((cli.execute("breaks") catch |err| break :finish_value err).text, "hits 1")) catch |err| break :finish_value err;
        #expect(contains((cli.execute("p (x + 2) * 3") catch |err| break :finish_value err).text, "i64 = 12")) catch |err| break :finish_value err;
        #expect(contains((cli.execute("p x % 2 == 0") catch |err| break :finish_value err).text, "bool = true")) catch |err| break :finish_value err;
        #expect(contains((cli.execute("p x / 0") catch |err| break :finish_value err).text, "error:")) catch |err| break :finish_value err;
        const bt = (cli.execute("bt") catch |err| break :finish_value err).text;
        #expect(contains(bt, "#0 ")) catch |err| break :finish_value err;
        #expect(contains(bt, "debuggee_two")) catch |err| break :finish_value err;
        #expect(contains((cli.execute("threads") catch |err| break :finish_value err).text, "* ")) catch |err| break :finish_value err;
        #expect(contains((cli.execute("reg rip") catch |err| break :finish_value err).text, "rip = 0x")) catch |err| break :finish_value err;
        // 按行单步：还在这个函数里
        const nx = (cli.execute("next") catch |err| break :finish_value err).text;
        #expect(contains(nx, "debugger.bsl:")) catch |err| break :finish_value err;
        // 跑到结束
        _ = cli.execute("delete 1") catch |err| break :finish_value err;
        const end = (cli.execute("c") catch |err| break :finish_value err).text;
        #expect(contains(end, "exited with code 0")) catch |err| break :finish_value err;
        #expect((cli.execute("quit") catch |err| break :finish_value err).quit) catch |err| break :finish_value err;
        break :finish_value null;
    };
    cli.deinit();
    d.deinit();
    arena.deinit();
    if (failed_with) |failure| return failure;
}
