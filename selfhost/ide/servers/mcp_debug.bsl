//*
给代理的调试工具（MCP 的 debug_start / debug_step / debug_eval / debug_view / debug_breakpoints / debug_stop，参数和显示照 nat 的那一套）：
套在 std.diag 的调试器命令行（Cli）外面，basalt 自己的调试器，不要 LLDB。
调试器要求起进程和等事件的是同一个线程（Windows 的 WaitForDebugEvent、Linux 的 ptrace），MCP 的调用却是并发进来的：
会话放在一个专用线程里，工具调用把一份命令投过去、等它做完拿回文字；调用排队，一次一份。
被调试程序的标准输出、标准错误经管道由另一个线程读进缓冲，每次显示时附上新的那一段。
program 给 .bsl 时先编出调试档（basalt build -o basalt-out/debug/名字），给可执行文件时直接起。一次一个会话，再 start 先结束旧的。
*//

import builtin;
import std.io;
import std.io.process;
import std.core.mem;
import std.core.fmt;
import std.core.json;
import std.core.time;
import std.core.collections.{List, RawList};
import std.thread;
import std.thread.sync;
import std.diag.debugger;
import std.diag.debugger_cli.{Cli};
import basalt.driver.debug as debug_command;

pub const Reply = struct { text: []const u8, failed: bool = false };

// 一份要在会话线程里做的事：几条命令行，做完按 view 的要求附上停的地方、源码、局部变量和新的输出
const Job = struct {
    start: ?Launch = null, // 先起程序（结束旧的会话）
    lines: []const []const u8 = &.{},
    repeat_until_exit: bool = false, // 单步的 count：一条命令做几次，程序退出就停
    view: View = .{},
    stop: bool = false, // 最后结束会话
};

// stdin：一开始就写给程序标准输入的；keep_stdin 是假时写完就关（程序读到结尾，没给 stdin 时一读就是结尾），
// 真时留着给后面的 input / eof 命令用
const Launch = struct {
    exe: []const u8,
    pid: u32 = 0,
    args: []const []const u8,
    stdin: []const u8 = "",
    keep_stdin: bool = false
};

const stdin_limit: usize = 60000; // 管道的缓冲是 64 KB：程序还没跑时写得比它多会卡住

const View = struct {
    location: bool = true,
    frames: bool = true,
    source: bool = true,
    locals: bool = true,
    output: bool = true,
    threads: bool = false
};

