//*
调试器的命令行前端（命令解释器）：一行一条命令，结果写进一个缓冲区；交互的 REPL、脚本、将来的 DAP 服务端都能套在它外面。
和 std.diag.debugger 一起：Windows 和 Linux x86_64 同一套命令（macOS 等 Mach 接口的调试器做完）。

    var d = try debugger.launch(a, "app", "");
    var cli = Cli.init(a, &d);
    // 用完后调用 cli.deinit()，提前返回也要释放。
    const r = cli.execute("break main");   // r.text 是要打给人看的、r.quit 为真时结束
    _ = cli.execute("continue");
    _ = cli.execute("locals");

命令（括号里是短名）：
  break FUNC | FILE:LINE | FILE:FUNC（b）  在函数体开头 / 源文件的某一行下断点（没有代码的行落在后面最近的一行；回话里写明落在哪）
  cond ID x >= 2 and !done     给断点加条件（一条算式）        ignore ID N   前 N 次命中不停        breaks   列出断点：落点、命中次数、条件
  delete ID（d）               删断点                                     watch NAME       盯住局部变量（硬件观察点，写时停）
  print EXPR（p）              变量、字段、元素、切出一段（xs[1..3]、xs[i..][0..4]）、算式（+ - * / %、比较、! and or、as f64、?? 和 catch；整数和小数）；
                               整句是调用时去调程序里的函数：p add(1, n)、p list.len()、局部的闭包 p scaled(2)（call.bsl）
                               p/x EXPR 十六进制，/b 二进制、/o 八进制、/c 字符；结构体、数组里的整数一起换
  set NAME = VALUE             改变量、字段、元素的值（n + 1、true、.blue、null）
  continue（c）  step（s）步入  next（n）步过  finish（f）跳出  stepi（si）单条指令
  step NAME                    这一行里有几个调用时只进叫 NAME 的那个（draw(size(), color()) 里直接进 draw）
  bt（where）  locals（l）  threads  thread TID  coroutines  coroutine N
  reg [名字]                   选中的那一层的寄存器（外层的只有调用前后不变的那几个）
  x WHERE [N]                  看内存：WHERE 是 0x 地址、寄存器（rsp + 16）、变量（切片看它的元素，指针看它指着的）；N 个字节
  disas [FUNC | 0x地址] [N]    反汇编：不写是现在这个函数，=> 是停着的那条；break *0x地址 在一条指令上下断点
  input TEXT                   往程序的标准输入写一行（TEXT 加换行；它停着也行，接着跑时读到）      eof   关掉它的标准输入
                               （launch_captured 起的才接着：编辑器、MCP 里；终端里直接调试时程序自己读终端）
  quit（q）
gdb、lldb、WinDbg 的习惯叫法也认（familiar）：run、backtrace、info locals、info breakpoints、tbreak、x/16 p、thread backtrace……
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList};
import std.core.text.{Nearest};
import ..debugger.{
    Completion, Debugger, Event, LocalValue, SourceFrame, StackFrame, assign_problem, fiber_stacks, is_call
};
import ..debugger.machine;
import ..debugger.machine.{Disassembler, Instruction};

const commands = [_][]const u8{
    "break", "cond", "ignore", "log", "delete", "breaks", "continue", "until", "jump", "step", "stepi", "next",
    "finish",
    "quit", "bt", "frame", "up", "down", "list", "locals", "print", "set", "watch", "threads", "thread", "coroutines",
    "coroutine", "reg", "x", "disas", "input", "eof", "help"
};

// 别的调试器里的叫法 → 这里的；前面几个字对上的换掉，后面的照抄。长的在前
const others = [_][2][]const u8{
    .{ "thread backtrace all", "bt" }, .{ "thread backtrace", "bt" }, .{ "backtrace", "bt" },
    .{ "thread list", "threads" }, .{ "thread select", "thread" }, .{ "thread step-in", "step" },
    .{ "thread step-over", "next" }, .{ "thread step-out", "finish" }, .{ "thread step-inst", "stepi" },
    .{ "process launch", "continue" }, .{ "process continue", "continue" }, .{ "process kill", "quit" },
    .{ "info locals", "locals" }, .{ "info args", "locals" }, .{ "info breakpoints", "breaks" },
    .{ "info break", "breaks" }, .{ "info b", "breaks" }, .{ "info watchpoints", "breaks" },
    .{ "info threads", "threads" }, .{ "info registers", "reg" }, .{ "info frame", "bt" }, .{ "info line", "list" },
    .{ "frame variable", "locals" }, .{ "frame select", "frame" }, .{ "breakpoint list", "breaks" },
    .{ "breakpoint delete", "delete" }, .{ "breakpoint set", "break" }, .{ "watchpoint set variable", "watch" },
    .{ "register read", "reg" }, .{ "memory read", "x" }, .{ "run", "continue" }, .{ "r", "continue" },
    .{ "start", "continue" }, .{ "cont", "continue" }, .{ "g", "continue" }, .{ "tbreak", "until" },
    .{ "advance", "until" },
    .{ "si", "stepi" },
    .{ "nexti", "stepi" },
    .{ "ni", "stepi" },
    .{ "into", "step" },
    .{ "i", "step" },
    .{ "step-in", "step" }, .{ "step-over", "next" }, .{ "step-out", "finish" }, .{ "fin", "finish" },
    .{ "disassemble", "disas" }, .{ "args", "locals" }, .{ "vars", "locals" }, .{ "dv", "locals" }, .{ "k", "bt" },
    .{ "call", "print" }, .{ "expression", "print" }, .{ "expr", "print" }, .{ "po", "print" }, .{ "inspect", "print" },
    .{ "ptype", "print" }, .{ "whatis", "print" }, .{ "display", "print" }, .{ "kill", "quit" }, .{ "exit", "quit" },
    .{ "bl", "breaks" }, .{ "bp", "break" }, .{ "bc", "delete" }, .{ "assign", "set" }
};

