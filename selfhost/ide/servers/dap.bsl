// 调试适配器协议。和 LSP 共用分帧，DAP 的请求、响应和事件有自己的信封。
// 一个进程服务一次 launch；所有操作系统调试事件都由启动调试目标的线程应答。
// 看机器那一层的（寄存器、内存、反汇编、指令断点）在 std/diag/debugger/machine.bsl，这里只换成协议的样子；反汇编用 LLVM 的，头一次问才载。
import std.core.fmt;
import std.core.json;
import std.core.mem;
import std.core.base64;
import std.core.text;
import std.core.collections.{RawList};
import std.diag.debugger;
import std.diag.debugger.machine;
import std.io;
import std.io.process;
import std.jsonrpc.framing;
import std.thread;
import std.thread.sync;
import basalt.driver.debug as debug_command;
import ..structure.{calls_at};

const Request = struct { seq: u32, type_: []const u8, command: []const u8, arguments: ?json.Raw = null };
// presentation_hint：deemphasize 的不是人要看的源码（panic 以后运行时里的几层）——VS Code 停下时选中第一层不是这样的
const Source = struct { path: []const u8, name: []const u8 = "", presentation_hint: ?[]const u8 = null };
const Spec = struct {
    line: u32 = 0,
    name: []const u8 = "",
    condition: ?[]const u8 = null,
    hit_condition: ?[]const u8 = null,
    log_message: ?[]const u8 = null, // 日志断点：到了不停，把这句话（{式子} 换成值）写到调试控制台接着跑
    data_id: []const u8 = "", // setDataBreakpoints：dataBreakpointInfo 给的那个
    access_type: ?[]const u8 = null, // write（默认）、read、readWrite
    instruction_reference: []const u8 = "", // setInstructionBreakpoints：哪条指令，再加 offset 个字节
    offset: i64 = 0
};
const Arguments = struct {
    program: []const u8 = "",
    process_id: ?json.Value = null, // attach：数，或者写成字的数（VS Code 挑进程给的是字）
    pid: ?json.Value = null, // 同 process_id（LLDB 那边叫这个）
    terminate_debuggee: bool = false, // disconnect：附加上去的也结束掉
    cwd: []const u8 = "",
    args: []const []const u8 = &.{},
    env: ?json.Value = null,
    stop_on_entry: bool = false,
    source: ?Source = null,
    breakpoints: []const Spec = &.{},
    thread_id: u32 = 0,
    frame_id: ?u32 = null,
    start_frame: usize = 0,
    levels: usize = 0,
    variables_reference: u32 = 0,
    start: usize = 0,
    count: usize = 0,
    filter: []const u8 = "",
    expression: []const u8 = "",
    context: ?[]const u8 = null, // evaluate：在哪算的（repl：调试控制台里敲的；watch、hover、clipboard）
    granularity: []const u8 = "",
    name: []const u8 = "",
    value: []const u8 = "",
    text: []const u8 = "", // completions：打了一半的那一行
    line: u32 = 0,
    column: u32 = 0,
    target_id: u32 = 0,
    memory_reference: []const u8 = "", // readMemory、writeMemory、disassemble：0x 地址
    offset: i64 = 0,
    data: []const u8 = "", // writeMemory：base64
    instruction_offset: i64 = 0,
    instruction_count: usize = 0,
    format: ?Format = null,

    // 值写给人看的样子：要十六进制的把里面的整数都换掉
    fn shown(self: *const Arguments, t: mem.Allocator, value: []const u8, type_name: []const u8) []const u8 {
        return if (if (self.format) |f| f.hex else false) debugger.in_base(t, value, type_name, 'x') else value;
    }
};
const Format = struct { hex: bool = false }; // variables、evaluate、setVariable：编辑器里开了“显示为十六进制”

const Picked = struct { target: ?debugger.LocalValue = null, frame: ?SavedFrame = null };
const Break = struct { verified: bool = false, id: ?u32 = null, line: ?u32 = null, message: ?[]const u8 = null };
const Thread = struct { id: u32, name: []const u8 };
const Frame = struct {
    id: u32,
    name: []const u8,
    source: ?Source = null,
    line: u32 = 0,
    column: u32 = 0,
    instruction_pointer_reference: []const u8,
    presentation_hint: ?[]const u8 = null // subtle：调用栈里淡一点（panic 以后运行时里的几层）
};
const Raised = struct { id: []const u8, description: []const u8 };
const Scope = struct {
    name: []const u8,
    variables_reference: u32,
    expensive: bool = false,
    presentation_hint: ?[]const u8 = null
};
const Variable = struct {
    name: []const u8,
    value: []const u8,
    type_: []const u8,
    variables_reference: u32 = 0,
    named_variables: ?u32 = null,
    indexed_variables: ?u32 = null,
    memory_reference: ?[]const u8 = null // 从哪看它的内存
};
// disassemble 的一条
const Code = struct {
    address: []const u8,
    instruction_bytes: ?[]const u8 = null,
    instruction: []const u8,
    symbol: ?[]const u8 = null,
    location: ?Source = null,
    line: ?u32 = null,
    presentation_hint: ?[]const u8 = null // invalid：那里没有指令（读不到、在函数前面）
};
// completions 的一项（label、text、start……），或者 gotoTargets 的一处（id、label、line）
const Target = struct {
    label: []const u8,
    text: ?[]const u8 = null,
    detail: ?[]const u8 = null,
    type_: ?[]const u8 = null,
    start: ?u32 = null,
    length: ?u32 = null,
    id: ?u32 = null,
    line: ?u32 = null
};
const Body = struct {
    supports_configuration_done_request: ?bool = null,
    supports_function_breakpoints: ?bool = null,
    supports_conditional_breakpoints: ?bool = null,
    supports_hit_conditional_breakpoints: ?bool = null,
    supports_log_points: ?bool = null,
    supports_evaluate_for_hovers: ?bool = null,
    supports_terminate_request: ?bool = null,
    supports_set_variable: ?bool = null,
    supports_set_expression: ?bool = null,
    supports_data_breakpoints: ?bool = null,
    supports_exception_info_request: ?bool = null,
    supports_goto_targets_request: ?bool = null,
    supports_completions_request: ?bool = null,
    support_terminate_debuggee: ?bool = null,
    supports_step_in_targets_request: ?bool = null,
    supports_read_memory_request: ?bool = null,
    supports_write_memory_request: ?bool = null,
    supports_disassemble_request: ?bool = null,
    supports_instruction_breakpoints: ?bool = null,
    supports_stepping_granularity: ?bool = null,
    supports_value_formatting_options: ?bool = null,
    address: ?[]const u8 = null,
    unreadable_bytes: ?usize = null,
    data: ?[]const u8 = null,
    bytes_written: ?usize = null,
    instructions: ?[]const Code = null,
    memory_reference: ?[]const u8 = null,
    completion_trigger_characters: ?[]const []const u8 = null,
    targets: ?[]const Target = null,
    exception_id: ?[]const u8 = null,
    break_mode: ?[]const u8 = null,
    data_id: ?[]const u8 = null,
    access_types: ?[]const []const u8 = null,
    value: ?[]const u8 = null,
    breakpoints: ?[]const Break = null,
    threads: ?[]const Thread = null,
    stack_frames: ?[]const Frame = null,
    total_frames: ?usize = null,
    scopes: ?[]const Scope = null,
    variables: ?[]const Variable = null,
    variables_reference: ?u32 = null,
    named_variables: ?u32 = null, indexed_variables: ?u32 = null,
    result: ?[]const u8 = null,
    type_: ?[]const u8 = null,
    category: ?[]const u8 = null,
    output: ?[]const u8 = null,
    thread_id: ?u32 = null,
    reason: ?[]const u8 = null,
    description: ?[]const u8 = null,
    hit_breakpoint_ids: ?[]const u32 = null,
    all_threads_stopped: ?bool = null,
    all_threads_continued: ?bool = null,
    exit_code: ?u32 = null,
};
// 只有 body 的字段转驼峰，外层的 request_seq 按协议保留下划线。
const Payload = struct {
    body: Body,
    pub fn json_write(self: Payload, w: io.Writer, opts: json.Options) !void {
        _ = opts;
        try json.write_with(w, self.body, .{ .case = .camel, .omit_null = true });
    }
};

