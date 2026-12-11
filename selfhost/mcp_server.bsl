//*
用 basalt 写的 basalt 的 MCP 服务器（给 AI 代理的工具；名字、参数、输出照 C++ 版的 compiler/daemon/mcp.cpp）：
- check / definition / references / symbols 经编译器的 C 接口（capi.bsl），它给的 LSP JSON 改写成一行一条的文字；
  C 接口只给 LSP 的那几样：definition 给声明的位置、那一行和悬停的说明（类型、文档注释都在悬停里）；
- build / run / test / explain / format / fix 起库旁边的 basalt 可执行文件，输出原样回（限时 120 s：编译加运行，
  到时间连它起的进程一起结束）；
- types（一行行带上推出来的类型）、rename（改名、写回文件；dry_run 只列出来）经 C 接口的 bs_inlay_hints / bs_rename。
文件相对服务器的当前目录也行；显示时在当前目录下面的写成相对的。一次调用分析一次（以磁盘上的为准）；
调用并发地来，会话一把锁（C 接口的会话不能几个线程同时用），分析的结果各查各的。
*//

import std.core.io;
import std.core.io.process;
import std.core.mem;
import std.core.json;
import std.core.fmt;
import std.core.time;
import std.core.collections.{HashMap, List};
import std.lsp;
import std.mcp;
import .capi;