// gdb、lldb、WinDbg 手熟的写法换成这里的
fn familiar(t: mem.Allocator, line: []const u8) []const u8 {
    const said = line.trim();
    for x in others {
        const after = said.strip_prefix(x[0]) ?? continue;
        if (after.len != 0 and after[0] != ' ') continue;
        var args = after.trim();
        if (x[0] == "breakpoint set") { // -n main、-f a.bsl -l 12
            if (args.strip_prefix("-n ")) |name| args = name.trim();
            if (args.split_once(" -l ")) |two|
                args = fmt.alloc_print(t, $"{(two.head.strip_prefix("-f ") ?? two.head).trim()}:{two.tail.trim()}");
        }
        return fmt.alloc_print(t, $"{x[1]} {args}").trim();
    }
    // p/x n：换个进制看；x/16xb p：看 16 个字节，w 是 4 个一份、g 是 8 个
    if (said.starts_with("p/") or said.starts_with("print/")) {
        return fmt.alloc_print(t, $"print {said[said.index_of("/").! ..]}");
    }
    if (said.strip_prefix("x/")) |how| {
        const two = how.split_once(" ") ?? return line;
        var n: usize = 0;
        var unit: usize = 1;
        for c in two.head {
            if (c >= '0' and c <= '9') n = n * 10 + (c - '0');
            if (c == 'h') unit = 2 else if (c == 'w') unit = 4 else if (c == 'g') unit = 8;
        }
        return fmt.alloc_print(t, $"x {two.tail.trim()} {#max(n, 1) * unit}");
    }
    return line;
}

test "别的调试器的写法换成这里的；本来就是这里的不动" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const t = arena.allocator();
    const pairs = [_][2][]const u8{
        .{ "run", "continue" }, .{ "info locals", "locals" }, .{ "backtrace", "bt" }, .{ "tbreak main", "until main" },
        .{ "breakpoint set -f a.bsl -l 12", "break a.bsl:12" }, .{ "breakpoint set -n main", "break main" },
        .{ "p/x n + 1", "print /x n + 1" }, .{ "x/4w p", "x p 16" }, .{ "call add(1, 2)", "print add(1, 2)" },
        .{ "print running", "print running" }, .{ "break run", "break run" }, .{ "reg rax", "reg rax" }, .{ "s", "s" },
        .{ "into draw", "step draw" }, .{ "si", "stepi" }
    };
    for x in pairs { try #expect(familiar(t, x[0]) == x[1]); }
}

test "p/x：值里的整数换进制，小数、文字、地址、长度不动" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const t = arena.allocator();
    try #expect(in_base(t, "65682", "u32", 'x') == "0x10092" and in_base(t, "-2", "i8", 'x') == "0xfe");
    try #expect(in_base(t, "-2", "i16", 'b') == "0b1111111111111110" and in_base(t, "65", "u8", 'c') == "65 'A'");
    try #expect(in_base(t, "{ op = 19, at = [1, -2], k = 1.5, s = \"12 \\\" 3\" len=2 }", "P", 'x')
        == "{ op = 0x13, at = [0x1, -0x2], k = 1.5, s = \"12 \\\" 3\" len=2 }");
    try #expect(in_base(t, "0x7ff6 -> { n = 8 }", "*P", 'o') == "0x7ff6 -> { n = 0o10 }");
}

pub const Result = struct { text: []const u8, quit: bool = false };