const Message = struct {
    seq: u32 = 0,
    type_: []const u8,
    request_seq: ?u32 = null,
    command: ?[]const u8 = null,
    success: ?bool = null,
    message: ?[]const u8 = null,
    event: ?[]const u8 = null,
    body: ?Payload = null,
};

// 标准输出上只写完整的协议帧。被调程序的输出可和请求响应同时到，序号和写帧一起上锁。
const Wire = struct {
    lock: sync.Mutex = .{},
    seq: u32 = 0,

    fn send(self: *Wire, message: Message) void {
        var g = self.lock.lock();
        defer g.deinit();
        self.seq += 1;
        var m = message;
        m.seq = self.seq;
        const a = mem.c_allocator();
        var data: RawList(u8) = .{};
        defer data.deinit(a);
        var w = io.ListWriter{ .list = &data, .a };
        json.write_with(w.writer(), m, .{ .omit_null = true }) catch return;
        framing.write(io.stdout(), .content_length, data.items) catch {};
    }

    fn reply(self: *Wire, req: Request, body: Body) void {
        self.send(.{
            .type_ = "response",
            .request_seq = req.seq,
            .command = req.command,
            .success = true,
            .body = .{ .body }
        });
    }

    fn fail(self: *Wire, req: Request, msg: []const u8) void {
        self.send(.{
            .type_ = "response",
            .request_seq = req.seq,
            .command = req.command,
            .success = false,
            .message = msg
        });
    }

    fn event(self: *Wire, name: []const u8, body: Body) void {
        self.send(.{ .type_ = "event", .event = name, .body = .{ .body } });
    }

    fn drain(self: *Wire, file: io.File) void {
        var buf: [8192]u8 = undefined;
        var keep: usize = 0;
        while (true) {
            const n = file.read(io.blocking(), buf[keep..]) catch 0;
            const end = keep + n;
            var i: usize = 0;
            // 末尾可能只有半个 UTF-8 字符，留到下次；不合法的字节不能破坏 JSON。
            while (i < end) {
                const ch = text.decode(buf[i..end]);
                if (!ch.ok and n != 0 and end - i < 4 and buf[i] >= 0xc2 and buf[i] <= 0xf4) break;
                if (!ch.ok) buf[i] = '?';
                i += ch.len;
            }
            if (i != 0) self.event("output", .{ .category = "stdout", .output = buf[0..i] });
            if (n == 0) { file.close(io.blocking()); return; };
            keep = end - i;
            for j in [0..keep) { buf[j] = buf[i + j]; }
        }
    }
};

const SavedFrame = struct { tid: u32, index: usize, state: debugger.StackFrame, physical: usize, site: usize };
// log：日志断点的那句话（归会话，撤断点时放）；空的是普通断点
const Binding = struct { file: []const u8, id: u32, log: []u8 = &.{} };

// 寄存器那一栏的号是栈帧的加上它：在栈帧的号和展开的值的号中间
const registers_of: u32 = 0x20000000;

const first_fiber: u32 = 0x6000_0000; // 协程在线程列表里的编号从这里起：系统的线程号到不了这么大
const most_fibers = 200;

// 最里面一层自己的代码是哪个函数：标准库里等着的那几层不算
fn own_code(frames: []const debugger.SourceFrame) []const u8 {
    for *f in frames {
        const l = f.loc ?? continue;
        if (l.func.len != 0 and l.line != 0 and !l.func.starts_with("std.")) return l.func;
    }
    return "in the standard library";
}