pub const Tools = struct {
    a: mem.Allocator,
    fs: io.Io,
    cc: *capi.Compiler,
    session: capi.Session,
    lock: io.Mutex = .{}, // session
    cwd: []u8, // 分隔符换成了 /

    pub fn init(fs: io.Io, a: mem.Allocator, cc: *capi.Compiler) capi.Error!Tools {
        const dir = process.cwd(a) catch return error.out_of_memory;
        errdefer mem.free(a, dir);
        for (dir) |*ch| {
            if (ch.* == '\\') ch.* = '/';
        }
        return .{ .a = a, .fs = fs, .cc = cc, .cwd = dir, .session = try cc.session() };
    }

    pub fn deinit(self: *Tools) void {
        self.session.deinit();
        mem.free(self.a, self.cwd);
    }

    // ------------------------------------------------------------ mcp.Handler

    pub fn tools(self: *Tools) []const mcp.protocol.Tool {
        _ = self;
        return &tool_list;
    }

    pub fn call_tool(self: *Tools, call: *mcp.Call) void {
        const n = call.name;
        if (n == "check") {
            self.check(call);
        } else if (n == "definition" or n == "references") {
            self.lookup(call);
        } else if (n == "symbols") {
            self.symbols(call);
        } else if (n == "types") {
            self.types(call);
        } else if (n == "rename") {
            self.rename(call);
        } else {
            self.delegate(call);
        }
    }

    // ------------------------------------------------------------ 经 C 接口的

    fn check(self: *Tools, call: *mcp.Call) void {
        const args = call.args(FileArgs) orelse return;
        var o = self.open(call, args.file) orelse return;
        defer o.deinit();
        const a = call.arena();
        const v = parsed(a, o.an.diagnostics(a)) orelse {
            call.fail("error: the compiler library gave no diagnostics");
            return;
        };
        var out = Lines{ .a = a };
        var errors = false;
        if (v == .object) {
            for (v.object) |m| {
                if (m.value != .array) continue;
                for (m.value.array) |d| {
                    const sev = int_of(d.get("severity"));
                    if (sev == 1) errors = true;
                    const what: []const u8 = if (sev == 1) "error" else if (sev == 2) "warning" else if (sev == 3) "info" else "hint";
                    const code = str_of(d.get("code"));
                    const tag = if (code.len > 0) fmt.alloc_print(a, $"{what}[{code}]") catch what else what;
                    out.add($"{self.where(a, m.key, field(d.get("range"), "start"))}: {tag}: {str_of(d.get("message"))}");
                    if (d.get("relatedInformation")) |rel| {
                        if (rel == .array) {
                            for (rel.array) |r| {
                                const loc = r.get("location");
                                const path = lsp.uri_to_path(a, str_of(field(loc, "uri"))) catch continue;
                                out.add($"  note: {self.where(a, path, field(field(loc, "range"), "start"))}: {str_of(r.get("message"))}");
                            }
                        }
                    }
                }
            }
        }
        if (out.count == 0) out.add($"no problems in {self.shown(a, o.path)} and what it imports");
        if (errors) call.fail(out.text()) else call.text(out.text());
    }

    // definition：声明的位置、那一行、悬停的说明；references：声明和每一处用到的地方
    fn lookup(self: *Tools, call: *mcp.Call) void {
        const args = call.args(NameArgs) orelse return;
        var o = self.open(call, args.file) orelse return;
        defer o.deinit();
        const a = call.arena();
        const pos = name_at(o.text, args) orelse {
            call.fail(fmt.alloc_print(a, $"error: no '{args.name}' on line {args.line} of {args.file}") catch "error: no such name on that line");
            return;
        };
        var src = Sources{ .a = a, .fs = self.fs };
        var out = Lines{ .a = a };
        if (call.name == "definition") {
            const v = parsed(a, o.an.definition(a, o.path, pos.line, pos.character));
            const loc = first_location(v) orelse {
                call.fail(fmt.alloc_print(a, $"error: '{args.name}' there isn't a name the checker resolved (a keyword, a field in an initializer, or code that isn't checked)") catch "error: not a resolved name");
                return;
            };
            const path = lsp.uri_to_path(a, str_of(loc.get("uri"))) catch {
                call.fail("error: out of memory");
                return;
            };
            const start = field(loc.get("range"), "start");
            out.add($"{self.where(a, path, start)}");
            out.add($"    {src.line(path, int_of(field(start, "line")))}");
            if (parsed(a, o.an.hover(a, o.path, pos.line, pos.character))) |h| {
                const doc = str_of(field(h.get("contents"), "value"));
                var rest: []const u8 = doc;
                while (rest.len > 0) {
                    const cut = index_of(rest, '\n') orelse rest.len;
                    const l = rest[0..cut];
                    if (!(l.len >= 3 and l[0] == '`' and l[1] == '`' and l[2] == '`')) out.add($"    | {l}"); // 代码块的围栏不要
                    rest = if (cut < rest.len) rest[cut + 1 ..] else rest[rest.len..];
                }
            }
        } else {
            const v = parsed(a, o.an.references(a, o.path, pos.line, pos.character, true));
            if (v) |list| {
                if (list == .array) {
                    for (list.array) |loc| {
                        const path = lsp.uri_to_path(a, str_of(loc.get("uri"))) catch continue;
                        const start = field(loc.get("range"), "start");
                        out.add($"{self.where(a, path, start)}: {src.line(path, int_of(field(start, "line")))}");
                    }
                }
            }
            if (out.count == 0) out.add($"(no uses in {self.shown(a, o.path)} and what it imports)");
        }
        call.text(out.text());
    }

    fn symbols(self: *Tools, call: *mcp.Call) void {
        const args = call.args(FileArgs) orelse return;
        var o = self.open(call, args.file) orelse return;
        defer o.deinit();
        const a = call.arena();
        var out = Lines{ .a = a };
        if (parsed(a, o.an.document_symbols(a, o.path))) |v| {
            if (v == .array) walk_symbols(&out, v.array, 0);
        }
        if (out.count == 0) out.add($"(no declarations)");
        call.text(out.text());
    }

    // 第 line～end_line 行（从 1 数，最多 100 行）：每行原样、下面是这行上没写类型的名字推出来的类型
    fn types(self: *Tools, call: *mcp.Call) void {
        const args = call.args(TypesArgs) orelse return;
        var o = self.open(call, args.file) orelse return;
        defer o.deinit();
        const a = call.arena();
        if (args.line < 1) {
            call.fail("error: 'line' is 1-based");
            return;
        }
        const last = #min(args.end_line orelse args.line, args.line + 99);
        const hints = parsed(a, o.an.inlay_hints(a, o.path, (args.line - 1) as i32, (last - 1) as i32));
        var out = Lines{ .a = a };
        var n = args.line;
        while (n <= last) : (n += 1) {
            const text = line_of(o.text, n - 1) orelse break;
            out.add($"{n}: {text}");
            var names = Lines{ .a = a };
            if (hints) |hs| {
                if (hs == .array) {
                    for (hs.array) |h| {
                        const pos = h.get("position");
                        if (int_of(field(pos, "line")) != n - 1) continue;
                        const ch = int_of(field(pos, "character")) as usize;
                        const label = str_of(h.get("label"));
                        const at = byte_of(text, ch);
                        var b = at;
                        while (b > 0 and ident(text[b - 1])) b -= 1;
                        names.add($"{text[b..at]}{label}");
                    }
                }
            }
            if (names.count > 0) out.add($"    {join_lines(a, names.text())}");
        }
        call.text(out.text());
    }

    // 改名：一个名字和用到它的地方都改成 new_name，写回文件（dry_run 只列出来）
    fn rename(self: *Tools, call: *mcp.Call) void {
        const args = call.args(RenameArgs) orelse return;
        var o = self.open(call, args.file) orelse return;
        defer o.deinit();
        const a = call.arena();
        const at = name_at(o.text, .{ .file = args.file, .line = args.line, .name = args.name, .column = args.column }) orelse {
            call.fail(fmt.alloc_print(a, $"error: no '{args.name}' on line {args.line} of {args.file}") catch "error: no such name on that line");
            return;
        };
        const v = parsed(a, o.an.rename(a, o.path, at.line, at.character, args.new_name)) orelse {
            call.fail("error: the compiler library gave nothing");
            return;
        };
        if (v.get("error")) |why| {
            call.fail(fmt.alloc_print(a, $"error: {str_of(why)}") catch "error: can't rename this");
            return;
        }
        const changes = v.get("changes") orelse {
            call.fail("error: nothing to change");
            return;
        };
        if (changes != .object) return;
        var out = Lines{ .a = a };
        var total: usize = 0;
        for (changes.object) |m| {
            const path = lsp.uri_to_path(a, m.key) catch continue;
            if (m.value != .array) continue;
            const edits = m.value.array;
            total += edits.len;
            if (args.dry_run) {
                for (edits) |e| out.add($"{self.where(a, path, field(e.get("range"), "start"))}");
                continue;
            }
            const text = io.read_file(self.fs, a, path) catch {
                out.add($"error: can't read {self.shown(a, path)}");
                continue;
            };
            const changed = apply_edits(a, text, edits) catch {
                out.add($"error: can't apply the edits to {self.shown(a, path)}");
                continue;
            };
            io.write_file(self.fs, path, changed) catch {
                out.add($"error: can't write {self.shown(a, path)}");
                continue;
            };
            out.add($"{self.shown(a, path)}: {edits.len} change(s)");
        }
        if (args.dry_run) out.add($"{total} place(s) would change to '{args.new_name}'");
        call.text(out.text());
    }

    // ------------------------------------------------------------ 起 basalt 的

    fn delegate(self: *Tools, call: *mcp.Call) void {
        const args = call.args(RunArgs) orelse return;
        const a = call.arena();
        const n = call.name;
        var argv: List([]const u8) = .{};
        defer argv.deinit(a);
        argv.push(a, self.cc.exe) catch return;
        if (n == "explain") {
            argv.push(a, "explain") catch return;
            const code = args.code orelse {
                call.fail("error: give 'code'");
                return;
            };
            argv.push(a, code) catch return;
        } else {
            const file = args.file orelse {
                call.fail("error: give 'file'");
                return;
            };
            argv.push(a, if (n == "format") "fmt" else n) catch return;
            if ((n == "format" and args.check) or (n == "fix" and args.dry_run)) argv.push(a, "--check") catch return;
            argv.push(a, file) catch return; // 照给的写：子进程的当前目录一样，报错里的路径和命令行一样
            if (args.release and n != "format" and n != "fix") argv.push(a, "--release") catch return;
            var extra: List([]const u8) = .{};
            defer extra.deinit(a);
            if (n == "run") {
                if (args.args) |xs| extra.append_slice(a, xs) catch return;
            } else if (n == "test") {
                if (args.filter) |f| {
                    if (f == .string) extra.push(a, f.string) catch return;
                    if (f == .array) {
                        for (f.array) |x| {
                            if (x == .string) extra.push(a, x.string) catch return;
                        }
                    }
                }
            }
            if (extra.items.len > 0) {
                argv.push(a, "--") catch return;
                argv.append_slice(a, extra.items) catch return;
            }
        }
        var r = process.run_with(self.fs, a, .{ .argv = argv.items, .stdin = .ignore }, .{ .timeout = time.Duration.from_ms(120000) }) catch |e| {
            call.fail(fmt.alloc_print(a, $"error: can't start {self.cc.exe}: {#error_name(e)}") catch "error: can't start basalt");
            return;
        };
        defer r.deinit(a);
        var out = Lines{ .a = a };
        out.raw(r.stdout);
        out.raw(r.stderr);
        if (r.timed_out) out.add($"(stopped after 120 s)");
        if (n == "run" or n == "test") out.add($"exit code {r.code}");
        if (out.count == 0) {
            const none: []const u8 = if (n == "format") (if (args.check) "formatted already" else "done") else if (n == "fix") "nothing to fix" else "done";
            out.add($"{none}");
        }
        // run 的退出码是程序自己的（结果的一部分）；别的不是 0 就是没做成
        if (r.timed_out or (r.code != 0 and n != "run" and !(n == "format" and args.check))) call.fail(out.text()) else call.text(out.text());
    }

    // ------------------------------------------------------------ 路径和分析

    // 把 file 当入口查一遍；读不了时回了工具错误、给 null
    fn open(self: *Tools, call: *mcp.Call, file: []const u8) ?Opened {
        const a = call.arena();
        const path = self.absolute(a, file) catch return null;
        const text = io.read_file(self.fs, a, path) catch {
            call.fail(fmt.alloc_print(a, $"error: can't read {file}") catch "error: can't read the file");
            return null;
        };
        var g = self.lock.lock(self.fs);
        defer g.deinit();
        const an = self.session.analyze(a, path) catch {
            call.fail("error: out of memory");
            return null;
        };
        return .{ .path = path, .text = text, .an = an };
    }

    // 相对当前目录的换成绝对的；分隔符都换成 /
    fn absolute(self: *const Tools, a: mem.Allocator, file: []const u8) mem.Error![]u8 {
        const abs = (file.len > 0 and (file[0] == '/' or file[0] == '\\')) or (file.len > 1 and file[1] == ':');
        const out = if (abs) try mem.dupe(a, u8, file) else try fmt.alloc_print(a, $"{self.cwd}/{file}");
        for (out) |*ch| {
            if (ch.* == '\\') ch.* = '/';
        }
        return out;
    }

    // 显示用：在当前目录下面的写成相对的
    fn shown(self: *const Tools, a: mem.Allocator, path: []const u8) []const u8 {
        const p = self.absolute(a, path) catch return path;
        const base = self.cwd;
        if (p.len > base.len + 1 and p[base.len] == '/' and same_prefix(p[0..base.len], base)) return p[base.len + 1 ..];
        return p;
    }

    // 路径:行:列（从 1 数）；start 是 LSP 的 Position
    fn where(self: *const Tools, a: mem.Allocator, path: []const u8, start: ?json.Value) []const u8 {
        const line = int_of(field(start, "line")) + 1;
        const col = int_of(field(start, "character")) + 1;
        return fmt.alloc_print(a, $"{self.shown(a, path)}:{line}:{col}") catch path;
    }
};