pub const Cli = struct {
    a: mem.Allocator,
    d: *Debugger,
    exit_code: ?u32 = null,
    frame: usize = 0,
    out: RawList(u8) = .{}, // 最近一条命令的输出（下一条命令开头清掉）
    disassembler: ?Disassembler = null, // disas 要的：std 里不带，编译器接上 LLVM 的
    logs: RawList(Log) = .{}, // 日志断点的那句话（log ID MESSAGE）：到了不停，打一句接着跑

    const Log = struct { id: u32, text: []u8 };

    pub fn init(a: mem.Allocator, d: *Debugger) Cli {
        return .{ .a, .d };
    }

    pub fn deinit(self: *Cli) void {
        self.out.deinit(self.a);
        for x in self.logs.items { mem.free(self.a, x.text); }
        self.logs.deinit(self.a);
    }

    fn log_of(self: *const Cli, id: u32) ?[]const u8 {
        for x in self.logs.items { if (x.id == id) return x.text; }
        return null;
    }

    fn drop_log(self: *Cli, id: u32) void {
        for x, i in self.logs.items, [0..) {
            if (x.id != id) continue;
            mem.free(self.a, x.text);
            self.logs.swap_remove(i);
            return;
        }
    }

    // 接着跑；到了日志断点打一句再接着跑，到别的地方停下才算完。同一个地方有几个断点的各管各的：
    // 日志断点打它的那句，另有一个该停的（条件成立的、until 的临时断点）就停在它上
    fn resumed(self: *Cli, t: mem.Allocator) !Event {
        while (true) {
            const ev = try self.d.resume();
            if (ev != .breakpoint or self.d.passed.items.len == 0) return ev;
            var stop: ?u32 = null;
            for id in self.d.passed.items {
                if (self.log_of(id)) |message| {
                    self.put(self.d.log_text(t, message)); // 末尾自带换行
                } else if (stop == null) {
                    stop = id;
                }
            }
            if (stop) |id| return .{ .breakpoint = id };
        }
    }

    // log ID MESSAGE：给断点写日志消息；MESSAGE 空着是去掉
    fn cmd_log(self: *Cli, arg: []const u8) void {
        var pos: usize = 0;
        const id = fmt.parse_int(u32, next_word(arg, &pos), 10) catch 0;
        if (self.d.break_addr(id) == null) {
            self.putf("error: log ID MESSAGE requires an existing breakpoint (MESSAGE: text with {expressions}; empty removes it)");
            return;
        }
        self.drop_log(id);
        const message = rest(arg, pos);
        if (message.len != 0) self.logs.push(self.a, .{ .id, .text = mem.dupe(self.a, u8, message) });
        self.putf("ok");
    }

    fn put(self: *Cli, s: []const u8) void {
        self.out.append_slice(self.a, s);
    }

    fn putf(self: *Cli, s: []const u8) void {
        self.put(s);
        self.put("\n");
    }

    // 执行一条命令；出错的命令把原因写进文本、不返回错误（命令行里敲错一条不该结束会话）
    pub fn execute(self: *Cli, written: []const u8) Result {
        self.out.clear();
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        const t = arena.allocator();
        const line = familiar(t, written);
        var pos: usize = 0;
        const cmd = next_word(line, &pos);
        const arg = rest(line, pos);
        if (cmd.len == 0) return .{ .text = "" };
        if (cmd == "quit" or cmd == "q") return .{ .text = "", .quit = true };
        if (cmd == "help" or cmd == "h" or cmd == "?") {
            self.putf("break FUNC|FILE:LINE|FILE:FUNC [if NAME >= N] (b)   cond ID NAME >= N   ignore ID COUNT   log ID MESSAGE (print it, don't stop)   delete ID (d)   breaks");
            self.putf("continue (c)   until FUNC|FILE:LINE (u)   jump [FILE:]LINE (run from there next)   step (s, into calls; step NAME: that call)   next (n)   finish (f)   stepi (one instruction)   quit (q)");
            self.putf("bt [N] (where)   frame N   up   down   list   locals (l)   print EXPR (p)   set NAME = VALUE   watch NAME   threads   thread TID   coroutines   coroutine N   reg NAME   complete EXPR");
            self.putf("input TEXT (a line for the program's standard input)   eof (close its standard input)");
            self.putf("x WHERE [N] (memory)   disas [FUNC] [N]   gdb and lldb names work too: run, backtrace, info locals, info breakpoints, tbreak, x/16 p, …");
        } else if (cmd == "breaks") {
            for b in self.d.points.items {
                const addr = self.d.break_addr(b.id) ?? continue;
                const when = if (b.condition.len != 0) fmt.alloc_print(t, $", if {b.condition}") else "";
                const says = if (self.log_of(b.id)) |m| fmt.alloc_print(t, $", log {m}") else "";
                self.putf(fmt.alloc_print(
                    t,
                    $"breakpoint {b.id} at 0x{addr:x}{self.place(t, b.id)}, hits {b.hits}, ignore {b.ignore}{when}{says}"
                ));
            }
            for w in self.d.watches.items {
                self.putf(fmt.alloc_print(t, $"watchpoint {w.id} at 0x{w.addr:x}, {w.len} bytes"));
            }
            if (self.d.points.items.len + self.d.watches.items.len == 0) self.putf("no breakpoints");
        } else if (cmd == "break" or cmd == "b") {
            self.cmd_break(t, arg);
        } else if (cmd == "cond") {
            var p: usize = 0;
            const id = fmt.parse_int(u32, next_word(arg, &p), 10) catch 0;
            if (self.d.set_condition(id, rest(arg, p))) |_| self.putf("ok")
            else |_| self.putf("error: no such breakpoint or bad condition (write: cond ID name >= 5)");
        } else if (cmd == "ignore") {
            self.cmd_ignore(arg);
        } else if (cmd == "log") {
            self.cmd_log(arg);
        } else if (cmd == "delete" or cmd == "d") {
            const id = fmt.parse_int(u32, arg, 10) catch 0;
            const before = self.d.points.items.len + self.d.watches.items.len;
            self.d.clear_break(id);
            self.d.clear_watch(id);
            self.drop_log(id);
            self.putf(if (before == self.d.points.items.len
                + self.d.watches.items.len) "error: no such breakpoint or watchpoint"
                else "ok");
        } else if (cmd == "continue" or cmd == "c") {
            self.report(t, self.resumed(t));
        } else if (cmd == "until" or cmd == "u") {
            self.cmd_until(t, arg);
        } else if (cmd == "jump") {
            self.cmd_jump(t, arg);
        } else if (cmd == "complete") {
            self.cmd_complete(t, line[line.len - line[pos..].trim_start().len ..]); // 末尾的空格留着：“1 + ”后面要接
        } else if ((cmd == "step"
            or cmd == "s"
            or cmd == "next"
            or cmd == "n"
            or cmd == "stepi"
            or cmd == "f"
            or cmd == "finish")
                and self.d.tid != self.d.event_tid) {
            self.putf(fmt.alloc_print(t, $"error: select the stopped thread first (thread {self.d.event_tid})"));
        } else if (cmd == "stepi") {
            self.report(t, self.d.step());
        } else if (cmd == "next" or cmd == "n") {
            self.report(t, self.d.next_line());
        } else if (cmd == "step" or cmd == "s") {
            self.report(t, if (arg.len == 0) self.d.step_line() else self.d.step_into(arg));
        } else if (cmd == "finish" or cmd == "f") {
            self.report(t, self.d.step_out());
        } else if (cmd == "bt" or cmd == "where") {
            self.cmd_bt(t, arg);
        } else if (cmd == "list") {
            self.source(t);
        } else if (cmd == "up") {
            self.cmd_shift(t, 1);
        } else if (cmd == "down") {
            self.cmd_shift(t, -1);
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
            if (arg.len == 0)
                self.putf("error: print EXPR (print/x in hex, /b in binary, /o in octal, /c as a character)")
            else if (arg[0] == '/') { // /x EXPR
                const two = arg[1..].split_once(" ") ?? .{ .head = arg[1..], .tail = "" };
                if (two.tail.trim().len == 0) self.putf("error: print/x EXPR")
                else self.cmd_locals(t, two.tail.trim(), if (two.head.len == 0) 0 else two.head[^1]);
            } else self.cmd_locals(t, arg);
        } else if (cmd == "threads") {
            self.cmd_threads(t);
        } else if (cmd == "thread") {
            const tid = fmt.parse_int(u32, arg, 10) catch 0;
            if (self.d.select_thread(tid)) |_| {
                self.frame = 0;
                self.putf("ok");
            } else |_| self.putf("error: no such thread");
        } else if (cmd == "coroutines") {
            self.cmd_coroutines(t);
        } else if (cmd == "coroutine") {
            const all = fiber_stacks(self.d, t, 64) catch &.{};
            const n = fmt.parse_int(usize, arg, 10) catch 0;
            if (n == 0 or n > all.len) self.putf("error: no such coroutine (list them with 'coroutines')")
            else {
                self.d.select_coroutine(all[n - 1].at);
                // 直接站到自己的代码那一层：里面几层是标准库在等
                self.frame = 0;
                const frames = self.d.source_stack(t, 64) catch &.{};
                for f, i in frames, [0..) {
                    const l = f.loc ?? continue;
                    if (l.line == 0 or l.func.starts_with("std.")) continue;
                    self.frame = i;
                    break;
                }
                if (frames.len != 0) self.show_frame(t, self.frame, frames[self.frame]);
            }
        } else if (cmd == "x") {
            self.cmd_memory(t, arg);
        } else if (cmd == "disas") {
            self.cmd_disas(t, arg);
        } else if (cmd == "reg") {
            self.cmd_reg(t, arg);
        } else if (cmd == "set") {
            self.cmd_set(t, arg);
        } else if (cmd == "watch") {
            self.cmd_watch(t, arg);
        } else if (cmd == "input") {
            self.cmd_input(t, arg);
        } else if (cmd == "eof") {
            if (self.d.input == null) {
                self.putf(no_input);
            } else {
                self.d.end_input();
                self.putf("closed the program's standard input");
            }
        } else {
            var near = Nearest.to(cmd);
            for c in commands { near.offer(c); }
            const like = if (near.found()) |x| fmt.alloc_print(t, $"; did you mean '{x}'?") else " (try help)";
            self.putf(fmt.alloc_print(t, $"error: unknown command '{cmd}'{like}"));
        }
        return .{ .text = self.out.items };
    }

    fn cmd_ignore(self: *Cli, arg: []const u8) void {
        const usage = "error: ignore ID COUNT requires an existing breakpoint and a non-negative count";
        var pos: usize = 0;
        const id = fmt.parse_int(u32, next_word(arg, &pos), 10) catch { self.putf(usage); return; };
        const count = fmt.parse_int(u32, rest(arg, pos), 10) catch { self.putf(usage); return; };
        if (self.d.break_addr(id) == null) {
            self.putf(usage);
            return;
        }
        self.d.set_ignore(id, count);
        self.putf("ok");
    }

    // break 位置，或者一句写完 break 位置 if 条件
    fn cmd_break(self: *Cli, t: mem.Allocator, arg0: []const u8) void {
        const split = arg0.index_of(" if ");
        const arg = if (split) |i| arg0[0..i].trim() else arg0;
        const n = self.set_break(t, arg, "break") ?? return;
        if (split) |i| if (self.d.set_condition(n, arg0[i + 4 ..].trim())) |_| {} else |_| {
            self.d.clear_break(n);
            return self.putf(fmt.alloc_print(
                t, $"error: bad condition '{arg0[i + 4 ..].trim()}' (write: break FILE:LINE if name >= 5)"
            ));
        };
        const places = self.d.break_places(n);
        const more = if (places > 1) fmt.alloc_print(t, $" ({places} places)") else "";
        // 落在哪一行写出来：给的那一行没有代码时断点下在后面最近的有代码的一行
        const addr = self.d.break_addr(n).!;
        self.putf(fmt.alloc_print(t, $"breakpoint {n} at 0x{addr:x}{more}{self.place(t, n)}"));
    }

    // 跑到那里：下一个临时的断点、继续，停下以后（停在哪都算）拿掉。那里本来有别的断点也不相干：
    // 它的条件不成立、它是日志断点，到了照样停
    fn cmd_until(self: *Cli, t: mem.Allocator, arg: []const u8) void {
        const n = self.set_break(t, arg, "until") ?? return;
        self.report(t, self.resumed(t));
        self.d.drop_temporary(n);
    }

    // 下一条语句挪到那一行；只写行号是现在这个文件的
    fn cmd_jump(self: *Cli, t: mem.Allocator, arg: []const u8) void {
        if (self.d.tid != self.d.event_tid)
            return self.putf(fmt.alloc_print(t, $"error: select the stopped thread first (thread {self.d.event_tid})"));
        const colon = arg.last_index_of(":");
        const line = fmt.parse_int(u32, if (colon) |at| arg[at + 1 ..] else arg, 10) catch {
            return self.putf("error: jump LINE or jump FILE:LINE");
        };
        const now = self.d.location(t);
        const file = if (colon) |at| arg[0..at] else if (now != null) now.file else "";
        const to = self.d.jump(t, file, line) catch |e| return self.putf(fmt.alloc_print(
            t, $"error: {jump_problem(e)}"
        ));
        self.frame = 0;
        self.putf(fmt.alloc_print(t, $"next: {last_part(to.file)}:{to.line} ({to.func})"));
        self.source(t);
    }

    fn expression_words(self: *Cli, t: mem.Allocator, arg: []const u8) Completion {
        const frames = self.d.source_stack(t, 128) catch &.{};
        const vars = (if (self.frame < frames.len) self.d.locals_at(
            t, frames[self.frame].state, frames[self.frame].physical, frames[self.frame].site()
        ) else self.d.locals(t)) catch &.{};
        return self.d.complete(t, vars, arg, arg.len);
    }

    /// 命令行打了一半按 Tab（std.io.terminal 的 LineReader.complete）：头一个词是命令，停在哪的那几条后面是函数，别的后面是式子。
    /// 能补成的放进 out（从 t 分配），返回正在打的那个词从第几个字节起
    pub fn complete(self: *Cli, @arena t: mem.Allocator, head: []const u8, out: *List([]const u8)) usize {
        const lead = head.len - head.trim_start().len;
        const n = head[lead..].index_of(" ") ?? {
            for c in commands { out.push(fmt.alloc_print(t, $"{c} ")); }
            return lead;
        };
        const cmd = head[lead .. lead + n];
        const from = lead + n + 1;
        if (cmd in .{ "break", "b", "tbreak", "until" } and !head[from..].contains(" ")) {
            var names: RawList([]const u8) = .{};
            self.d.functions_like(t, head[from..], 40, &names);
            for s in names.items {
                const last = if (s.last_index_of(".")) |i| s[i + 1 ..] else s;
                if (!out.items.any(|x| => x == last)) out.push(last);
            }
            return from;
        }
        const c = self.expression_words(t, head[from..]);
        for w in c.words { out.push(w.name); }
        return from + c.from;
    }

    fn cmd_complete(self: *Cli, t: mem.Allocator, arg: []const u8) void {
        const c = self.expression_words(t, arg);
        for w in c.words {
            self.putf(fmt.alloc_print(
                t, $"{arg[0..c.from]}{w.name}{if (w.type_name.len != 0) ": " else ""}{w.type_name}"
            ));
        }
        if (c.words.len == 0) self.putf("nothing to complete");
    }

    // 往外（+1）、往里（-1）换一帧
    fn cmd_shift(self: *Cli, t: mem.Allocator, by: i32) void {
        const frames = self.d.source_stack(t, 128) catch &.{};
        if (by < 0 and self.frame == 0) return self.putf("error: this is the innermost frame");
        const n = if (by < 0) self.frame - 1 else self.frame + 1;
        if (n >= frames.len) return self.putf("error: this is the outermost frame");
        self.frame = n;
        self.show_frame(t, n, frames[n]);
    }

    // 照 FUNC 或 FILE:LINE 下断点，给它的编号；下不了的说为什么（word 是哪条命令：写在用法里）
    fn set_break(self: *Cli, t: mem.Allocator, arg: []const u8, word: []const u8) ?u32 {
        if (arg.len == 0) {
            self.putf(fmt.alloc_print(t, $"error: {word} FUNC or {word} FILE:LINE"));
            return null;
        }
        if (arg.starts_with("*0x")) { // 一条指令的地址
            const addr = fmt.parse_int(u64, arg[3..], 16) catch 0;
            if (addr != 0) if (self.d.break_address(addr)) |id| return id else |_| {};
            self.putf(fmt.alloc_print(t, $"error: can't put a breakpoint at {arg[1..]}"));
            return null;
        }
        var colon: ?usize = null;
        for c, i in arg, [0..) {
            if (c == ':' and i > 1) colon = i; // 跳过 C:\ 这样的盘符
        }
        var id: !u32 = undefined;
        if (colon) |ci| {
            const file = arg[0..ci];
            const after = arg[ci + 1 ..];
            const line = fmt.parse_int(u32, after, 10) catch { // git.bsl:changes：那个文件里叫这个的函数
                const module = module_of(file);
                if (module.len != 0)
                    if (self.d.break_function_body(fmt.alloc_print(t, $"{module}.{after}"))) |n| return n else |_| {};
                self.putf(fmt.alloc_print(
                    t,
                    $"error: not found: no function named '{after}' in {file} (after ':' goes a line number or a function's name)"
                ));
                return null;
            };
            id = self.d.break_line(file, line);
        } else if (fmt.parse_int(u32, arg, 10)) |line| { // b 10：停着的这个文件的第 10 行
            const now = self.d.location(t);
            if (now == null or now.file.len == 0) {
                self.putf(fmt.alloc_print(
                    t,
                    $"error: line {line} of which file? The program isn't stopped in one yet: write {word} FILE:{line}"
                ));
                return null;
            }
            id = self.d.break_line(now.file, line);
        } else |_| id = self.d.break_function_body(arg);
        if (id) |n| {
            return n;
        } else |_| {
            if (colon) |ci| {
                self.putf(fmt.alloc_print(
                    t,
                    $"error: not found: no code at line {arg[ci + 1 ..]} of {arg[0..ci]} or after it (is the file part of the program, built with debug info?)"
                ));
            } else {
                self.putf(fmt.alloc_print(
                    t, $"error: not found: no function named '{arg}' (is the program built with debug info?)"
                ));
            }
            return null;
        }
    }

    // 文件 → 它的模块名的最后一段：git.bsl → git、a/net.windows.bsl → net、dom/index.bsl → dom（只写了 index.bsl 的看不出）
    fn module_of(file: []const u8) []const u8 {
        const name = last_part(file);
        const stem = name.before(".");
        if (stem != "index") return stem;
        return last_part(file[0 .. file.len - name.len].trim_end("/\\"));
    }

    // 断点落在源码的哪：" file.bsl:12 (函数)"；查不到是空的
    fn place(self: *Cli, t: mem.Allocator, id: u32) []const u8 {
        const f = self.d.break_location(t, id) ?? return "";
        if (f.line == 0) return if (f.func.len != 0) fmt.alloc_print(t, $" ({f.func})") else "";
        var name = f.file;
        for ch, i in f.file, [0..) { if (ch == '/' or ch == '\\') name = f.file[i + 1 ..]; }
        return fmt.alloc_print(t, $" {name}:{f.line} ({f.func})");
    }

    // 停下以后打印：为什么停、停在哪
    fn report(self: *Cli, t: mem.Allocator, r: !Event) void {
        const ev = r catch {
            self.putf("error: the program can't continue");
            return;
        };
        self.frame = 0;
        switch (ev) {
            .breakpoint => |id| self.put(fmt.alloc_print(t, $"breakpoint {id}, ")),
            .watchpoint => |id| self.put(fmt.alloc_print(t, $"watchpoint {id}, ")),
            .stepped, .paused => {},
            .exception => |x| {
                // panic、断言没过：停的那层在运行时里，直接选中外面出事的那一层（locals、list、p 都看它）
                const frames = self.d.source_stack(t, 64) catch &.{};
                if (self.d.fault(t, frames)) |f| {
                    self.frame = f.frame;
                    const what = if (f.message.len != 0) fmt.alloc_print(t, $"panic: {f.message}")
                        else "assertion failed";
                    self.put(fmt.alloc_print(t, $"{what}, frame #{f.frame} "));
                    if (frames[f.frame].loc) |loc| {
                        self.put(loc.func);
                        if (loc.line != 0) self.put(fmt.alloc_print(t, $" {loc.file}:{loc.line}"));
                    }
                    self.put("\n");
                    return;
                }
                self.put(fmt.alloc_print(t, $"exception 0x{x.code:x} at 0x{x.address:x}, "));
            },
            .exited => |code| {
                self.exit_code = code;
                self.putf(fmt.alloc_print(t, $"exited with code {code}"));
                return;
            },
        }
        self.put_location(t);
    }

    fn put_location(self: *Cli, t: mem.Allocator) void {
        if (self.d.location(t)) |f| {
            self.put(f.func);
            if (f.line != 0) self.put(fmt.alloc_print(t, $" {f.file}:{f.line}"));
            self.put("\n");
        } else {
            const pc = self.d.pc() catch 0;
            self.putf(fmt.alloc_print(t, $"at 0x{pc:x} (no symbols)"));
        }
    }

    // bt 5 是最里面的五层，bt -5 是最外面的五层（同 gdb）
    fn cmd_bt(self: *Cli, t: mem.Allocator, arg: []const u8) void {
        const frames = self.d.source_stack(t, 128) catch {
            self.putf("error: can't unwind the stack");
            return;
        };
        // 选中的不是最里面那层时标出来（panic 停下时选的是出事的那层）
        const n = fmt.parse_int(i32, arg) catch 0;
        const from = if (n < 0) frames.len -| #abs(n) as usize else 0;
        const to = if (n > 0) #min(n as usize, frames.len) else frames.len;
        for f, i in frames[from..to], [from..) {
            self.show_frame(t, i, f, if (i == self.frame and i != 0) "  <- selected" else "");
        }
        if (to < frames.len) self.putf(fmt.alloc_print(t, $"({frames.len - to} more)"));
    }

    fn show_frame(self: *Cli, t: mem.Allocator, i: usize, frame: SourceFrame, mark: []const u8 = "") void {
        const pc = frame.state.source_pc(frame.physical);
        if (frame.loc) |fr| {
            const suffix = if (fr.inlined) " [inlined]" else "";
            if (fr.file.len == 0 or fr.line == 0) { // 第 0 行：编译器造的入口、转接函数
                self.putf(fmt.alloc_print(t, $"#{i} {fr.func} 0x{pc:x}{mark}")); // 只有符号表里的名字
            } else {
                self.putf(fmt.alloc_print(t, $"#{i} {fr.func} {fr.file}:{fr.line}{suffix}{mark}"));
            }
        } else {
            self.putf(fmt.alloc_print(t, $"#{i} 0x{pc:x}{mark}"));
        }
    }

    // 按选中的帧显示前后各两行，源码已移动时给出原路径。
    fn source(self: *Cli, t: mem.Allocator) void {
        const frames = self.d.source_stack(t, self.frame + 1) catch &.{};
        if (frames.len <= self.frame) {
            self.putf("error: cannot read the stack frame");
            return;
        }
        const loc = frames[self.frame].loc;
        if (loc == null) {
            self.putf("error: no source location");
            return;
        }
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
            const end = start + (bytes[start..].index_of_byte('\n') ?? (bytes.len - start));
            if (line + 2 >= focus) {
                const stop = if (end > start and bytes[end - 1] == '\r') end - 1 else end;
                self.put(if (line == focus) "-> " else "   ");
                self.put(fmt.alloc_print(t, $"{line}  "));
                self.putf(bytes[start..stop]);
            }
            start = end + 1;
        }
        if (line <= focus) self.putf("error: source has changed since the build");
    }

    // how：换哪种进制看（p/x 的 x），0 是照常
    fn cmd_locals(self: *Cli, t: mem.Allocator, name: []const u8, how: u8 = 0) void {
        const vars = self.selected_locals(t) catch {
            self.putf("error: no locals here");
            return;
        };
        if (name.len != 0) {
            const v = self.d.typed(t, vars, name) catch |e| {
                self.putf(fmt.alloc_print(t, $"error: {self.d.problem(t, name, e)}"));
                return;
            };
            const named = if (is_call(t, name)) null else v.local; // 调用的结果不是哪个变量
            const kind = if (named) |local| (if (local.is_param) "param" else "local") else "value";
            self.putf(fmt.alloc_print(
                t, $"{kind} {name}: {v.type_name} = {if (how == 0) v.text else in_base(t, v.text, v.type_name, how)}"
            ));
            return;
        }
        for v in vars {
            const kind = if (v.is_param) "param" else "local";
            self.putf(fmt.alloc_print(t, $"{kind} {v.name}: {v.type_name} = {v.text}"));
        }
        if (self.out.items.len == 0) self.putf("no locals here");
    }

    fn selected_locals(self: *Cli, t: mem.Allocator) ![]LocalValue {
        if (self.frame == 0) return self.d.locals(t);
        const frames = try self.d.source_stack(t, self.frame + 1);
        if (self.frame >= frames.len) return error.not_found;
        const selected = frames[self.frame];
        return self.d.locals_at(t, selected.state, selected.physical, selected.site());
    }

    // 一个线程一行：选中的带 *，编号、名字、停在哪
    fn cmd_threads(self: *Cli, t: mem.Allocator) void {
        const cur = self.d.current_thread();
        defer self.d.select_thread(cur) catch {};
        for id in self.d.threads(t) {
            const name = self.d.thread_info(t, id).name;
            const at = if (self.d.select_thread(id)) |_| self.whereabouts(t) else |_| "";
            self.putf(fmt.alloc_print(
                t,
                $"{if (id == cur) "*" else " "} {id}{if (name.len != 0) " " else ""}{name}{if (at.len != 0) "  " else ""}{at}"
            ));
        }
    }

    // 停着的协程：停在同一个地方的一行，最里面一层自己的代码写出来
    fn cmd_coroutines(self: *Cli, t: mem.Allocator) void {
        const all = fiber_stacks(self.d, t, 64) catch &.{};
        if (all.len == 0) return self.putf("no coroutines are waiting");
        for *s, i in all, [1..) {
            const at = if (!s.started) "not started yet" else self.innermost(t, s.frames);
            const many = if (s.count == 1) "" else fmt.alloc_print(t, $"{s.count} coroutines ");
            self.putf(fmt.alloc_print(t, $"{if (self.d.fiber == s.at) "*" else " "} {i}  {many}{at}"));
        }
    }

    // 选中的线程停在哪：最里面一层自己的代码（标准库、系统里的不算），真的停在更里面时带上那一层（等锁、等别的线程）
    fn whereabouts(self: *Cli, t: mem.Allocator) []const u8 {
        return self.innermost(t, self.d.source_stack(t, 64) catch return "");
    }

    fn innermost(self: *Cli, t: mem.Allocator, frames: []const SourceFrame) []const u8 {
        _ = self;
        if (frames.len == 0) return "";
        const top = if (frames[0].loc) |fr| fr.func else "";
        // 自己的代码；一层也没有时标准库里做事的那层（http 在等连接的 serve_on）；再没有就是最里面有行号的
        for pass in [0 as u32 .. 3) {
            for f in frames {
                const fr = f.loc ?? continue;
                if (fr.file.len == 0 or fr.line == 0) continue;
                const plumbing = fr.func.starts_with("bs_")
                    or fr.func.starts_with("std.io.")
                    or fr.func.starts_with("std.core.");
                if (pass == 0 and (plumbing or fr.func.starts_with("std.")) or pass == 1 and plumbing) continue;
                const deeper = if (fr.func == top) "" else fmt.alloc_print(t, $"  (in {top})");
                return fmt.alloc_print(t, $"{fr.func} {fr.file}:{fr.line}{deeper}");
            }
        }
        return top;
    }

    // 选中的那一层（bt 里的第几层）
    fn selected_frame(self: *Cli, t: mem.Allocator) ?StackFrame {
        const frames = self.d.source_stack(t, self.frame + 1) catch return null;
        return if (self.frame < frames.len) frames[self.frame].state else null;
    }

    fn cmd_reg(self: *Cli, t: mem.Allocator, arg: []const u8) void {
        const frame = self.selected_frame(t) ?? return self.putf("error: can't read the registers");
        var found = false;
        for r in machine.registers(self.d, t, &frame) {
            if (arg.len != 0 and arg != r.name) continue;
            found = true;
            const note = if (r.note.len != 0) fmt.alloc_print(t, $"  <{r.note}>") else "";
            self.putf(fmt.alloc_print(t, $"{r.name:<6} = 0x{r.value:x} ({r.value}){note}"));
        }
        if (!found) self.putf(fmt.alloc_print(
            t, $"error: no register '{arg}' known in this frame (outer frames know only the ones a call keeps)"
        ));
    }

    // x WHERE [N]：最后一个词是数时它是几个字节（x rsp + 16 32）
    fn cmd_memory(self: *Cli, t: mem.Allocator, arg: []const u8) void {
        var what = arg;
        var n: ?usize = null;
        if (arg.last_index_of(" ")) |at| {
            const before = arg[0..at].trim_end();
            const op = before.ends_with("+") or before.ends_with("-");
            if (!op) if (fmt.parse_int(usize, arg[at + 1 ..], 0)) |x| {
                n = x;
                what = before;
            } else |_| {};
        }
        if (what.len == 0) return self.putf("error: x WHERE [BYTES], where WHERE is 0x…, a register or a variable");
        const frame = self.selected_frame(t) ?? return self.putf("error: can't read the registers");
        const vars = self.selected_locals(t) catch &.{};
        const at = machine.area(self.d, t, &frame, vars, what)
            ?? return self.putf(fmt.alloc_print(
                t, $"error: '{what}' isn't an address, a register or a variable in memory"
            ));
        const want = n ?? #min(at.len ?? 64, 256) as usize;
        const bytes = machine.memory(self.d, t, at.addr, #min(want, 65536));
        if (bytes.len == 0) return self.putf(fmt.alloc_print(t, $"error: can't read memory at 0x{at.addr:x}"));
        self.put(machine.dump(t, at.addr, bytes));
    }

    fn cmd_disas(self: *Cli, t: mem.Allocator, arg: []const u8) void {
        const how = self.disassembler ?? return self.putf("error: there's no disassembler here (use 'basalt debug')");
        var pos: usize = 0;
        const word = next_word(arg, &pos);
        const count = fmt.parse_int(usize, rest(arg, pos), 10) catch null;
        const now = self.d.pc() catch 0;
        var at = now;
        if (word.starts_with("0x")) {
            at = fmt.parse_int(u64, word[2..], 16) catch return self.putf("error: disas [FUNC | 0xADDRESS] [COUNT]");
        } else if (word.len != 0) {
            @allow(.deinit) // 在这条命令的区里
            var all: RawList(u64) = .{};
            self.d.find_functions(t, word, &all) catch {};
            if (all.items.len == 0) return self.putf(fmt.alloc_print(t, $"error: no function named '{word}'"));
            at = all.items[0];
        } else if (self.selected_frame(t)) |f| {
            at = f.source_pc(self.frame);
        }
        const code = if (word.starts_with("0x")) machine.disassemble(self.d, t, &how, at, count ?? 16)
            else machine.disassemble_function(self.d, t, &how, at, count ?? 400);
        if (code.len == 0) return self.putf(fmt.alloc_print(t, $"error: can't read memory at 0x{at:x}"));
        self.put_code(t, code, now);
    }

    // 换了源码行时先写一行是哪
    fn put_code(self: *Cli, t: mem.Allocator, code: []const Instruction, now: u64) void {
        var line: u32 = 0;
        var func: []const u8 = "";
        for x in code {
            if (x.line != 0 and (x.line != line or x.func != func)) {
                self.putf(fmt.alloc_print(t, $"{last_part(x.file)}:{x.line} ({x.func})"));
                line = x.line;
                func = x.func;
            }
            const mark = if (x.addr == now) "=>" else "  ";
            self.putf(fmt.alloc_print(t, $"{mark} 0x{x.addr:x} <+0x{x.offset:x}>  {x.text}"));
        }
    }

    // 硬件观察点的长度取调试信息中的真实大小，拒绝截断大结构体。
    // set 路径 = 值：改完把读回来的值照 print 的样子打出来
    fn cmd_set(self: *Cli, t: mem.Allocator, arg: []const u8) void {
        const eq = arg.index_of_byte('=') ?? arg.len;
        const target = rest(arg[0..eq], 0);
        if (eq == arg.len or target.len == 0) {
            self.putf("error: set NAME = VALUE");
            return;
        }
        const vars = self.selected_locals(t) catch &.{}; // 停在系统的函数里（刚附加上去）：全局变量照样能改
        const v = self.d.evaluate(t, vars, target) catch {
            self.putf("error: no such variable or field");
            return;
        };
        const now = self.d.assign(t, vars, v, arg[eq + 1 ..]) catch |e| {
            self.putf(fmt.alloc_print(t, $"error: {assign_problem(e)}"));
            return;
        };
        const kind = if (now.is_param) "param" else "local";
        // 优化过的代码里一个变量常有几份（进函数时拷到别的寄存器里），调试信息只说得出其中一份：改了，程序不一定用
        const note = if (now.reg != null) "  (in a register: optimized code may go on using another copy)" else "";
        self.putf(fmt.alloc_print(t, $"{kind} {target}: {now.type_name} = {now.text}{note}"));
    }

    // 往它的标准输入写一行。它停着时写的先存在管道里，接着跑时读到
    fn cmd_input(self: *Cli, t: mem.Allocator, text: []const u8) void {
        const line = fmt.alloc_print(t, $"{text}\n");
        self.d.send_input(line) catch |e| {
            self.putf(if (e == error.not_supported) no_input else "error: can't write to the program's standard input");
            return;
        };
        self.putf(fmt.alloc_print(t, $"sent {line.len} bytes"));
    }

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
            self.putf(fmt.alloc_print(t, $"watchpoint {id} on {arg} ({len} bytes)"));
        } else |_| {
            self.putf("error: can't set the watchpoint (4 at most, aligned)");
        }
    }
};