pub const Debug = struct {
    a: mem.Allocator,
    exe: []const u8, // 编 .bsl 用的（这个程序自己）
    cwd: []const u8,
    calls: sync.Mutex = .{}, // 工具调用排队
    go: sync.Event = .{ .auto_reset = true },
    done: sync.Event = .{ .auto_reset = true },
    job: Job = .{},
    reply: RawList(u8) = .{}, // 会话线程写、调用方读（中间隔着 go / done）
    worker: ?thread.Thread(void) = null,
    // 下面只在会话线程里碰
    d: ?debugger.Debugger = null,
    cli: ?Cli = null,
    reader: ?thread.Thread(void) = null,
    out_lock: sync.Mutex = .{},
    out: RawList(u8) = .{}, // 程序的输出：读线程追加、显示时取走
    drained: bool = false, // 读线程读到了管道的结尾（程序结束、写的一端都关了）；在 out_lock 下读写
    exited: ?u32 = null,
    last_build: []const u8 = "", // 编 .bsl 失败时的输出

    pub fn init(a: mem.Allocator, exe: []const u8, cwd: []const u8) Debug {
        return .{ .a, .exe, .cwd };
    }

    // 结束会话（程序一起结束）、停掉会话线程
    pub fn deinit(self: *Debug) void {
        if (self.worker) |*w| {
            _ = self.submit(.{
                .stop = true,
                .view = .{ .location = false, .frames = false, .source = false, .locals = false, .output = false }
            });
            self.job = .{ .lines = &.{"@quit"} };
            self.go.set();
            w.join();
        }
        self.reply.deinit(self.a);
        self.out.deinit(self.a);
    }

    // 一次工具调用：name 是 debug_ 开头的工具名，raw 是 JSON 的实参；结果文字从 a 分配
    pub fn call(self: *Debug, a: mem.Allocator, name: []const u8, raw: []const u8) Reply {
        var job = Job{};
        var lines = List([]const u8).init(a);
        defer lines.deinit(); // submit 等会话线程做完才回来
        if (name == "debug_start") {
            const args = parse(StartArgs, a, raw) ?? return .{
                .text = "invalid arguments for debug_start: give 'program' (a .bsl file or an executable), or the 'pid' of a running process",
                .failed = true
            };
            if (args.pid == null and args.program == null)
                return .{
                    .text = "debug_start: give 'program' (a .bsl file or an executable), or the 'pid' of a running process",
                    .failed = true
                };
            const exe = if (args.pid != null) "" else self.program(a, args.program.!)
                catch |e| return .{ .text = build_failure(a, e, self.last_build), .failed = true };
            const stdin = args.stdin ?? "";
            if (stdin.len > stdin_limit)
                return .{
                    .text = fmt.alloc_print(
                        a,
                        $"debug_start: 'stdin' is {stdin.len} bytes, more than fits before the program runs ({stdin_limit}); give the start of it here with stdin_open=true and the rest with debug_eval commands ['input LINE', …, 'eof'] once it has read some"
                    ),
                    .failed = true
                };
            job.start = .{
                .exe = exe,
                .pid = args.pid ?? 0,
                .args = args.args ?? &.{},
                .stdin,
                .keep_stdin = args.stdin_open
            };
            for b in args.breakpoints ?? &.{} { lines.push(fmt.alloc_print(a, $"@break {b}")); }
            if (!args.stop_on_entry) lines.push("continue");
        } else if (name == "debug_step") {
            const args = parse(StepArgs, a, raw) ?? return .{
                .text = "invalid arguments for debug_step",
                .failed = true
            };
            if (args.jump) |there| { // 把下一条要执行的语句挪到那里（不跑）
                lines.push(fmt.alloc_print(a, $"jump {there}"));
            } else if (args.until) |there| { // 跑到那里（临时的断点，停下就撤）
                lines.push(fmt.alloc_print(a, $"until {there}"));
            } else {
                const cmd = step_command(args.action ?? "next")
                    ?? return .{
                        .text = "debug_step: action is continue, next, into, finish or step (one instruction)",
                        .failed = true
                    };
                for _ in [0..#max(args.count ?? 1, 1)) { lines.push(cmd); }
            }
            job.repeat_until_exit = true;
        } else if (name == "debug_eval") {
            const args = parse(EvalArgs, a, raw) ?? return .{
                .text = "invalid arguments for debug_eval",
                .failed = true
            };
            if (args.frame) |f| lines.push(fmt.alloc_print(a, $"frame {f}"));
            for e in args.expressions ?? &.{} { lines.push(fmt.alloc_print(a, $"print {e}")); }
            for c in args.commands ?? &.{} { lines.push(c); }
            job.view = .{ .location = false, .frames = false, .source = false, .locals = false };
        } else if (name == "debug_view") {
            const args = parse(ViewArgs, a, raw) ?? return .{
                .text = "invalid arguments for debug_view",
                .failed = true
            };
            job.view = .{ .locals = args.variables ?? true, .threads = args.threads ?? false };
        } else if (name == "debug_breakpoints") {
            const args = parse(BreakArgs, a, raw) ?? return .{
                .text = "invalid arguments for debug_breakpoints",
                .failed = true
            };
            if (args.clear ?? false) lines.push("@clear");
            for r in args.remove ?? &.{} { lines.push(fmt.alloc_print(a, $"delete {r}")); }
            for b in args.add ?? &.{} { lines.push(fmt.alloc_print(a, $"@break {b}")); }
            lines.push("breaks");
            job.view = .{ .location = false, .frames = false, .source = false, .locals = false, .output = false };
        } else if (name == "debug_stop") {
            job.stop = true;
            job.view = .{ .location = false, .frames = false, .source = false, .locals = false };
        } else {
            return .{ .text = fmt.alloc_print(a, $"unknown tool '{name}'"), .failed = true };
        }
        job.lines = lines.items;
        return self.submit(job);
    }

    // 投给会话线程、等它做完（没起时先起）
    fn submit(self: *Debug, job: Job) Reply {
        var g = self.calls.lock();
        defer g.deinit();
        if (self.worker == null) {
            self.worker = thread.spawn(self.a, .{ .name = "mcp debug session" }, Debug.serve, .{self})
                catch return .{ .text = "error: can't start the debug session thread", .failed = true };
        }
        self.job = job;
        self.reply.clear();
        self.go.set();
        self.done.wait();
        const text = self.reply.items;
        return .{ .text = text, .failed = text.starts_with("error:") };
    }

    // ------------------------------------------------------------ 会话线程

    fn serve(self: *Debug) void {
        while (true) {
            self.go.wait();
            const job = self.job;
            if (job.lines.len == 1 and job.lines[0] == "@quit") {
                self.end();
                return;
            }
            self.run(job);
            self.done.set();
        }
    }

    fn run(self: *Debug, job: Job) void {
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        const t = arena.allocator();
        if (job.start) |s| {
            self.end();
            self.out.clear();
            self.exited = null;
            const opened = if (s.pid != 0) debugger.attach(self.a, s.pid)
                else debugger.launch_captured(self.a, s.exe, s.args);
            var d = opened catch |e| {
                self.say(if (s.pid != 0) fmt.alloc_print(
                    t, $"error: can't attach to {s.pid}: {debugger.attach_problem(e)}"
                )
                    else fmt.alloc_print(t, $"error: can't start {s.exe}: {#error_name(e)}"));
                return;
            };
            if (d.output) |file| {
                self.drained = false;
                self.reader = thread.spawn(self.a, .{ .name = "mcp debug output" }, Debug.drain, .{
                    self, file
                }) catch null;
                if (self.reader != null) d.output = null; // 读端交给读线程
            }
            if (s.stdin.len != 0) d.send_input(s.stdin) catch {};
            if (!s.keep_stdin) d.end_input();
            self.d = d;
            self.cli = Cli.init(self.a, &self.d.!);
            self.say(if (s.pid != 0) fmt.alloc_print(t, $"attached to {s.pid} (debug_stop leaves it running)")
                else fmt.alloc_print(t, $"started {s.exe}"));
        }
        if (self.cli == null) {
            self.say(if (job.stop) "no debug session" else "error: no debug session (start one with debug_start)");
            return;
        }
        const cli = &self.cli.!;
        var asked: usize = 0; // 要下几个断点、下成了几个
        var made: usize = 0;
        for line in job.lines {
            if (self.exited != null and job.repeat_until_exit) break;
            if (line.starts_with("@break ")) {
                asked += 1;
                if (self.add_break(t, cli, line["@break ".len..])) made += 1;
                continue;
            }
            if (line == "continue" and job.start != null and asked != 0 and made == 0) { // 一个都没下成：跑起来只会一路跑完
                self.say("not run: none of the breakpoints could be set; add one with debug_breakpoints, then debug_step 'continue'");
                continue;
            }
            if (line == "@clear") {
                var ids = List(u32).init(t);
                defer ids.deinit();
                for b in self.d.!.points.items { ids.push(b.id); }
                for id in ids.items { self.d.!.clear_break(id); }
                continue;
            }
            const r = debug_command.execute(cli, line);
            self.say(r.text.trim_end());
            if (cli.exit_code) |code| self.exited = code;
        }
        self.show(t, job.view);
        if (job.stop) {
            self.end();
            self.say("session ended");
        }
    }

    // FILE:LINE、函数名；后面可以跟 " if 条件"（cond 的写法：x >= 2）
    // 一条断点的写法：位置 [if 条件] [log 消息]——消息是日志断点的那句话（到了不停、打一句接着跑，{式子} 换成值）
    fn add_break(self: *Debug, t: mem.Allocator, cli: *Cli, spec: []const u8) bool {
        const says = spec.index_of(" log ");
        const front = if (says) |c| spec[0..c] else spec;
        const cut = front.index_of(" if ");
        const where = if (cut) |c| front[0..c].trim() else front.trim();
        const r = cli.execute(fmt.alloc_print(t, $"break {where}"));
        const text = mem.dupe(t, u8, r.text.trim_end());
        self.say(text);
        if (!text.starts_with("breakpoint ")) return false;
        var end: usize = "breakpoint ".len;
        while (end < text.len and text[end] >= '0' and text[end] <= '9') end += 1;
        const id = text["breakpoint ".len..end];
        if (cut) |c| {
            const cond = front[c + 4 ..].trim();
            self.say(cli.execute(fmt.alloc_print(t, $"cond {id} {cond}")).text.trim_end());
        }
        if (says) |c| {
            const message = spec[c + 5 ..].trim();
            self.say(cli.execute(fmt.alloc_print(t, $"log {id} {message}")).text.trim_end());
        }
        return true;
    }

    // 停的地方、调用栈、源码、局部变量、新的输出
    fn show(self: *Debug, t: mem.Allocator, v: View) void {
        const running = self.exited == null and self.d != null;
        if (running) {
            const cli = &self.cli.!;
            if (v.threads) {
                self.section(t, cli, "threads");
                if (!debug_command.execute(cli, "coroutines").text.starts_with("no coroutines"))
                    self.section(t, cli, "coroutines"); // 用着协程的程序：每个停在哪
            }
            if (v.frames) self.section(t, cli, "bt");
            if (v.source) self.section(t, cli, "list");
            if (v.locals) self.section(t, cli, "locals");
        }
        if (v.output) {
            if (self.exited != null) self.wait_drained(); // 程序结束了：等读线程把管道里剩下的读完（不然最后的输出可能还没到，CI 上碰到过）
            var g = self.out_lock.lock();
            defer g.deinit();
            if (self.out.items.len != 0) {
                self.say("--- program output ---");
                self.say(self.out.items.trim_end());
                self.out.clear();
            }
        }
        if (self.exited) |code|
            self.say(fmt.alloc_print(t, $"(the program exited with code {code}; start it again with debug_start)"));
    }

    fn section(self: *Debug, t: mem.Allocator, cli: *Cli, cmd: []const u8) void {
        const r = debug_command.execute(cli, cmd);
        const text = r.text.trim_end();
        if (text.len == 0) return;
        self.say(fmt.alloc_print(t, $"--- {cmd} ---"));
        self.say(text);
    }

    fn say(self: *Debug, s: []const u8) void {
        if (s.len == 0) return;
        self.reply.append_slice(self.a, s);
        self.reply.push(self.a, '\n');
    }

    // 结束会话：程序结束、读线程等到管道关上
    fn end(self: *Debug) void {
        if (self.cli) |*c| c.deinit();
        self.cli = null;
        if (self.d) |*d| d.deinit();
        self.d = null;
        if (self.reader) |*r| r.join();
        self.reader = null;
    }

    // 等读线程读到管道的结尾，最多 2 秒（写的一端万一还开着也不会卡住）
    fn wait_drained(self: *Debug) void {
        if (self.reader == null) return;
        for _ in [0..200) {
            if (self.is_drained()) return;
            thread.sleep(time.Duration.from_ms(10));
        }
    }

    fn is_drained(self: *Debug) bool {
        var g = self.out_lock.lock();
        defer g.deinit();
        return self.drained;
    }

    fn drain(self: *Debug, file: io.File) void {
        var buf: [8192]u8 = undefined;
        while (true) {
            const n = file.read(io.blocking(), &buf) catch 0;
            if (n == 0) break;
            var g = self.out_lock.lock();
            defer g.deinit();
            if (self.out.items.len < 64 * 1024) self.out.append_slice(self.a, buf[0..n]); // 只留前 64 KiB：结果进模型的上下文
        }
        file.close(io.blocking());
        var g = self.out_lock.lock();
        defer g.deinit();
        self.drained = true;
    }

    // ------------------------------------------------------------ 编 .bsl

    // .bsl：编出调试档的可执行文件；别的当可执行文件
    fn program(self: *Debug, a: mem.Allocator, path: []const u8) ![]const u8 {
        if (!path.ends_with(".bsl")) return path;
        const stem = io.path.stem(path);
        const exe = fmt.alloc_print(
            a, $"{self.cwd}/basalt-out/debug/{stem}{if (builtin.os == .windows) ".exe" else ""}"
        ); // 绝对的：起程序时不看当前目录
        var r = try process.run(
            io.blocking(),
            a,
            .{ .argv = &.{ self.exe, "build", path, "-o", exe }, .stdin = .ignore },
            .{ .timeout = time.Duration.from_ms(120000) }
        );
        defer r.deinit(a);
        if (r.code != 0 or r.timed_out) {
            self.last_build = fmt.alloc_print(a, $"{r.stdout}{r.stderr}");
            return error.build_failed;
        }
        return exe;
    }
};

fn build_failure(a: mem.Allocator, e: anyerror, log: []const u8) []const u8 {
    return fmt.alloc_print(a, $"error: can't build the program ({#error_name(e)})\n{log}");
}

fn step_command(action: []const u8) ?[]const u8 {
    if (action == "continue") return "continue";
    if (action == "next") return "next";
    if (action == "into" or action == "step_in") return "step";
    if (action == "finish" or action == "step_out") return "finish";
    if (action == "step") return "stepi"; // 说明里写着：一条指令
    return null;
}

fn parse(T: type, a: mem.Allocator, raw: []const u8) ?T {
    return json.parse(T, a, raw, .{}) catch null;
}

const StartArgs = struct {
    program: ?[]const u8 = null,
    pid: ?u32 = null, // 附加到正在跑的进程，不起程序
    args: ?[]const []const u8 = null,
    breakpoints: ?[]const []const u8 = null,
    stop_on_entry: bool = false,
    stdin: ?[]const u8 = null,
    stdin_open: bool = false
};
const StepArgs = struct {
    action: ?[]const u8 = null,
    count: ?u32 = null,
    until: ?[]const u8 = null,
    jump: ?[]const u8 = null
};
const EvalArgs = struct {
    expressions: ?[]const []const u8 = null,
    commands: ?[]const []const u8 = null,
    frame: ?u32 = null
};
const ViewArgs = struct { variables: ?bool = null, threads: ?bool = null };
const BreakArgs = struct { add: ?[]const []const u8 = null, remove: ?[]const []const u8 = null, clear: ?bool = null };

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.sys.posix;

test "MCP 的调试工具：编 .bsl、条件断点停下看形参和局部变量、单步、求值、结束（Windows、Linux）" {
    if (posix.darwin) return; // macOS 的调试接口还没做
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    // 编 .bsl 要独立的编译器：直接跑 build --test 的产物时没有 BASALT_LIB，跳过
    const lib = (try process.env_var(al, "BASALT_LIB")) ?? return;
    if (lib.len == 0) return;
    const compiler = io.path.sibling(al, lib, fmt.alloc_print(al, $"basalt{io.path.exe_suffix}"));
    var tmp = try io.TempDir.create(a, "basalt-mcp-debug");
    defer tmp.deinit();
    const file = fmt.alloc_print(al, $"{tmp.path}/main.bsl");
    try io.write_file(io.blocking(), file,
        \\import std.io;
        \\
        \\fn step(i: u32) u32 {
        \\    const doubled = i * 2;
        \\    return doubled + 1;
        \\}
        \\
        \\pub fn main() void {
        \\    var total: u32 = 0;
        \\    for i in [0..3) { total += step(i as u32); }
        \\    io.println($"total {total}");
        \\}
        \\
    );
    var d = Debug.init(a, compiler, tmp.path);
    defer d.deinit();
    // 一个断点都没下成：说为什么，不跑（跑了只会一路跑完）；文件:函数名认得
    const missed = d.call(
        al, "debug_start", fmt.alloc_print(al, $"{{\"program\":\"{file}\",\"breakpoints\":[\"main.bsl:stop\"]}}")
    );
    try #expect(missed.text.contains("no function named 'stop' in main.bsl")
        and missed.text.contains("not run: none of the breakpoints"));
    const named = d.call(
        al, "debug_start", fmt.alloc_print(al, $"{{\"program\":\"{file}\",\"breakpoints\":[\"main.bsl:step\"]}}")
    );
    try #expect(named.text.contains("breakpoint 1, main.step"));
    const started = d.call(
        al, "debug_start",
        fmt.alloc_print(
            al,
            $"{{\"program\":\"{file}\",\"breakpoints\":[\"main.bsl:5 if i >= 2\",\"main.bsl:4 log step {{i}}, {{nope}}\"]}}"
        )
    );
    try #expect(!started.failed and started.text.contains("breakpoint 1, ") and started.text.contains("main.step"));
    try #expect(started.text.contains("i: u32 = 2") and started.text.contains("doubled: u32 = 4"));
    // 第 4 行的日志断点：三转各打了一句（{式子} 换成值，算不出来的原样），都没停
    try #expect(started.text.contains("step 0, {nope}") and started.text.contains("step 1, {nope}")
        and started.text.contains("step 2, {nope}"));
    const evaluated = d.call(al, "debug_eval", "{\"expressions\":[\"doubled\"]}");
    try #expect(evaluated.text.contains("doubled: u32 = 4"));
    // 式子是一次调用就真的去调程序里的函数（std/diag/debugger/call.bsl）；调完还停在原处
    const called = d.call(al, "debug_eval", "{\"expressions\":[\"step(i + 5)\",\"doubled\"]}");
    try #expect(called.text.contains("step(i + 5): u32 = 15") and called.text.contains("doubled: u32 = 4"));
    // until 要去的那一行正好是个日志断点：照样停在那里（这一次不打那句话）
    const logged = d.call(al, "debug_breakpoints", "{\"add\":[\"main.bsl:11 log done: total = {total}\"]}");
    try #expect(!logged.failed and logged.text.contains("ok"));
    // until：跑到那一行停下（临时的断点，用完就撤：后面 continue 不再停在那）
    const there = d.call(al, "debug_step", "{\"until\":\"main.bsl:11\"}");
    try #expect(!there.failed and there.text.contains("main.main") and there.text.contains("total: u32 = 9"));
    // jump：下一条语句挪回这一行（不跑）；别的函数里的行不行
    const back = d.call(al, "debug_step", "{\"jump\":\"main.bsl:11\"}");
    try #expect(!back.failed and back.text.contains("next: main.bsl:11 (main.main)"));
    try #expect(d.call(al, "debug_step", "{\"jump\":\"4\"}").text.contains("another function"));
    const finished = d.call(al, "debug_step", "{\"action\":\"continue\"}");
    try #expect(finished.text.contains("exited with code 0") and finished.text.contains("total 9"));
    const after = d.call(al, "debug_step", "{}");
    try #expect(after.failed and after.text.contains("no debug session") or after.text.contains("exited"));
    const stopped = d.call(al, "debug_stop", "{}");
    try #expect(stopped.text.contains("session ended"));
}