// 一次分析：入口的路径、磁盘上的文字、C 接口给的结果
const Opened = struct {
    path: []u8,
    text: []u8,
    an: capi.Analysis,

    fn deinit(self: *Opened) void {
        self.an.deinit();
    }
};

// 读出来的文件的某一行（去掉两头的空白；一次调用里同一个文件只读一次，从调用的 arena 分配）
const Sources = struct {
    a: mem.Allocator,
    fs: io.Io,
    files: HashMap([]const u8, []const u8) = .{},

    fn line(self: *Sources, path: []const u8, n: i64) []const u8 {
        const text = self.files.get(path) orelse blk: {
            const t: []const u8 = io.read_file(self.fs, self.a, path) catch "";
            self.files.put(self.a, path, t) catch {};
            break :blk t;
        };
        var at: usize = 0;
        var k: i64 = 0;
        while (k < n and at < text.len) : (at += 1) {
            if (text[at] == '\n') k += 1;
        }
        var end = at;
        while (end < text.len and text[end] != '\n') end += 1;
        return trim(text[at..end]);
    }
};

// 一行一行攒的输出（从调用的 arena 分配）
const Lines = struct {
    a: mem.Allocator,
    buf: List(u8) = .{},
    count: u32 = 0,

    // 一行：out.add($"…")（插值贴进调用处、直接写进缓冲）
    inline fn add(self: *Lines, s: fmt.Interp) void {
        #write(self as io.Writer, s) catch {};
        self.buf.push(self.a, '\n') catch {};
        self.count += 1;
    }

    fn write(self: *Lines, bytes: []const u8) io.Error!void {
        self.buf.append_slice(self.a, bytes) catch return error.out_of_memory;
    }

    // 一段原样的输出（子进程的）；没有换行结尾的补上
    fn raw(self: *Lines, s: []const u8) void {
        if (s.len == 0) return;
        self.buf.append_slice(self.a, s) catch return;
        if (s[s.len - 1] != '\n') self.buf.push(self.a, '\n') catch return;
        self.count += 1;
    }

    fn text(self: *const Lines) []const u8 {
        var s = self.buf.items;
        while (s.len > 0 and s[s.len - 1] == '\n') s = s[0 .. s.len - 1];
        return s;
    }
};