const no_input = "error: the program's standard input isn't connected to the debugger (it reads the terminal itself, or it was closed with 'eof')";

fn last_part(path: []const u8) []const u8 {
    var from: usize = 0;
    for ch, i in path, [0..) { if (ch == '/' or ch == '\\') from = i + 1; }
    return path[from..];
}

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

// ---------------------------------------------------------------- 测试：脚本化的会话，被调试的目标是 debugger/index.bsl 里的测试（名字片段 debuggee target）
// 所以要跑整个包（basalt test std/diag/debugger）：只给这个文件时 index.bsl 的测试不在程序里，断点落不上

import std.core.testing;
import std.io;
import std.sys.posix;
import ..debugger.{launch, launch_captured, launch_with};

fn contains(text: []const u8, want: []const u8) bool {
    return text.contains(want);
}

test "调试器命令行：下断点、运行、局部变量、调用栈、按行单步、条件、退出（Windows、Linux）" {
    if (posix.darwin) return; // macOS 的调试接口还没做
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const me = (try io.process.exe_path(a)).!;
    var d = try launch(a, me, "debuggee target");
    defer d.deinit();
    var cli = Cli.init(a, &d);
    defer cli.deinit();
    try #expect(contains((cli.execute("help")).text, "break FUNC"));
    try #expect(contains((cli.execute("delete 42")).text, "error:"));
    try #expect(contains((cli.execute("ignore 1 abc")).text, "error:"));
    // 错的命令不结束会话
    try #expect(contains((cli.execute("nonsense")).text, "unknown command"));
    try #expect(contains((cli.execute("break no_such_function_here")).text, "not found"));
    // 在 debuggee_two 的函数体开头下断点，加条件，运行：停在那里
    try #expect(contains((cli.execute("b debuggee_two")).text, "breakpoint 1 at 0x"));
    try #expect(contains((cli.execute("cond 1 x >= 2")).text, "ok"));
    const stop = (cli.execute("continue")).text;
    try #expect(contains(stop, "breakpoint 1, "));
    try #expect(contains(stop, "debuggee_two"));
    try #expect(contains(stop, "debugger/index.bsl:") or contains(stop, "debugger\\index.bsl:")); // 路径照编译时给的写，Windows 上可能是反斜杠
    // 形参、调用栈、线程
    try #expect(contains((cli.execute("locals")).text, "param x: u32 = 2"));
    try #expect(contains((cli.execute("p x")).text, "param x: u32 = 2"));
    try #expect(contains((cli.execute("complete 1 + ")).text, "1 + x: u32"));
    try #expect(contains((cli.execute("jump nope")).text, "error: jump LINE"));
    try #expect(contains((cli.execute("breaks")).text, "hits 1"));
    try #expect(contains((cli.execute("p (x + 2) * 3")).text, "i64 = 12"));
    try #expect(contains((cli.execute("p x % 2 == 0")).text, "bool = true"));
    try #expect(contains((cli.execute("p x / 0")).text, "error:"));
    // 改值：算式、装不下、写错。优化过的构建里 x 在寄存器里：改不了，要说得出为什么
    try #expect(contains((cli.execute("set x")).text, "error: set NAME = VALUE"));
    try #expect(contains((cli.execute("set nope = 1")).text, "error: no such variable"));
    const changed = (cli.execute("set x = x * 10 + 1")).text;
    if (contains(changed, "error:")) {
        try #expect(contains(changed, "can't change it here")); // 优化掉了
    } else {
        try #expect(contains(changed, "param x: u32 = 21"));
        try #expect(contains((cli.execute("p x")).text, "param x: u32 = 21"));
        try #expect(contains((cli.execute("set x = -1")).text, "error: the value doesn't fit"));
        try #expect(contains((cli.execute("set x = 2")).text, "param x: u32 = 2"));
    }
    const bt = (cli.execute("bt")).text;
    try #expect(contains(bt, "#0 "));
    try #expect(contains(bt, "debuggee_two"));
    const threads = (cli.execute("threads")).text; // 停在哪一行也说
    try #expect(contains(threads, "* ") and contains(threads, "debuggee_two") and contains(threads, ".bsl:"));
    try #expect(contains((cli.execute("reg rip")).text, "rip    = 0x")
        and contains((cli.execute("reg rip")).text, "debuggee_two"));
    try #expect(contains((cli.execute("reg")).text, "rsp    = 0x")
        and contains((cli.execute("reg nope")).text, "error: no register"));
    // 内存、反汇编（反汇编器由编译器接，这里没有）
    const top = (cli.execute("x rsp 32")).text;
    try #expect(top.count("\n") == 2 and contains(top, "  |") and contains((cli.execute("x")).text, "error: x WHERE"));
    try #expect(contains((cli.execute("disas")).text, "no disassembler")
        and contains((cli.execute("b *0x1")).text, "error:"));
    // 按行单步：还在这个函数里
    const nx = (cli.execute("next")).text;
    try #expect(contains(nx, "debugger/index.bsl:") or contains(nx, "debugger\\index.bsl:"));
    // 跑到结束
    _ = cli.execute("delete 1");
    const end = (cli.execute("c")).text;
    try #expect(contains(end, "exited with code 0"));
    try #expect((cli.execute("quit")).quit);
}