test "MCP 的调试工具：stdin 给程序的标准输入；stdin_open 留着，input / eof 命令接着写、关掉（Windows、Linux）" {
    if (posix.darwin) return; // macOS 的调试接口还没接标准输入
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const lib = (try process.env_var(al, "BASALT_LIB")) ?? return;
    if (lib.len == 0) return;
    const compiler = io.path.sibling(al, lib, fmt.alloc_print(al, $"basalt{io.path.exe_suffix}"));
    var tmp = try io.TempDir.create(a, "basalt-mcp-stdin");
    defer tmp.deinit();
    const file = fmt.alloc_print(al, $"{tmp.path}/main.bsl");
    try io.write_file(io.blocking(), file,
        \\import std.io;
        \\
        \\pub fn main() !void {
        \\    var buf: [256]u8 = undefined;
        \\    var lines = io.BufferedReader.init(io.stdin(), &buf);
        \\    var line_buf: [256]u8 = undefined;
        \\    var count: u32 = 0;
        \\    while (try lines.read_line(&line_buf)) |line| {
        \\        count += 1;
        \\        io.println($"{count}: {line}");
        \\    }
        \\    io.println($"{count} lines");
        \\}
        \\
    );
    var d = Debug.init(a, compiler, tmp.path);
    defer d.deinit();
    // 给了 stdin：写完就关，程序读完自己结束
    const whole = d.call(
        al, "debug_start", fmt.alloc_print(al, $"{{\"program\":\"{file}\",\"stdin\":\"alpha\\nbeta\\n\"}}")
    );
    try #expect(!whole.failed and whole.text.contains("1: alpha") and whole.text.contains("2: beta"));
    try #expect(whole.text.contains("2 lines") and whole.text.contains("exited with code 0"));
    // 没给：一读就是结尾（不会停在那等）
    const none = d.call(al, "debug_start", fmt.alloc_print(al, $"{{\"program\":\"{file}\"}}"));
    try #expect(none.text.contains("0 lines") and none.text.contains("exited with code 0"));
    // stdin_open：停在断点上接着写，eof 关掉
    const open = d.call(
        al, "debug_start",
        fmt.alloc_print(
            al, $"{{\"program\":\"{file}\",\"stdin\":\"one\\n\",\"stdin_open\":true,\"breakpoints\":[\"main.bsl:9\"]}}"
        )
    );
    try #expect(!open.failed and open.text.contains("breakpoint 1, "));
    const fed = d.call(al, "debug_eval", "{\"commands\":[\"input two\",\"eof\",\"delete 1\"]}");
    try #expect(fed.text.contains("sent 4 bytes") and fed.text.contains("closed the program's standard input"));
    const rest = d.call(al, "debug_step", "{\"action\":\"continue\"}");
    try #expect(rest.text.contains("2: two")
        and rest.text.contains("2 lines")
        and rest.text.contains("exited with code 0"));
    const big = d.call(
        al, "debug_start", fmt.alloc_print(al, $"{{\"program\":\"{file}\",\"stdin\":\"{"x".repeat(al, 60001)}\"}}")
    );
    try #expect(big.failed and big.text.contains("more than fits"));
}