// ---------------------------------------------------------------- 工具的参数和列表

const FileArgs = struct {
    file: []const u8,
};

const NameArgs = struct {
    file: []const u8,
    line: i64,
    name: []const u8,
    column: ?i64 = null,
};

const TypesArgs = struct {
    file: []const u8,
    line: i64,
    end_line: ?i64 = null,
};

const RenameArgs = struct {
    file: []const u8,
    line: i64,
    name: []const u8,
    new_name: []const u8,
    column: ?i64 = null,
    dry_run: bool = false,
};

// build / run / test / explain / format / fix 的参数并在一起（各用各的那几个）
const RunArgs = struct {
    file: ?[]const u8 = null,
    code: ?[]const u8 = null,
    release: bool = false,
    check: bool = false,
    dry_run: bool = false,
    args: ?[]const []const u8 = null,
    filter: ?json.Value = null,
};

const file_schema =
    \\{"type":"object","properties":{"file":{"type":"string","description":"Path of the .bsl file (relative to the server's working directory or absolute)"}},"required":["file"]}
;
const name_schema =
    \\{"type":"object","properties":{"file":{"type":"string","description":"Path of the .bsl file (relative to the server's working directory or absolute)"},
    \\"line":{"type":"integer","description":"1-based line"},"name":{"type":"string","description":"The name on that line"},
    \\"column":{"type":"integer","description":"Optional 1-based column, to pick one of several uses of the name on the line"}},"required":["file","line","name"]}