test "调试器命令行：input 往程序的标准输入写一行、eof 关掉；没接着的说清楚（Windows、Linux）" {
    if (posix.darwin) return; // macOS 的调试接口还没接标准输入
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const me = (try io.process.exe_path(a)).!;
    var d = try launch_captured(a, me, &.{"读输入的目标 fed marker fixture"});
    defer d.deinit();
    var cli = Cli.init(a, &d);
    defer cli.deinit();
    try #expect(contains((cli.execute("help")).text, "input TEXT"));
    try #expect(contains((cli.execute("b fed")).text, "breakpoint 1 at 0x"));
    try #expect(contains((cli.execute("input ab")).text, "sent 3 bytes")); // 还停在入口：先存着
    try #expect(contains((cli.execute("eof")).text, "closed"));
    try #expect(contains((cli.execute("input x")).text, "isn't connected")
        and contains((cli.execute("eof")).text, "error:"));
    try #expect(contains((cli.execute("continue")).text, "fed"));
    try #expect(contains((cli.execute("print total")).text, "205")); // 'a' + 'b' + 换行
    // 终端里直接调试的：程序自己读终端
    var plain = try launch(a, me, "debuggee target");
    defer plain.deinit();
    var direct = Cli.init(a, &plain);
    defer direct.deinit();
    try #expect(contains((direct.execute("input x")).text, "isn't connected"));
}