const Session = struct {
    a: mem.Allocator,
    wire: Wire = .{},
    target: ?debugger.Debugger = null,
    reader: ?thread.Thread(void) = null,
    bindings: RawList(Binding) = .{},
    data: RawList(u32) = .{}, // 数据断点（观察点）的编号
    on_code: RawList(u32) = .{}, // 指令断点的编号
    disassembler: ?machine.Disassembler = null,
    calls: RawList([]u8) = .{}, // stepInTargets 给出去的几个函数名（目标的 id 是第几个加一）
    entry: ?u32 = null,
    started: bool = false,
    control: *Control,
    stopped: bool = false,
    frame_base: u32 = 1,
    value_base: u32 = 0x40000000, // 结构体的子字段和栈帧使用不同的编号区间
    values: RawList(debugger.ValueRef) = .{},
    saved_frames: RawList(SavedFrame) = .{},
    fibers: RawList(u64) = .{}, // threads 里列出去的协程（线程的编号从 first_fiber 往后排）
    places: RawList(u64) = .{}, // gotoTargets 给出去的几处（目标的 id 是第几个加一）；继续跑了就作废
    raised: ?debugger.Exception = null, // 这一次是停在异常上的（exceptionInfo 问的就是它）

    fn close(self: *Session) void {
        if (self.target) |*d| d.deinit();
        self.target = null;
        if (self.reader) |*t| t.join();
        self.reader = null;
        for b in self.bindings.items { if (b.log.len != 0) mem.free(self.a, b.log); }
        self.bindings.deinit(self.a);
        self.data.deinit(self.a);
        self.on_code.deinit(self.a);
        self.drop_calls();
        self.calls.deinit(self.a);
        self.saved_frames.deinit(self.a);
        self.fibers.deinit(self.a);
        self.values.deinit(self.a);
        self.places.deinit(self.a);
    }

    fn launch(self: *Session, req: Request, args: Arguments) void {
        const w = &self.wire;
        if (self.target != null or args.program.len == 0) { w.fail(req, "expected one launch with a program"); return; }
        if (args.cwd.len != 0) process.set_cwd(args.cwd) catch { w.fail(req, "invalid working directory"); return; };
        if (args.env) |env| {
            if (env != .object) { w.fail(req, "env must be an object"); return; }
            for pair in env.object {
                if (pair.value != .string and pair.value != .nil) {
                    w.fail(req, "expected a string or null in env");
                    return;
                }
                process.set_env(pair.key, if (pair.value == .string) pair.value.string else null) catch {
                    w.fail(req, "invalid environment");
                    return;
                };
            }
        }
        self.target = debugger.launch_captured(self.a, args.program, args.args) catch |e| {
            w.fail(req, #error_name(e));
            return;
        };
        const d = &self.target.!;
        self.reader = thread.spawn(mem.c_allocator(), .{ .name = "debug output" }, Wire.drain, .{
            w, d.output.!
        }) catch {
            d.deinit();
            self.target = null;
            w.fail(req, "cannot start output reader");
            return;
        };
        d.output = null; // 读端由 drain 接管
        if (args.stop_on_entry) self.entry = d.break_function_body("main") catch null;
        w.reply(req, .{});
        w.event("initialized", .{});
    }

    // 附加到正在跑的进程：断点下好（configurationDone）以后让它接着跑；断开时放手
    fn attach(self: *Session, req: Request, args: Arguments) void {
        const w = &self.wire;
        if (self.target != null) { w.fail(req, "already debugging a program"); return; }
        const given = args.process_id ?? args.pid ?? json.Value.nil;
        const pid: u32 = switch (given) {
            .integer => |n| if (n > 0 and n <= 0xffff_ffff) n as u32 else 0,
            .string => |s| fmt.parse_int(u32, s.trim(), 10) catch 0,
            else => 0
        };
        if (pid == 0) { w.fail(req, "attach needs a 'processId'"); return; }
        self.target = debugger.attach(self.a, pid) catch |e| { w.fail(req, debugger.attach_problem(e)); return; };
        w.reply(req, .{});
        w.event("initialized", .{});
    }

    // 一次请求替换这个文件的全部断点；函数断点用空文件名，其他文件的断点保留。
    fn install(self: *Session, t: mem.Allocator, d: *debugger.Debugger, req: Request, args: Arguments) void {
        const funcs = req.command == "setFunctionBreakpoints";
        if (!funcs and args.source == null) { self.wire.fail(req, "missing source"); return; }
        const file = if (funcs) "" else args.source.!.path;
        if (!funcs and file.len == 0) { self.wire.fail(req, "missing source path"); return; }
        var i: usize = 0;
        while (i < self.bindings.items.len) {
            if (self.bindings.items[i].file != file) {
                i += 1;
                continue;
            }
            const old = self.bindings.swap_remove(i);
            if (old.log.len != 0) mem.free(self.a, old.log);
            d.clear_break(old.id);
        }
        const result = mem.alloc(t, Break, args.breakpoints.len);
        const key = mem.dupe(self.a, u8, file);
        for bp, j in args.breakpoints, [0..) {
            result[j] = .{ .message = "no executable code found" };
            if ((funcs and bp.name.len == 0) or (!funcs and bp.line == 0)) continue;
            // 每个都是自己的一个断点（同一处下两个、和入口的那个落在同一条指令上都行：各有各的条件）
            const id = (if (funcs) d.break_function_body(bp.name) else d.break_line(file, bp.line)) catch continue;
            if (bp.condition) |cond| {
                if (cond.len != 0) d.set_condition(id, cond) catch {
                    result[j].message = "expected a comparison between integer expressions";
                    d.clear_break(id);
                    continue;
                };
            }
            if (bp.hit_condition) |hit| {
                const n = fmt.parse_int(u32, hit, 10) catch 0;
                if (n == 0) {
                    result[j].message = "expected a positive hit count";
                    d.clear_break(id);
                    continue;
                }
                d.set_ignore(id, n - 1);
            }
            const log: []u8 = if (bp.log_message) |m| mem.dupe(self.a, u8, m) else &.{};
            self.bindings.push(self.a, .{ .file = key, .id, .log });
            result[j] = .{ .id, .verified = true };
            if (d.break_location(t, id)) |loc| {
                if (loc.line > 0) result[j].line = loc.line;
            }
        }
        self.wire.reply(req, .{ .breakpoints = result });
    }

    // 同一次暂停里翻页、刷新调用栈都用同一个编号。继续后丢掉快照，旧编号不能指到新变量。
    // 调试控制台里 “> 文本”：往程序的标准输入写一行（> 后面的一个空格不算）；“>eof” 关掉它的标准输入。
    // 程序跑着（多半正等着输入）、停着都能用，所以输入线程和调试线程都会调到（都拿着 control.gate）。
    // 用 > 开头：变量也可能叫 input，而 > 开头的不会是算式
    fn feed(self: *Session, req: Request) bool {
        if (req.command != "evaluate") return false;
        var scratch = mem.Arena.init(mem.c_allocator());
        defer scratch.deinit();
        const raw = req.arguments ?? return false;
        const args = json.parse(Arguments, scratch.allocator(), raw.text, .{ .case = .camel }) catch return false;
        if ((args.context ?? "") != "repl" or !args.expression.starts_with(">")) return false;
        if (self.target == null) return false;
        const d = &self.target.!;
        const w = &self.wire;
        const typed = args.expression[1..];
        if (d.input == null) {
            w.fail(
                req,
                "the program's standard input isn't connected (not supported here yet, or already closed with '>eof')"
            );
        } else if (typed == "eof") {
            d.end_input();
            w.reply(req, .{ .result = "closed the program's standard input", .variables_reference = 0 });
        } else {
            const line = fmt.alloc_print(scratch.allocator(), $"{if (typed.starts_with(" ")) typed[1..] else typed}\n");
            if (d.send_input(line)) |_| {
                w.reply(req, .{
                    .result = fmt.alloc_print(scratch.allocator(), $"sent {line.len} bytes"),
                    .variables_reference = 0
                });
            } else |_| {
                w.fail(req, "can't write to the program's standard input");
            }
        }
        return true;
    }

    fn save_frame(self: *Session, tid: u32, index: usize, frame: debugger.SourceFrame) u32 {
        for f, i in self.saved_frames.items, [0..) {
            if (f.tid == tid and f.index == index) return self.frame_base + #trunc(u32, i);
        }
        const id = self.frame_base + #trunc(u32, self.saved_frames.items.len);
        self.saved_frames.push(self.a, .{
            .tid,
            .index,
            .state = frame.state,
            .physical = frame.physical,
            .site = frame.site()
        });
        return id;
    }

    fn stack_trace(self: *Session, t: mem.Allocator, d: *debugger.Debugger, req: Request, args: Arguments) void {
        const w = &self.wire;
        const saved = d.tid;
        defer d.fiber = null;
        const fiber = args.thread_id -% first_fiber;
        if (args.thread_id >= first_fiber and fiber < self.fibers.items.len) {
            d.tid = d.event_tid; // 读内存照停住的那个线程
            d.select_coroutine(self.fibers.items[fiber]);
        } else d.select_thread(args.thread_id) catch { w.fail(req, "no such thread"); d.tid = saved;
            return; };
        const pcs = d.source_stack(t, 128) catch { w.fail(req, "cannot read this thread"); d.tid = saved;
            return; };
        const start = #min(args.start_frame, pcs.len);
        const count = if (args.levels == 0) pcs.len - start else #min(pcs.len - start, args.levels);
        const frames = mem.alloc(t, Frame, count);
        // panic、断言没过：出事的那层前面是运行时里的几层，标成次要的——编辑器停下时直接开到出事的那一行
        const blame = if (d.fault(t, pcs)) |x| x.frame else 0;
        for *f, i in frames, [start..) {
            const pc = pcs[i].state.pc;
            const addr = fmt.alloc_print(t, $"0x{pc:x}");
            f.* = .{ .id = self.save_frame(d.tid, i, pcs[i]), .name = addr, .instruction_pointer_reference = addr };
            if (pcs[i].loc) |loc| {
                if (loc.func.len > 0) f.name = loc.func;
                if (loc.file.len != 0 and loc.line > 0) {
                    f.source = .{ .path = loc.file, .name = io.path.file_name(loc.file) };
                    f.line = loc.line;
                    f.column = 1;
                    if (i < blame) f.source.presentation_hint = "deemphasize";
                }
            }
            if (i < blame) f.presentation_hint = "subtle";
        }
        w.reply(req, .{ .stack_frames = frames, .total_frames = pcs.len });
    }

    fn inspect(self: *Session, t: mem.Allocator, d: *debugger.Debugger, req: Request, args: Arguments) void {
        const w = &self.wire;
        const id = if (req.command == "variables") args.variables_reference else args.frame_id ?? 0;
        if (req.command == "variables" and id >= registers_of and id < self.value_base) {
            const at = (id - registers_of -| self.frame_base) as usize;
            if (at >= self.saved_frames.items.len) return w.fail(req, "invalid or expired stack frame");
            return self.registers(t, d, req, self.saved_frames.items[at]);
        }
        if (req.command == "variables" and id >= self.value_base) {
            const index = (id - self.value_base) as usize;
            if (index >= self.values.items.len) {
                w.fail(req, "invalid variable reference");
                return;
            }
            const parent = self.values.items[index];
            const fields = page(t, d, parent, args) catch {
                w.fail(req, "cannot read fields");
                return;
            };
            self.variables(t, d, req, &args, fields);
            return;
        }
        var frame: ?SavedFrame = null;
        if (id != 0 or req.command != "evaluate") {
            if (id < self.frame_base or (id - self.frame_base) as usize >= self.saved_frames.items.len) {
                w.fail(req, "invalid or expired stack frame");
                return;
            }
            frame = self.saved_frames.items[(id - self.frame_base) as usize];
        }
        if (req.command == "scopes") {
            w.reply(req, .{ .scopes = &.{
                .{ .name = "Locals", .variables_reference = id, .presentation_hint = "locals" },
                .{
                    .name = "Registers", .variables_reference = id + registers_of, .expensive = true,
                    .presentation_hint = "registers"
                }
            } });
            return;
        }
        const previous = d.tid;
        if (frame) |f| d.tid = f.tid;
        const locals = (if (frame) |f| d.locals_at(t, f.state, f.physical, f.site) else d.locals(t)) catch {
            w.fail(req, "cannot read locals here");
            d.tid = previous;
            return;
        };
        if (req.command == "evaluate") {
            // 调试控制台里敲的才去调函数（typed）；监视、悬停是编辑器自己一遍遍算的，不调
            const typed = (args.context ?? "") == "repl";
            const v = (if (typed) d.typed(t, locals, args.expression) else d.expression(t, locals, args.expression))
            catch |e| {
                w.fail(req, d.problem(t, args.expression, e));
                d.tid = previous;
                return;
            };
            const indexed = if (v.local) |local| local.ref.count else 0;
            w.reply(req, .{
                .result = args.shown(t, v.text, v.type_name),
                .type_ = v.type_name,
                .variables_reference = if (v.local) |local| self.reference(local) else 0,
                .named_variables = if (v.local) |local| named_count(local) else null,
                .indexed_variables = if (indexed == 0) null else indexed
            });
            d.tid = previous;
            return;
        }
        self.variables(t, d, req, &args, named_page(locals, args));
    }

    // 改值。setVariable：variablesReference 是一帧的局部变量或者一个展开了的值，name 是里面的一项；
    // setExpression：expression 是路径（node.next.color），frameId 是哪一帧。值的写法见 debugger 的 assign
    fn set_value(self: *Session, t: mem.Allocator, d: *debugger.Debugger, req: Request, args: Arguments) void {
        const w = &self.wire;
        const by_name = req.command == "setVariable";
        const at = self.pick(
            t, d, req, if (by_name) args.variables_reference else args.frame_id ?? 0, by_name, args.name
        )
            ?? return;
        const target = at.target;
        const frame = at.frame;
        const previous = d.tid;
        if (frame) |f| d.tid = f.tid;
        // 值里可以写别的变量：照这一帧的局部变量算（展开的值不知道是哪一帧的，照最里面那帧）
        const locals: []const debugger.LocalValue =
            (if (frame) |f| d.locals_at(t, f.state, f.physical, f.site) else d.locals(t)) catch &.{};
        const changed = self.change(t, d, locals, target, if (by_name) args.name else args.expression, args.value);
        d.tid = previous;
        const now = changed catch |e| {
            w.fail(req, debugger.assign_problem(e));
            return;
        };
        w.reply(req, .{
            .value = args.shown(t, now.text, now.type_name),
            .type_ = now.type_name,
            .variables_reference = self.reference(now),
            .named_variables = named_count(now),
            .indexed_variables = if (now.ref.count == 0) null else now.ref.count
        });
    }

    // variablesReference 加名字（一帧的局部变量、一个展开了的值里的一项），或者 frameId（路径在那一帧里算）：说的是哪个值。
    // 展开的值里的一项当场找到（target）；别的给出是哪一帧，调的人照那一帧的局部变量去算。不对的引用回过错了，是 null
    fn pick(
        self: *Session, t: mem.Allocator, d: *debugger.Debugger, req: Request, id: u32, by_name: bool, name: []const u8
    ) ?Picked {
        const w = &self.wire;
        if (by_name and id >= self.value_base) {
            const index = (id - self.value_base) as usize;
            if (index >= self.values.items.len) {
                w.fail(req, "invalid variable reference");
                return null;
            }
            const kids = page(t, d, self.values.items[index], .{}) catch &.{};
            for k in kids { if (k.name == name) return .{ .target = k }; }
            w.fail(req, "no such field");
            return null;
        }
        if (id >= self.frame_base and (id - self.frame_base) as usize < self.saved_frames.items.len)
            return .{ .frame = self.saved_frames.items[(id - self.frame_base) as usize] };
        if (id != 0 or by_name) {
            w.fail(req, "invalid or expired stack frame");
            return null;
        }
        return .{};
    }

    // 数据断点能不能下在这个值上：variablesReference + name（变量栏里的一项），或者 name 是式子、frameId 是哪一帧。
    // 能下的是在内存里的 1、2、4、8 字节的值（处理器的调试寄存器盯的是对齐的一小块）；dataId 记着地址和长度
    fn data_info(self: *Session, t: mem.Allocator, d: *debugger.Debugger, req: Request, args: Arguments) void {
        const w = &self.wire;
        const by_name = args.variables_reference != 0;
        const at = self.pick(
            t, d, req, if (by_name) args.variables_reference else args.frame_id ?? 0, by_name, args.name
        )
            ?? return;
        const previous = d.tid;
        if (at.frame) |f| d.tid = f.tid;
        const locals: []const debugger.LocalValue =
            (if (at.frame) |f| d.locals_at(t, f.state, f.physical, f.site) else d.locals(t)) catch &.{};
        const found: ?debugger.LocalValue = at.target ?? (d.evaluate(t, locals, args.name) catch null);
        d.tid = previous;
        const v = found ?? {
            w.reply(req, .{ .description = "no such variable" });
            return;
        };
        const n = v.ref.size;
        if (v.lost or v.in_register or v.bits != null or v.address == 0) {
            w.reply(req, .{
                .description = "this value has no memory address to watch (a register, a bit field, or optimized out)"
            });
            return;
        }
        if ((n != 1 and n != 2 and n != 4 and n != 8) or v.address % n != 0) {
            w.reply(req, .{ .description = "a data breakpoint watches a 1, 2, 4 or 8 byte value: pick one field" });
            return;
        }
        w.reply(req, .{
            .data_id = fmt.alloc_print(t, $"{v.address:x}:{n}"),
            .description = fmt.alloc_print(t, $"{args.name} ({n} bytes at 0x{v.address:x})"),
            .access_types = &.{ "write", "readWrite" }
        });
    }

    // 一次请求换掉全部数据断点。最多四个（硬件的调试寄存器）；条件、命中次数不认
    fn install_data(self: *Session, t: mem.Allocator, d: *debugger.Debugger, req: Request, args: Arguments) void {
        for id in self.data.items { d.clear_watch(id); }
        self.data.clear();
        const result = mem.alloc(t, Break, args.breakpoints.len);
        for bp, j in args.breakpoints, [0..) {
            result[j] = .{ .message = "not a data id from dataBreakpointInfo" };
            const colon = bp.data_id.index_of(":") ?? continue;
            const addr = fmt.parse_int(u64, bp.data_id[0..colon], 16) catch continue;
            const len = fmt.parse_int(u8, bp.data_id[colon + 1 ..], 10) catch continue;
            const kind: debugger.WatchKind = if ((bp.access_type ?? "write") == "write") .write else .read_write;
            const id = d.watch(addr, len, kind) catch {
                result[j].message = "at most four data breakpoints (the processor's debug registers)";
                continue;
            };
            self.data.push(self.a, id);
            result[j] = .{ .id, .verified = true };
        }
        self.wire.reply(req, .{ .breakpoints = result });
    }

    fn change(
        self: *Session, t: mem.Allocator, d: *debugger.Debugger, locals: []const debugger.LocalValue,
        target: ?debugger.LocalValue, path: []const u8, value: []const u8
    ) !debugger.LocalValue {
        _ = self;
        return d.assign(t, locals, target ?? try d.evaluate(t, locals, path), value);
    }

    // 切片同时有 ptr / len 和下标。没有指定过滤器时按具名字段在前的顺序分页。
    fn page(
        t: mem.Allocator, d: *debugger.Debugger, parent: debugger.ValueRef, args: Arguments
    ) ![]const debugger.LocalValue {
        if (args.filter == "indexed") return d.elements(t, parent, args.start, args.count);
        if (parent.element != 0) {
            if (args.filter == "named") return &.{};
            return d.elements(t, parent, args.start, args.count);
        }
        const names = try d.children(t, parent);
        const head = named_page(names, args);
        if (args.filter == "named" or parent.count == 0 or (args.count != 0 and head.len == args.count)) return head;
        const start = args.start -| names.len;
        const count = if (args.count == 0) #min(parent.count, 4096) as usize else args.count - head.len;
        const tail = try d.elements(t, parent, start, count);
        if (head.len == 0) return tail;
        if (tail.len == 0) return head;
        const result = mem.alloc(t, debugger.LocalValue, head.len + tail.len);
        for v, i in head, [0..) { result[i] = v; }
        for v, i in tail, [0..) { result[head.len + i] = v; }
        return result;
    }

    fn named_page(values: []const debugger.LocalValue, args: Arguments) []const debugger.LocalValue {
        if (args.filter == "indexed" or args.start >= values.len) return &.{};
        const rest = values[args.start..];
        return if (args.count == 0) rest else rest[0..#min(rest.len, args.count)];
    }

    fn named_count(v: debugger.LocalValue) ?u32 {
        return if (v.ref.count != 0 and v.ref.element == 0) 2 else null;
    }

    fn reference(self: *Session, v: debugger.LocalValue) u32 {
        if (!v.expandable) return 0;
        for saved, i in self.values.items, [0..) {
            const same = saved.symbols == v.ref.symbols
                and saved.address == v.address
                and saved.type_index == v.ref.type_index
                and saved.pointee == v.ref.pointee; // 寄存器里的两个同类型的指针地址都是 0
            if (same) return self.value_base + #trunc(u32, i);
        }
        const id = self.value_base + #trunc(u32, self.values.items.len);
        self.values.push(self.a, v.ref);
        return id;
    }

    fn variables(
        self: *Session, t: mem.Allocator, d: *debugger.Debugger, req: Request, args: *const Arguments,
        locals: []const debugger.LocalValue
    ) void {
        const vars = mem.alloc(t, Variable, locals.len);
        for v, i in locals, [0..) {
            vars[i] = .{
                .name = v.name,
                .value = args.shown(t, v.text, v.type_name),
                .type_ = v.type_name,
                .variables_reference = self.reference(v),
                .named_variables = named_count(v),
                .indexed_variables = if (v.ref.count == 0) null else v.ref.count,
                .memory_reference = if (machine.memory_of(d, &v)) |at| fmt.alloc_print(t, $"0x{at:x}") else null
            };
        }
        self.wire.reply(req, .{ .variables = vars });
    }

    fn registers(self: *Session, t: mem.Allocator, d: *debugger.Debugger, req: Request, frame: SavedFrame) void {
        const previous = d.tid;
        d.tid = frame.tid;
        defer d.tid = previous;
        const xs = machine.registers(d, t, &frame.state);
        const vars = mem.alloc(t, Variable, xs.len);
        for *o, r in vars, xs {
            const at = fmt.alloc_print(t, $"0x{r.value:x}");
            o.* = .{
                .name = r.name, .type_ = "u64", .memory_reference = at,
                .value = if (r.note.len != 0) fmt.alloc_print(t, $"{at}  {r.note}") else at
            };
        }
        self.wire.reply(req, .{ .variables = vars });
    }

    // 0x 地址，再加几个字节
    fn address(reference: []const u8, offset: i64) ?u64 {
        if (!reference.starts_with("0x")) return null;
        const at = fmt.parse_int(u64, reference[2..], 16) catch return null;
        return at +% #bit_cast(u64, offset);
    }

    fn read_memory(self: *Session, t: mem.Allocator, d: *debugger.Debugger, req: Request, args: Arguments) void {
        const w = &self.wire;
        const at = address(args.memory_reference, args.offset) ?? return w.fail(req, "expected a 0x… memory reference");
        const want = #min(args.count, 1 << 20);
        const bytes = machine.memory(d, t, at, want);
        w.reply(req, .{
            .address = fmt.alloc_print(t, $"0x{at:x}"), .data = base64.encode_alloc(t, bytes),
            .unreadable_bytes = if (bytes.len < want) want - bytes.len else null
        });
    }

    fn write_memory(self: *Session, t: mem.Allocator, d: *debugger.Debugger, req: Request, args: Arguments) void {
        const w = &self.wire;
        const at = address(args.memory_reference, args.offset) ?? return w.fail(req, "expected a 0x… memory reference");
        const buf = mem.alloc(t, u8, args.data.len);
        const n = base64.decode(buf, args.data) catch return w.fail(req, "expected base64 data");
        machine.write(d, at, buf[0..n]) catch return w.fail(req, "can't write to that memory");
        w.reply(req, .{ .bytes_written = n });
    }

    // 从 memoryReference 那条起往后 instructionOffset 条（负的是往前）开始、一共 instructionCount 条。往前要从函数的开头数起：
    // 指令长短不一，倒着读不出来；函数前面的没有，标成 invalid 补够个数（协议要求）
    fn disassemble(self: *Session, @arena t: mem.Allocator, d: *debugger.Debugger, req: Request, args: Arguments) void {
        const w = &self.wire;
        const at = address(args.memory_reference, args.offset) ?? return w.fail(req, "expected a 0x… memory reference");
        if (self.disassembler == null) self.disassembler = debug_command.disassembler(d);
        const how = self.disassembler ?? return w.fail(req, "there's no disassembler here (LLVM isn't available)");
        const count = #min(args.instruction_count, 4096);
        const before: usize = if (args.instruction_offset < 0) #abs(args.instruction_offset) as usize else 0;
        const after: usize = if (args.instruction_offset > 0) args.instruction_offset as usize else 0;
        var code: RawList(machine.Instruction) = .{};
        if (before != 0) if (machine.function_range(d, at)) |r| {
            const head = machine.disassemble(d, t, &how, r[0], (at - r[0]) as usize); // 一条至少一个字节：够数到 at
            var n: usize = 0;
            while (n < head.len and head[n].addr < at) n += 1;
            code.append_slice(t, head[n -| before .. n]);
        };
        const missing = before - code.items.len;
        if (count > before) {
            const xs = machine.disassemble(d, t, &how, at, count - before + after);
            code.append_slice(t, xs[#min(after, xs.len)..]);
        }
        const out = mem.alloc(t, Code, count);
        var line: u32 = 0;
        for *o, i in out, [0..) {
            if (i < missing or i - missing >= code.items.len) {
                const nowhere = if (i < missing) at -% (missing - i) as u64 else at +% i as u64;
                o.* = .{
                    .address = fmt.alloc_print(t, $"0x{nowhere:x}"),
                    .instruction = "",
                    .presentation_hint = "invalid"
                };
                continue;
            }
            const x = &code.items[i - missing];
            var hex: RawList(u8) = .{};
            for b in x.bytes { hex.append_slice(t, fmt.alloc_print(t, $"{b:02x} ")); }
            o.* = .{
                .address = fmt.alloc_print(t, $"0x{x.addr:x}"), .instruction_bytes = hex.items.trim_end(),
                .instruction = x.text,
                .symbol = if (x.func.len != 0 and x.offset == 0) x.func else null
            };
            if (x.line != 0 and x.line != line) { // 换了源码行才写
                line = x.line;
                o.location = .{ .path = x.file, .name = io.path.file_name(x.file) };
                o.line = x.line;
            }
        }
        w.reply(req, .{ .instructions = out });
    }

    fn install_code(self: *Session, t: mem.Allocator, d: *debugger.Debugger, req: Request, args: Arguments) void {
        for id in self.on_code.items { d.clear_break(id); }
        self.on_code.clear();
        const result = mem.alloc(t, Break, args.breakpoints.len);
        for bp, j in args.breakpoints, [0..) {
            result[j] = .{ .message = "can't put a breakpoint there" };
            const at = address(bp.instruction_reference, bp.offset) ?? continue;
            const id = d.break_address(at) catch continue;
            if (bp.condition) |cond| {
                if (cond.len != 0) d.set_condition(id, cond) catch {
                    result[j].message = "expected a comparison between integer expressions";
                    d.clear_break(id);
                    continue;
                };
            }
            self.on_code.push(self.a, id);
            result[j] = .{ .id, .verified = true };
        }
        self.wire.reply(req, .{ .breakpoints = result });
    }

    fn drop_calls(self: *Session) void {
        for x in self.calls.items { mem.free(self.a, x); }
        self.calls.clear();
    }

    // 这一层停着的那一句里写着的调用，照写的先后；挑一个，stepIn 带着它的号来
    fn step_in_targets(self: *Session, t: mem.Allocator, d: *debugger.Debugger, req: Request, args: Arguments) void {
        const w = &self.wire;
        self.drop_calls();
        const id = args.frame_id ?? 0;
        if (id < self.frame_base or (id - self.frame_base) as usize >= self.saved_frames.items.len)
            return w.fail(req, "invalid or expired stack frame");
        const frame = self.saved_frames.items[(id - self.frame_base) as usize];
        const loc = d.locate(t, frame.state.source_pc(frame.physical)) ?? return w.reply(req, .{ .targets = &.{} });
        const source = io.read_file(io.blocking(), t, loc.file) catch return w.reply(req, .{ .targets = &.{} });
        @allow(.deinit) // 在这次请求的区里
        var targets: RawList(Target) = .{};
        for name in calls_at(t, source, loc.line) {
            self.calls.push(self.a, mem.dupe(self.a, u8, name));
            targets.push(t, .{ .id = self.calls.items.len as u32, .label = name });
        }
        w.reply(req, .{ .targets = targets.items });
    }

    // 停在异常上时怎么说：运行时自己停进来的（panic、断言没过）说它的话，别的给异常号和地址
    fn raised_text(self: *Session, t: mem.Allocator, d: *debugger.Debugger) Raised {
        const ex = self.raised ?? return .{ .id = "", .description = "" };
        const frames = d.source_stack(t, 64) catch &.{};
        if (d.fault(t, frames)) |f| {
            if (f.message.len == 0) return .{ .id = "assertion", .description = "assertion failed" };
            return .{ .id = "panic", .description = fmt.alloc_print(t, $"panic: {f.message}") };
        }
        return .{
            .id = fmt.alloc_print(t, $"0x{ex.code:x}"),
            .description = fmt.alloc_print(t, $"exception 0x{ex.code:x} at 0x{ex.address:x}")
        };
    }

    // 停的地方变了：给出去的栈帧、展开的值、能挪去的地方都作废（编号接着往后排，旧的编号不会指到新的上）
    fn forget(self: *Session) void {
        self.frame_base += #trunc(u32, self.saved_frames.items.len);
        self.saved_frames.clear();
        self.value_base += #trunc(u32, self.values.items.len);
        self.values.clear();
        self.places.clear();
        self.drop_calls();
    }

    // 执行点能不能挪到那一行（编辑器的“跳到光标处”）：能的给一个目标，不能的（没有代码、在别的函数里）是空的
    fn goto_targets(self: *Session, d: *debugger.Debugger, req: Request, args: Arguments) void {
        const w = &self.wire;
        const source = args.source ?? return w.fail(req, "a source is required");
        const place = d.jump_place(source.path, args.line) catch return w.reply(req, .{ .targets = &.{} });
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        const f = d.locate(arena.allocator(), place) ?? return w.reply(req, .{ .targets = &.{} });
        self.places.push(self.a, place);
        w.reply(req, .{ .targets = &.{.{
            .id = self.places.items.len as u32,
            .label = fmt.alloc_print(arena.allocator(), $"{f.func}:{f.line}"),
            .line = f.line
        }} });
    }

    fn goto_target(self: *Session, t: mem.Allocator, d: *debugger.Debugger, req: Request, args: Arguments) void {
        const w = &self.wire;
        if (args.target_id == 0 or args.target_id as usize > self.places.items.len)
            return w.fail(req, "invalid or expired target");
        if (args.thread_id != d.event_tid) return w.fail(req, "select the stopped thread");
        _ = d.jump_to(t, self.places.items[args.target_id - 1])
            catch |e| return w.fail(req, debugger.jump_problem(e));
        self.forget();
        self.raised = null;
        w.reply(req, .{});
        w.event("stopped", .{ .reason = "goto", .thread_id = d.event_tid, .all_threads_stopped = true });
    }

    // 调试控制台、监视里打了一半的式子能接成什么（std/diag/debugger/complete.bsl）。列从 1 数、按 UTF-16
    fn completions(self: *Session, t: mem.Allocator, d: *debugger.Debugger, req: Request, args: Arguments) void {
        const at = self.pick(t, d, req, args.frame_id ?? 0, false, "") ?? return;
        var line = args.text; // 几行的话是第 line 行（从 1 数，没写是头一行）
        for _ in [1..#max(args.line, 1)) {
            const cut = line.index_of("\n") ?? break;
            line = line[cut + 1 ..];
        }
        const previous = d.tid;
        if (at.frame) |f| d.tid = f.tid;
        defer d.tid = previous;
        const locals: []const debugger.LocalValue =
            (if (at.frame) |f| d.locals_at(t, f.state, f.physical, f.site) else d.locals(t)) catch &.{};
        const c = d.complete(t, locals, line, from_units(line, args.column -| 1));
        const typed = args.column -| 1 -| units(line[0..c.from]); // 换掉打了的这几个字
        const targets = mem.alloc(t, Target, c.words.len);
        for *o, x in targets, c.words {
            o.* = .{
                .label = x.name, .text = x.name, .detail = if (x.type_name.len != 0) x.type_name else null,
                .start = args.column - typed, .length = typed,
                .type_ = switch (x.kind) {
                    .variable, .parameter => "variable", .field => "field", .method => "method", .function => "function"
                }
            };
        }
        self.wire.reply(req, .{ .targets });
    }

    fn run_until_stop(self: *Session, t: mem.Allocator, d: *debugger.Debugger, cmd: []const u8, args: Arguments) void {
        const w = &self.wire;
        const into: []const u8 = if (cmd == "stepIn"
                and args.target_id != 0
                and args.target_id as usize <= self.calls.items.len)
            mem.dupe(t, u8, self.calls.items[args.target_id - 1])
            else ""; // 挑着步入：只进叫它的
        self.forget();
        self.stopped = false;
        self.raised = null;
        const ctrl = self.control;
        const going = cmd == "continue" or cmd == "configurationDone";
        var again = false; // 刚过了一个日志断点：接着跑
        var ev: debugger.Event = undefined;
        while (true) {
            if (ctrl.closing) return;
            ctrl.running = true;
            ctrl.gate.unlock();
            const result = (if (going or again) d.resume()
                else if (cmd == "stepOut") d.step_out()
                else if (args.granularity == "instruction") (if (cmd == "next") d.next_instruction() else d.step())
                else if (cmd == "next") d.next_line()
                else if (into.len != 0) d.step_into(into)
                else d.step_line());
            ctrl.gate.lock_raw();
            ctrl.running = false;
            if (ctrl.closing) return;
            ev = result catch |e| {
                w.event("output", .{
                    .category = "stderr",
                    .output = fmt.alloc_print(t, $"debugger: {#error_name(e)}\n")
                });
                self.close();
                w.event("terminated", .{});
                return;
            };
            if (ctrl.adjust and ev == .paused) return;
            // 日志断点：不停，把那句话写到调试控制台接着跑（单步走到它上面的照样停：人正一步步看）。
            // 同一个地方另有该停的断点（条件成立的、入口的那个）就停在它上
            if (going and ev == .breakpoint and d.passed.items.len != 0) {
                var halt: ?u32 = null;
                for id in d.passed.items {
                    if (self.log_of(id)) |message| {
                        w.event("output", .{ .category = "console", .output = d.log_text(t, message) });
                    } else if (halt == null) {
                        halt = id;
                    }
                }
                if (halt) |id| {
                    ev = .{ .breakpoint = id };
                } else {
                    again = true;
                    continue;
                }
            }
            break;
        }
        ctrl.adjust = false;
        var stop = Body{ .thread_id = d.event_tid, .all_threads_stopped = true };
        var hit: [1]u32 = .{0}; // 停在哪个断点上：要活到事件发出去（写成 &.{id} 的话出了那个分支就没了，Linux 上发出去的是 0）
        switch (ev) {
            .exited => |code| {
                self.close();
                w.event("exited", .{ .exit_code = code });
                w.event("terminated", .{});
                return;
            },
            .breakpoint => |id| {
                if ((self.entry ?? 0) == id) {
                    self.entry = null;
                    d.clear_break(id);
                    stop.reason = "entry";
                } else {
                    stop.reason = "breakpoint";
                    hit[0] = id;
                    stop.hit_breakpoint_ids = hit[0..];
                }
            },
            .watchpoint => stop.reason = "data breakpoint",
            .stepped => stop.reason = "step",
            .paused => stop.reason = "pause",
            .exception => |ex| {
                self.raised = ex;
                stop.reason = "exception";
                stop.description = self.raised_text(t, d).description;
            },
        }
        self.stopped = true;
        w.event("stopped", stop);
    }

    // 这个断点是日志断点的话，它的那句话
    fn log_of(self: *const Session, id: u32) ?[]const u8 {
        for b in self.bindings.items {
            if (b.id == id and b.log.len != 0) return b.log;
        }
        return null;
    }

    fn dispatch(self: *Session, @arena t: mem.Allocator, req: Request) void {
        const w = &self.wire;
        const cmd = req.command;
        if (cmd == "initialize") {
            w.reply(req, .{ .supports_configuration_done_request = true, .supports_function_breakpoints = true,
                .supports_conditional_breakpoints = true,
                .supports_hit_conditional_breakpoints = true, .supports_log_points = true,
                .supports_evaluate_for_hovers = true,
                .supports_terminate_request = true, .support_terminate_debuggee = true, .supports_set_variable = true,
                .supports_set_expression = true,
                .supports_data_breakpoints = true, .supports_exception_info_request = true,
                .supports_goto_targets_request = true, .supports_step_in_targets_request = true,
                .supports_read_memory_request = true, .supports_write_memory_request = true,
                .supports_disassemble_request = true, .supports_instruction_breakpoints = true,
                .supports_stepping_granularity = true, .supports_value_formatting_options = true,
                .supports_completions_request = true, .completion_trigger_characters = &.{"."} });
            return;
        }
        if (cmd == "disconnect" or cmd == "terminate") {
            const live = self.target != null;
            if (self.target) |*d|
                if (d.attached and (cmd == "terminate" or asked_to_end(t, req))) io.system.kill(d.pid) catch {};
            self.close();
            w.reply(req, .{});
            if (live) w.event("terminated", .{});
            return;
        }
        const args = if (req.arguments) |raw| json.parse(Arguments, t, raw.text, .{ .case = .camel }) catch {
            w.fail(req, "invalid arguments");
            return;
        } else Arguments{};
        if (cmd == "launch") { self.launch(req, args); return; }
        if (cmd == "attach") { self.attach(req, args); return; }
        if (self.target == null) { w.fail(req, "launch a program first"); return; }
        const d = &self.target.!;
        if (cmd == "setBreakpoints" or cmd == "setFunctionBreakpoints") { self.install(t, d, req, args); return; }
        if (cmd == "setDataBreakpoints") { self.install_data(t, d, req, args); return; }
        if (cmd == "setExceptionBreakpoints") { w.reply(req, .{}); return; }
        if (cmd == "setInstructionBreakpoints") { self.install_code(t, d, req, args); return; }
        if (cmd == "threads") {
            var threads = RawList(Thread){}; // 从 t 来，这一条请求完了一起收
            for id in d.tids.items {
                const name = d.thread_info(t, id).name; // thread.spawn 起的名字；没起名的给号
                threads.push(t, .{ .id, .name = if (name.len != 0) name else fmt.alloc_print(t, $"Thread {id}") });
            }
            // 停着的协程也列在后面：停在同一个地方的一条，点开看它的栈和变量
            self.fibers.clear();
            for *s, i in debugger.fiber_stacks(d, t, 64) catch &.{}, [0..) {
                if (i == most_fibers) break;
                self.fibers.push(self.a, s.at);
                const many = if (s.count == 1) "coroutine" else fmt.alloc_print(t, $"{s.count} coroutines");
                const at = if (s.started) own_code(s.frames) else "not started yet";
                threads.push(t, .{ .id = first_fiber + i as u32, .name = fmt.alloc_print(t, $"{many}: {at}") });
            }
            w.reply(req, .{ .threads = threads.items });
            return;
        }
        if (cmd == "configurationDone") {
            if (self.started) { w.fail(req, "already configured"); return; }
            self.started = true;
            w.reply(req, .{});
            self.run_until_stop(t, d, cmd, args);
            return;
        }
        if (self.feed(req)) return;
        if (!self.stopped) { w.fail(req, "program is not stopped"); return; }
        if (cmd == "stackTrace") { self.stack_trace(t, d, req, args); return; }
        if (cmd == "scopes" or cmd == "variables" or cmd == "evaluate") { self.inspect(t, d, req, args); return; }
        if (cmd == "setVariable" or cmd == "setExpression") { self.set_value(t, d, req, args); return; }
        if (cmd == "dataBreakpointInfo") { self.data_info(t, d, req, args); return; }
        if (cmd == "gotoTargets") { self.goto_targets(d, req, args); return; }
        if (cmd == "goto") { self.goto_target(t, d, req, args); return; }
        if (cmd == "completions") { self.completions(t, d, req, args); return; }
        if (cmd == "readMemory") { self.read_memory(t, d, req, args); return; }
        if (cmd == "writeMemory") { self.write_memory(t, d, req, args); return; }
        if (cmd == "disassemble") { self.disassemble(t, d, req, args); return; }
        if (cmd == "stepInTargets") { self.step_in_targets(t, d, req, args); return; }
        if (cmd == "exceptionInfo") {
            if (self.raised == null) { w.fail(req, "not stopped on an exception"); return; }
            const x = self.raised_text(t, d);
            w.reply(req, .{ .exception_id = x.id, .description = x.description, .break_mode = "always" });
            return;
        }
        if (cmd == "continue" or cmd == "next" or cmd == "stepIn" or cmd == "stepOut") {
            if (cmd != "continue" and args.thread_id != d.event_tid) {
                w.fail(req, "select the stopped thread");
                return;
            }
            if (cmd == "continue") w.reply(req, .{ .all_threads_continued = true }) else w.reply(req, .{});
            self.run_until_stop(t, d, cmd, args);
            return;
        }
        w.fail(req, "unsupported debug request");
    }
};

// disconnect 里写明要把附加上去的也结束掉
fn asked_to_end(t: mem.Allocator, req: Request) bool {
    const raw = req.arguments ?? return false;
    const args = json.parse(Arguments, t, raw.text, .{ .case = .camel }) catch return false;
    return args.terminate_debuggee;
}

// 这段字有几个 UTF-16 单元（协议里的列按它数）
fn units(s: []const u8) u32 {
    var n: u32 = 0;
    var i: usize = 0;
    while (i < s.len) {
        const ch = text.decode(s[i..]);
        n += if (ch.cp > 0xffff) 2 else 1;
        i += ch.len;
    }
    return n;
}

// 第 n 个 UTF-16 单元在第几个字节；不够长是末尾
fn from_units(s: []const u8, n: u32) usize {
    var left = n;
    var i: usize = 0;
    while (i < s.len and left != 0) {
        const ch = text.decode(s[i..]);
        left -|= if (ch.cp > 0xffff) 2 else 1;
        i += ch.len;
    }
    return i;
}

// 操作系统要求创建进程、等事件和继续必须在同一线程。调试线程取走整帧后独占会话，
// 只在阻塞等事件时放锁，输入线程仍能响应 pause、terminate、disconnect 和 EOF。
const Control = struct {
    gate: sync.Mutex = .{},
    ready: sync.Condition = .{},
    pending: ?[]u8 = null,
    running: bool = false,
    closing: bool = false,
    adjust: bool = false,

    fn submit(self: *Control, session: *Session, req: Request, body: []const u8) bool {
        var g = self.gate.lock();
        defer g.deinit();
        while (self.pending != null) self.ready.wait(&g);
        const stop = req.command == "disconnect" or req.command == "terminate";
        if (self.running) {
            const d = &session.target.!;
            if (req.command == "threads") {
                session.wire.reply(req, .{ .threads = &.{.{ .id = d.main_tid, .name = "Main" }} });
                return true;
            }
            if (session.feed(req)) return true;
            const adjust = req.command == "setBreakpoints"
                or req.command == "setFunctionBreakpoints"
                or req.command == "setDataBreakpoints"
                or req.command == "setInstructionBreakpoints";
            if (!stop and !adjust and req.command != "pause") {
                session.wire.fail(req, "program is running");
                return true;
            }
            d.interrupt() catch {
                session.wire.fail(req, "cannot interrupt the program");
                return true;
            };
            if (req.command == "pause") {
                session.wire.reply(req, .{});
                return true;
            }
            self.adjust = adjust;
        }
        self.closing = stop;
        self.pending = mem.dupe(mem.c_allocator(), u8, body);
        self.ready.signal();
        return !stop;
    }

    fn shutdown(self: *Control, session: *Session) void {
        var g = self.gate.lock();
        defer g.deinit();
        if (self.closing) return;
        self.closing = true;
        if (self.running) session.target.!.interrupt() catch {};
        self.ready.signal();
    }

    fn serve(self: *Control, session: *Session) void {
        var g = self.gate.lock();
        while (true) {
            while (self.pending == null and !self.closing) self.ready.wait(&g);
            const body = self.pending ?? break;
            self.pending = null;
            self.ready.signal();
            var scratch = mem.Arena.init(mem.c_allocator());
            const t = scratch.allocator();
            const req = json.parse(Request, t, body, .{}).!;
            const restart = self.adjust;
            self.adjust = false;
            session.dispatch(t, req);
            if (restart and session.target != null and !self.closing)
                session.run_until_stop(t, &session.target.!, "continue", .{});
            scratch.deinit();
            mem.free(mem.c_allocator(), body);
            if (self.closing and self.pending == null) break;
        }
        session.close();
        g.deinit();
    }
};

pub fn run(a: mem.Allocator) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var control = Control{};
    var session = Session{ .a = arena.allocator(), .control = &control };
    var owner = thread.spawn(a, .{ .name = "debug session" }, Control.serve, .{ &control, &session }) catch return 1;
    defer owner.join();
    defer control.shutdown(&session);
    var input = framing.Reader{ .r = io.stdin() };
    defer input.deinit(a);
    while (true) {
        var scratch = mem.Arena.init(a);
        defer scratch.deinit();
        const body = (input.next(a, .content_length) catch return 1) ?? break;
        const req = json.parse(Request, scratch.allocator(), body, .{}) catch return 1;
        if (req.type_ == "request" and !control.submit(&session, req, body)) break;
    }
    return 0;
}