;

const tool_list = [_]mcp.protocol.Tool{
    .{ .name = "check", .description = "Check a basalt file and what it imports: one line per diagnostic, file:line:col: error[CODE]: message (notes under it).", .input_schema = .{ .text = file_schema } },
    .{ .name = "definition", .description = "Where a name on a given line is declared: the location, the declaration's source line, and its type and doc comment.", .input_schema = .{ .text = name_schema } },
    .{ .name = "references", .description = "Every use of the declaration that a name on a given line refers to (in the file and the files it imports), the declaration first.", .input_schema = .{ .text = name_schema } },
    .{ .name = "symbols", .description = "The declarations of a file with their kinds; members of structs, enums and unions indented.", .input_schema = .{ .text = file_schema } },
    .{ .name = "types", .description = "Print lines of a file with the inferred type of every variable written without one (under each line).", .input_schema = .{ .text =
        \\{"type":"object","properties":{"file":{"type":"string"},"line":{"type":"integer","description":"First 1-based line"},"end_line":{"type":"integer","description":"Last line (at most 100 lines)"}},"required":["file","line"]}
    } },
    .{ .name = "rename", .description = "Rename the name on a given line together with every use of it, and write the files; dry_run lists the places only.", .input_schema = .{ .text =
        \\{"type":"object","properties":{"file":{"type":"string"},"line":{"type":"integer"},"name":{"type":"string"},"new_name":{"type":"string"},"column":{"type":"integer"},"dry_run":{"type":"boolean"}},"required":["file","line","name","new_name"]}
    } },
    .{ .name = "build", .description = "Build a program (the file has pub fn main) into basalt-out/; its diagnostics if it doesn't compile.", .input_schema = .{ .text =
        \\{"type":"object","properties":{"file":{"type":"string"},"release":{"type":"boolean","description":"Optimize"}},"required":["file"]}
    } },
    .{ .name = "run", .description = "Build and run a program: its output (stdout, then stderr) and exit code; 120 s timeout for building and running. A panic prints 'panic: …' and a stack trace.", .input_schema = .{ .text =
        \\{"type":"object","properties":{"file":{"type":"string"},"release":{"type":"boolean"},"args":{"type":"array","items":{"type":"string"},"description":"Arguments for the program"}},"required":["file"]}
    } },
    .{ .name = "test", .description = "Build and run the test blocks of a file: one line per test ('ok   NAME' / 'FAIL NAME  (file:line)' with the failed #expect and its values above it), a summary and the exit code.", .input_schema = .{ .text =
        \\{"type":"object","properties":{"file":{"type":"string"},"release":{"type":"boolean"},"filter":{"type":["string","array"],"items":{"type":"string"},"description":"Only tests whose name contains this (or any of these)"}},"required":["file"]}
    } },
    .{ .name = "explain", .description = "What an error code (S021, L004, P001, B002, C001…) means, with examples.", .input_schema = .{ .text =
        \\{"type":"object","properties":{"code":{"type":"string"}},"required":["code"]}
    } },
    .{ .name = "format", .description = "Format a .bsl file in basalt's one format (whitespace only); check lists whether it would change instead of writing.", .input_schema = .{ .text =
        \\{"type":"object","properties":{"file":{"type":"string"},"check":{"type":"boolean"}},"required":["file"]}
    } },
    .{ .name = "fix", .description = "Apply the machine fixes the diagnostics carry (unused imports, unused locals, unused results) to the file's package; dry_run lists them.", .input_schema = .{ .text =
        \\{"type":"object","properties":{"file":{"type":"string"},"dry_run":{"type":"boolean"}},"required":["file"]}
    } },
};

// ---------------------------------------------------------------- 小工具

// 文字里第 line 行（从 1 数）上叫 name 的那个名字（整个词）在 LSP 里的位置（行从 0 数、列是 UTF-16 码元）；
// 给了 column（从 1 数）时挑离它最近的
const At = struct {
    line: i32,
    character: i32,
};