// 下面那条测试起的目标：停在 placed 里看它在哪个文件夹、环境变量有几个字
@inline(.never)
test fn placed(here: u32, mark: u32) u32 {
    return #black_box(here) + #black_box(mark);
}

test "看自己在哪的目标 placed marker fixture" {
    const a = testing.allocator();
    const dir = try io.process.cwd(a);
    defer mem.free(a, dir);
    const said = (try io.process.env_var(a, "BASALT_PLACED")) ?? "";
    defer if (said.len != 0) mem.free(a, said);
    _ = placed(dir.ends_with("placed-dir") as u32, said.len as u32);
}

test "起的时候给工作文件夹、环境变量；没给的跟着这个进程（Windows、Linux）" {
    if (posix.darwin) return; // macOS 的调试接口还没做
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const me = (try io.process.exe_path(a)).!;
    var tmp = try io.TempDir.create(a, "basalt-debug-placed");
    defer tmp.deinit();
    const dir = tmp.file(a, "placed-dir");
    try io.blocking().make_path(dir);
    var d = try launch_with(a, me, .{
        .args = &.{"看自己在哪的目标 placed marker fixture"}, .cwd = dir,
        .env = &.{.{ .name = "BASALT_PLACED", .value = "abc" }}
    });
    defer d.deinit();
    var cli = Cli.init(a, &d);
    defer cli.deinit();
    try #expect(contains((cli.execute("b placed")).text, "breakpoint 1 at 0x"));
    try #expect(contains((cli.execute("continue")).text, "placed"));
    try #expect(contains((cli.execute("print here")).text, "1") and contains((cli.execute("print mark")).text, "3"));
    if (launch_with(a, me, .{ .cwd = tmp.file(a, "nowhere") })) |_| return error.launched else |_| {}
}