fn name_at(text: []const u8, args: NameArgs) ?At {
    if (args.line < 1 or args.name.len == 0) return null;
    var at: usize = 0;
    var k: i64 = 1;
    while (k < args.line and at < text.len) : (at += 1) {
        if (text[at] == '\n') k += 1;
    }
    if (k < args.line) return null;
    var end = at;
    while (end < text.len and text[end] != '\n') end += 1;
    const l = text[at..end];
    var best: ?usize = null;
    var i: usize = 0;
    while (i + args.name.len <= l.len) : (i += 1) {
        if (!mem.eql(l[i .. i + args.name.len], args.name)) continue;
        const whole = (i == 0 or !ident(l[i - 1])) and (i + args.name.len == l.len or !ident(l[i + args.name.len]));
        if (!whole) continue;
        const col = args.column orelse {
            best = i;
            break;
        };
        if (best) |b| {
            if (abs_diff((i + 1) as i64, col) < abs_diff((b + 1) as i64, col)) best = i;
        } else {
            best = i;
        }
    }
    const b = best orelse return null;
    return .{ .line = (args.line - 1) as i32, .character = utf16_len(l[0..b]) as i32 };
}

// 文字的第 n 行（从 0 数，不带换行）；没有这一行是 null
fn line_of(text: []const u8, n: i64) ?[]const u8 {
    var at: usize = 0;
    var k: i64 = 0;
    while (k < n) {
        const nl = index_of(text[at..], '\n') orelse return null;
        at += nl + 1;
        k += 1;
    }
    if (at > text.len) return null;
    const end = at + (index_of(text[at..], '\n') orelse text.len - at);
    return trim_cr(text[at..end]);
}

fn trim_cr(s: []const u8) []const u8 {
    return if (s.len > 0 and s[s.len - 1] == '\r') s[0 .. s.len - 1] else s;
}

// 一行里第 ch 个 UTF-16 码元在第几个字节
fn byte_of(line: []const u8, ch: usize) usize {
    var units: usize = 0;
    var i: usize = 0;
    while (i < line.len and units < ch) {
        const c = line[i];
        const len: usize = if (c < 0x80) 1 else if (c < 0xE0) 2 else if (c < 0xF0) 3 else 4;
        units += if (len == 4) 2 else 1;
        i += len;
    }
    return #min(i, line.len);
}

// 文字里（行，UTF-16 的列）→ 字节位置
fn offset_of(text: []const u8, line: i64, ch: i64) usize {
    var at: usize = 0;
    var k: i64 = 0;
    while (k < line) {
        const nl = index_of(text[at..], '\n') orelse return text.len;
        at += nl + 1;
        k += 1;
    }
    const end = at + (index_of(text[at..], '\n') orelse text.len - at);
    return at + byte_of(text[at..end], ch as usize);
}

// 把 TextEdit[] 套到文字上（从后往前套，前面的位置不受影响）
fn apply_edits(a: mem.Allocator, text: []const u8, edits: []json.Value) mem.Error![]u8 {
    var spans: List(Span3) = .{};
    defer spans.deinit(a);
    for (edits) |e| {
        const r = e.get("range");
        const st = field(r, "start");
        const en = field(r, "end");
        try spans.push(a, .{ .b = offset_of(text, int_of(field(st, "line")), int_of(field(st, "character"))), .e = offset_of(text, int_of(field(en, "line")), int_of(field(en, "character"))), .t = str_of(e.get("newText")) });
    }
    // 按开头从后往前（插入排序：改名的地方不多）
    const xs = spans.items;
    var i: usize = 1;
    while (i < xs.len) : (i += 1) {
        var j = i;
        while (j > 0 and xs[j - 1].b < xs[j].b) : (j -= 1) {
            const t = xs[j];
            xs[j] = xs[j - 1];
            xs[j - 1] = t;
        }
    }
    var out: List(u8) = .{};
    errdefer out.deinit(a);
    try out.append_slice(a, text);
    for (xs) |sp| try out.replace_range(a, sp.b, sp.e - sp.b, sp.t);
    return out.to_owned_slice(a);
}

const Span3 = struct {
    b: usize,
    e: usize,
    t: []const u8,
};

// 几行并成一行，用 "; " 隔开
fn join_lines(a: mem.Allocator, s: []const u8) []const u8 {
    var out: List(u8) = .{};
    for (s) |ch| {
        if (ch == '\n') {
            out.append_slice(a, "; ") catch return s;
        } else {
            out.push(a, ch) catch return s;
        }
    }
    return out.to_owned_slice(a) catch s;
}

fn ident(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
}

fn abs_diff(x: i64, y: i64) i64 {
    return if (x > y) x - y else y - x;
}

// UTF-8 的一段按 UTF-16 算有几个码元（四字节的算两个）
fn utf16_len(s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| {
        if ((c & 0xC0) != 0x80) n += 1; // 每个码点的头一个字节
        if (c >= 0xF0) n += 1;
    }
    return n;
}

fn index_of(s: []const u8, c: u8) ?usize {
    for (s, 0..) |x, i| {
        if (x == c) return i;
    }
    return null;
}

fn trim(s: []const u8) []const u8 {
    var b: usize = 0;
    var e = s.len;
    while (b < e and (s[b] == ' ' or s[b] == '\t')) b += 1;
    while (e > b and (s[e - 1] == ' ' or s[e - 1] == '\t' or s[e - 1] == '\r')) e -= 1;
    return s[b..e];
}

// 路径前缀一样（Windows 上不分大小写）
fn same_prefix(x: []const u8, y: []const u8) bool {
    if (x.len != y.len) return false;
    for (x, 0..) |c, i| {
        if (c == y[i]) continue;
        if (builtin.os != .windows) return false;
        if (lower(c) != lower(y[i])) return false;
    }
    return true;
}

fn lower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

// C 接口给的 JSON（出错、不是 JSON 都当没有）
fn parsed(a: mem.Allocator, r: capi.Error![]u8) ?json.Value {
    const text = r catch return null;
    const v = json.parse(json.Value, a, text, .{}) catch return null;
    if (v == .nil) return null;
    return v;
}

fn field(v: ?json.Value, key: []const u8) ?json.Value {
    const x = v orelse return null;
    return x.get(key);
}

fn int_of(v: ?json.Value) i64 {
    const x = v orelse return 0;
    return if (x == .integer) x.integer else 0;
}

fn str_of(v: ?json.Value) []const u8 {
    const x = v orelse return "";
    return if (x == .string) x.string else "";
}

// Location、Location[] 都认（definition 给哪种都行）
fn first_location(v: ?json.Value) ?json.Value {
    const x = v orelse return null;
    if (x == .array) return if (x.array.len > 0) x.array[0] else null;
    if (x == .object) return x;
    return null;
}

const KindName = struct {
    kind: i64,
    name: []const u8,
};

const kind_names = [_]KindName{
    .{ .kind = 12, .name = "fn" },     .{ .kind = 6, .name = "fn" },      .{ .kind = 8, .name = "field" },
    .{ .kind = 14, .name = "const" },  .{ .kind = 13, .name = "var" },    .{ .kind = 23, .name = "struct" },
    .{ .kind = 10, .name = "enum" },   .{ .kind = 22, .name = "member" }, .{ .kind = 11, .name = "interface" },
};

fn walk_symbols(out: *Lines, list: []json.Value, depth: u32) void {
    for (list) |s| {
        const line = int_of(field(field(s.get("selectionRange"), "start"), "line")) + 1;
        const kind = int_of(s.get("kind"));
        var kname: []const u8 = "";
        for (kind_names) |kn| {
            if (kn.kind == kind) kname = kn.name;
        }
        const pad = "                                        ";
        const indent = pad[0..#min(depth * 2, pad.len)];
        out.add($"{indent}{line}: {kname} {str_of(s.get("name"))}");
        if (s.get("children")) |kids| {
            if (kids == .array) walk_symbols(out, kids.array, depth + 1);
        }
    }
}

// ---------------------------------------------------------------- 测试

import builtin;
import std.core.testing;
import std.jsonrpc.framing;

const Seen = struct {
    id: i64,
    result: ?json.Value = null,
};

fn text_has(s: []const u8, part: []const u8) bool {
    if (part.len > s.len) return false;
    for (0..s.len - part.len + 1) |i| {
        if (mem.eql(s[i .. i + part.len], part)) return true;
    }
    return false;
}

test "selfhost 的 MCP 服务器：check / definition / references / symbols / types / rename 经 C 接口，explain 起 basalt" {
    const a = testing.allocator();
    const lib = try process.env_var(a, "BASALT_LIB");
    if (lib == null) return; // 不是 basalt test 起的：跳过
    mem.free(a, lib.?);
    var cc = try capi.Compiler.load(a);
    defer cc.deinit();
    var tools = try Tools.init(io.blocking(), a, &cc);
    defer tools.deinit();

    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const tmp = (try process.env_var(al, if (builtin.os == .windows) "TEMP" else "TMPDIR")) orelse try mem.dupe(al, u8, "/tmp");
    for (tmp) |*ch| {
        if (ch.* == '\\') ch.* = '/'; // 放进 JSON 的字符串里
    }
    const dir = try fmt.alloc_print(al, $"{tmp}/basalt-selfhost-mcp");
    var blk = io.blocking();
    blk.make_dir(dir) catch {}; // 已经有了也行
    const file = try fmt.alloc_print(al, $"{dir}/main.bsl");
    try io.write_file(io.blocking(), file, "const answer: u32 = 42;\n\npub fn main() void {\n    const x = answer + nope;\n    _ = x;\n}\n");
    const file2 = try fmt.alloc_print(al, $"{dir}/clean.bsl"); // 没有错的：types、rename 用
    try io.write_file(io.blocking(), file2, "const answer: u32 = 42;\n\npub fn main() void {\n    const y = answer + 1;\n    _ = y;\n}\n");
    const msgs = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"c\",\"version\":\"1\"}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{{\"name\":\"check\",\"arguments\":{{\"file\":\"{file}\"}}}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{{\"name\":\"definition\",\"arguments\":{{\"file\":\"{file}\",\"line\":4,\"name\":\"answer\"}}}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{{\"name\":\"references\",\"arguments\":{{\"file\":\"{file}\",\"line\":1,\"name\":\"answer\"}}}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{{\"name\":\"symbols\",\"arguments\":{{\"file\":\"{file}\"}}}}}}"),
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"explain\",\"arguments\":{\"code\":\"S001\"}}}",
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{{\"name\":\"definition\",\"arguments\":{{\"file\":\"{file}\",\"line\":4,\"name\":\"missing\"}}}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{{\"name\":\"types\",\"arguments\":{{\"file\":\"{file2}\",\"line\":4}}}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{{\"name\":\"rename\",\"arguments\":{{\"file\":\"{file2}\",\"line\":1,\"name\":\"answer\",\"new_name\":\"reply\",\"dry_run\":true}}}}}}"),
    };
    var input: List(u8) = .{};
    defer input.deinit(a);
    for (msgs) |m| {
        try input.append_slice(a, m);
        try input.push(a, '\n');
    }
    var src = io.BytesReader.init(input.items);
    var out: List(u8) = .{};
    defer out.deinit(a);
    var ow = io.ListWriter{ .list = &out, .a = a };
    var srv = mcp.Server.init(io.blocking(), a, src.reader(), ow.writer(), .{ .name = "basalt (selfhost)", .version = cc.version() });
    defer srv.deinit();
    try srv.run(&tools as mcp.Handler);

    var got: [12]?json.Value = undefined;
    for (&got) |*g| g.* = null;
    var back = io.BytesReader.init(out.items);
    var r = framing.Reader{ .r = back.reader() };
    defer r.deinit(a);
    while (try r.next(a, .newline)) |body| {
        const s = try json.parse(Seen, al, body, .{});
        got[s.id as usize] = s.result;
    }
    const check = text_of(got[2].?);
    try #expect(is_error(got[2].?) and text_has(check, "main.bsl:4:") and text_has(check, "error[S001]") and text_has(check, "nope"));
    const def = text_of(got[3].?);
    try #expect(text_has(def, "main.bsl:1:") and text_has(def, "const answer: u32 = 42;") and text_has(def, "u32"));
    const refs = text_of(got[4].?);
    try #expect(text_has(refs, "main.bsl:1:") and text_has(refs, "main.bsl:4:"));
    const syms = text_of(got[5].?);
    try #expect(text_has(syms, "1: const answer") and text_has(syms, "3: fn main"));
    try #expect(!is_error(got[6].?) and text_has(text_of(got[6].?), "Unknown name")); // basalt explain S001 的输出
    try #expect(is_error(got[7].?) and text_has(text_of(got[7].?), "no 'missing' on line 4"));
    try #expect(text_has(text_of(got[8].?), "4:     const y = answer + 1;") and text_has(text_of(got[8].?), "y: u32"));
    try #expect(text_has(text_of(got[9].?), "2 place(s) would change to 'reply'"));

    // 真改：再开一个会话跑不带 dry_run 的 rename，文件写回
    const done = mcp_rename_direct(&tools, al, file2);
    try #expect(text_has(done, "clean.bsl: 2 change(s)"));
    const after = try io.read_file(io.blocking(), al, file2);
    try #expect(text_has(after, "const reply: u32 = 42;") and text_has(after, "const y = reply + 1;"));
}

// 新开一个会话、经协议跑一次 rename（不是 dry_run），给回写出去的所有消息
fn mcp_rename_direct(tools: *Tools, al: mem.Allocator, file: []const u8) []const u8 {
    const msg = fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{{}},\"clientInfo\":{{\"name\":\"c\",\"version\":\"1\"}}}}}}\n{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{{\"name\":\"rename\",\"arguments\":{{\"file\":\"{file}\",\"line\":1,\"name\":\"answer\",\"new_name\":\"reply\"}}}}}}\n") catch return "";
    var src = io.BytesReader.init(msg);
    var out: List(u8) = .{};
    var ow = io.ListWriter{ .list = &out, .a = al };
    var srv = mcp.Server.init(io.blocking(), al, src.reader(), ow.writer(), .{ .name = "t", .version = "1" });
    defer srv.deinit();
    srv.run(tools as mcp.Handler) catch {};
    return out.to_owned_slice(al) catch "";
}

fn text_of(v: json.Value) []const u8 {
    const content = v.get("content") orelse return "";
    if (content != .array or content.array.len == 0) return "";
    const t = content.array[0].get("text") orelse return "";
    return if (t == .string) t.string else "";
}

fn is_error(v: json.Value) bool {
    const e = v.get("isError") orelse return false;
    return e == .boolean and e.boolean;
}
