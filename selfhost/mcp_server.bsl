//*
用 basalt 写的 basalt 的 MCP 服务器（给 AI 代理的工具）：工具的名字、描述、参数照 C++ 版的 compiler/daemon/mcp.cpp（tool_list 是从它的
tools/list 生成的），输出也一样（对照过：同样的调用两边回的文字一样；不一样的只有 run，见下）。
- check / definition / references / types / rename 经编译器的 C 接口（capi.bsl）的 bs_check、bs_declaration、bs_uses、bs_line_names、
  bs_rename_edits：给的是结构化的结果（1 起的行、按码点数的列、声明那一行……），这里只排成一行一条的文字；symbols 用 LSP 的大纲；
- build / run / test / explain / format / fix 起库旁边的 basalt 可执行文件，输出一行一行收（限时 120 s：编译加运行，到时间连它起的进程
  一起结束；C++ 版在进程里编、只给运行限时 30 s，标准输出和标准错误交错在一起——run 的描述照这里的实际写了）。
输出同 C++ 版：最多 200 行、24 KiB，多的说一声还有几行；出错的那一行加上去、结果标成 isError。
文件相对服务器的当前目录也行；显示时在当前目录下面的写成相对的。一次调用分析一次（以磁盘上的为准）；
调用并发地来，会话一把锁（C 接口的会话不能几个线程同时用），分析的结果各查各的。
*//

import std.core.io;
import std.core.io.process;
import std.core.mem;
import std.core.json;
import std.core.fmt;
import std.core.time;
import std.core.collections.List;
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
        var out = Lines{ .a = call.arena() };
        const n = call.name;
        if (n == "check") {
            self.check(call, &out);
        } else if (n == "definition" or n == "references") {
            self.lookup(call, &out);
        } else if (n == "symbols") {
            self.symbols(call, &out);
        } else if (n == "types") {
            self.types(call, &out);
        } else if (n == "rename") {
            self.rename(call, &out);
        } else {
            self.delegate(call, &out);
        }
        if (out.failed) call.fail(out.text()) else call.text(out.text());
    }

    // ------------------------------------------------------------ 经 C 接口的

    fn check(self: *Tools, call: *mcp.Call, out: *Lines) void {
        const args = call.args(FileArgs) orelse return;
        var o = self.open(call, out, args.file) orelse return;
        defer o.deinit();
        const a = call.arena();
        const v = parsed(a, o.an.check(a)) orelse {
                out.fail($"error: the compiler library gave no diagnostics");
                return;
            };
        for (list_of(v.get("items"))) |d| {
            const code = str_of(d.get("code"));
            const sev = str_of(d.get("severity"));
            if (code.len > 0) {
                out.add($"{self.where(a, d)}: {sev}[{code}]: {str_of(d.get("message"))}");
            } else {
                out.add($"{self.where(a, d)}: {sev}: {str_of(d.get("message"))}");
            }
            for (list_of(d.get("notes"))) |n| out.add($"  note: {self.where(a, n)}: {str_of(n.get("message"))}");
            for (list_of(d.get("fixes"))) |f| out.add($"  fix: {str_of(f)} (basalt fix applies it)");
        }
        if (list_of(v.get("items")).len == 0) out.add($"no problems in {self.shown(a, o.path)} and what it imports");
        out.failed = int_of(v.get("errors")) > 0;
    }

    // definition：声明的位置和它的说法、声明那一行、文档；references：声明（标出来）和每一处用到的地方
    fn lookup(self: *Tools, call: *mcp.Call, out: *Lines) void {
        const args = call.args(NameArgs) orelse return;
        var o = self.open(call, out, args.file) orelse return;
        defer o.deinit();
        const a = call.arena();
        const pos = self.name_or_fail(a, out, &o, args.line, args.name, args.column) orelse return;
        if (call.name == "definition") {
            const d = parsed(a, o.an.declaration(a, o.path, pos.line, pos.character)) orelse {
                out.fail($"error: '{args.name}' there isn't a name the checker resolved (a keyword, a field in an initializer, or code that isn't checked)");
                return;
            };
            out.add($"{self.where(a, d)}: {str_of(d.get("detail"))}");
            out.add($"    {str_of(d.get("source"))}");
            var rest = trim_end(str_of(d.get("doc")));
            while (rest.len > 0) { // 文档的每一行（同 C++ 版：去掉末尾的空白再按 \n 分）
                const cut = index_of(rest, '\n') orelse rest.len;
                out.add($"    | {rest[0..cut]}");
                rest = if (cut < rest.len) rest[cut + 1 ..] else rest[rest.len..];
            }
        } else {
            const u = parsed(a, o.an.uses(a, o.path, pos.line, pos.character)) orelse {
                out.fail($"error: '{args.name}' there isn't a name the checker resolved");
                return;
            };
            const d = u.get("declaration") orelse {
                out.fail($"error: '{args.name}' there isn't a name the checker resolved");
                return;
            };
            out.add($"{self.where(a, d)}: (declaration) {str_of(d.get("source"))}");
            const uses = list_of(u.get("uses"));
            for (uses) |x| out.add($"{self.where(a, x)}: {str_of(x.get("source"))}");
            if (uses.len == 0) out.add($"(no uses in {self.shown(a, o.path)} and what it imports)");
        }
    }

    fn symbols(self: *Tools, call: *mcp.Call, out: *Lines) void {
        const args = call.args(FileArgs) orelse return;
        var o = self.open(call, out, args.file) orelse return;
        defer o.deinit();
        const a = call.arena();
        if (parsed(a, o.an.document_symbols(a, o.path))) |v| walk_symbols(out, list_of(v), 0);
    }

    // 第 line～end_line 行（从 1 数，最多 100 行）：每行原样，下面是这行上推出来的类型和每个名字的说法（同一个只一次）
    fn types(self: *Tools, call: *mcp.Call, out: *Lines) void {
        const args = call.args(TypesArgs) orelse return;
        var o = self.open(call, out, args.file) orelse return;
        defer o.deinit();
        const a = call.arena();
        const lines = line_count(o.text);
        if (args.line < 1 or args.line > lines) {
            out.fail($"error: 'line' is outside the file");
            return;
        }
        const last = #min(#min(args.end_line orelse args.line, lines), args.line + 99);
        const v = parsed(a, o.an.line_names(a, o.path, args.line as i32, last as i32));
        const hints = list_of(field(v, "hints"));
        const refs = list_of(field(v, "refs"));
        var n = args.line;
        while (n <= last) : (n += 1) {
            out.add($"{n}: {line_of(o.text, n - 1) orelse ""}");
            var names = Joined{ .a = a };
            for (hints) |h| {
                if (int_of(h.get("line")) == n) names.add(str_of(h.get("text")));
            }
            for (refs) |r| {
                if (int_of(r.get("line")) == n) names.add(str_of(r.get("detail")));
            }
            if (names.text.items.len > 0) out.add($"    {names.text.items}");
        }
    }

    // 改名：一个名字和用到它的地方都改成 new_name（一个文件一段，列出每一处），写回文件；dry_run 只列出来
    fn rename(self: *Tools, call: *mcp.Call, out: *Lines) void {
        const args = call.args(RenameArgs) orelse return;
        var o = self.open(call, out, args.file) orelse return;
        defer o.deinit();
        const a = call.arena();
        const at = self.name_or_fail(a, out, &o, args.line, args.name, args.column) orelse return;
        const v = parsed(a, o.an.rename_edits(a, o.path, at.line, at.character, args.new_name)) orelse {
            out.fail($"error: the compiler library gave nothing");
            return;
        };
        if (v.get("error")) |why| {
            out.fail($"error: can't rename: {str_of(why)}");
            return;
        }
        const edits = list_of(v.get("edits"));
        var i: usize = 0;
        while (i < edits.len) {
            const path = str_of(edits[i].get("path"));
            var j = i;
            while (j < edits.len and str_of(edits[j].get("path")) == path) : (j += 1) out.add($"{self.where(a, edits[j])}: {str_of(edits[j].get("source"))}");
            if (!args.dry_run and !self.write_edits(a, path, edits[i..j])) out.fail($"error: can't write {self.shown(a, path)}");
            i = j;
        }
        if (args.dry_run) {
            out.add($"would rename {edits.len} place(s) to '{args.new_name}'");
        } else {
            out.add($"renamed {edits.len} place(s) to '{args.new_name}'");
        }
    }

    // 一个文件的改动（begin / end 是字节偏移）从后往前套上、写回；读写不了是 false
    fn write_edits(self: *Tools, a: mem.Allocator, path: []const u8, edits: []const json.Value) bool {
        const text = io.read_file(self.fs, a, path) catch return false;
        var order: List(usize) = .{}; // 按 begin 从大到小（插入排序：改名的地方不多）
        defer order.deinit(a);
        for (0..edits.len) |k| {
            order.push(a, k) catch return false;
            var m = order.items.len - 1;
            while (m > 0 and int_of(edits[order.items[m - 1]].get("begin")) < int_of(edits[order.items[m]].get("begin"))) : (m -= 1) {
                const t = order.items[m];
                order.items[m] = order.items[m - 1];
                order.items[m - 1] = t;
            }
        }
        var buf: List(u8) = .{};
        defer buf.deinit(a);
        buf.append_slice(a, text) catch return false;
        for (order.items) |k| {
            const b = int_of(edits[k].get("begin")) as usize;
            const e = int_of(edits[k].get("end")) as usize;
            if (b > e or e > buf.items.len) return false;
            buf.replace_range(a, b, e - b, str_of(edits[k].get("text"))) catch return false;
        }
        io.write_file(self.fs, path, buf.items) catch return false;
        return true;
    }

    // ------------------------------------------------------------ 起 basalt 的

    fn delegate(self: *Tools, call: *mcp.Call, out: *Lines) void {
        const args = call.args(RunArgs) orelse return;
        const a = call.arena();
        const n = call.name;
        var argv: List([]const u8) = .{};
        defer argv.deinit(a);
        argv.push(a, self.cc.exe) catch return;
        if (n == "explain") {
            argv.push(a, "explain") catch return;
            const code = args.code orelse {
                out.fail($"error: give 'code'");
                return;
            };
            argv.push(a, code) catch return;
        } else {
            const file = args.file orelse {
                out.fail($"error: give 'file'");
                return;
            };
            argv.push(a, if (n == "format") "fmt" else n) catch return;
            if ((n == "format" and args.check) or (n == "fix" and args.dry_run)) argv.push(a, "--check") catch return;
            argv.push(a, self.shown(a, file)) catch return; // 同 C++ 版：在当前目录下面的传相对的（子进程的当前目录一样），报错、panic 里的路径短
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
            out.fail($"error: can't start {self.cc.exe}: {#error_name(e)}");
            return;
        };
        defer r.deinit(a);
        out.raw(r.stdout);
        out.raw(r.stderr);
        if (r.timed_out) out.add($"(stopped after 120 s)");
        if (n == "run" or n == "test") out.add($"exit code {r.code}");
        if (out.count == 0) {
            const none: []const u8 = if (n == "format") (if (args.check) "formatted already" else "done") else if (n == "fix") "nothing to fix" else "done";
            out.add($"{none}");
        }
        // run 的退出码是程序自己的（结果的一部分）；别的不是 0 就是没做成
        out.failed = r.timed_out or (r.code != 0 and n != "run" and !(n == "format" and args.check));
    }

    // ------------------------------------------------------------ 路径和分析

    // 把 file 当入口查一遍；读不了时记下出错、给 null
    fn open(self: *Tools, call: *mcp.Call, out: *Lines, file: []const u8) ?Opened {
        const a = call.arena();
        const path = self.absolute(a, file) catch return null;
        const text = io.read_file(self.fs, a, path) catch {
            out.fail($"error: can't read {self.shown(a, path)}");
            return null;
        };
        var g = self.lock.lock(self.fs);
        defer g.deinit();
        const an = self.session.analyze(a, path) catch {
            out.fail($"error: out of memory");
            return null;
        };
        return .{ .path = path, .text = text, .an = an };
    }

    // 第 line 行（从 1 数）上叫 name 的名字在 LSP 里的位置；不对时记下出错（同 C++ 版的说法）、给 null
    fn name_or_fail(self: *const Tools, a: mem.Allocator, out: *Lines, o: *const Opened, line: i64, name: []const u8, column: ?i64) ?At {
        if (line < 1 or line > line_count(o.text) or name.len == 0) {
            out.fail($"error: give 'line' (1-based, inside the file) and 'name'");
            return null;
        }
        return name_at(o.text, line, name, column) orelse {
            out.fail($"error: no '{name}' on line {line} of {self.shown(a, o.path)}");
            return null;
        };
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

    // 路径:行:列；v 是 C 接口给的 {path, line, column}（1 起、列按码点）
    fn where(self: *const Tools, a: mem.Allocator, v: json.Value) []const u8 {
        const path = str_of(v.get("path"));
        return fmt.alloc_print(a, $"{self.shown(a, path)}:{int_of(v.get("line"))}:{int_of(v.get("column"))}") catch path;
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

// 一行一行攒的输出（从调用的 arena 分配）；同 C++ 版：最多 200 行、24 KiB，多的只数着，最后说一声
const Lines = struct {
    a: mem.Allocator,
    buf: List(u8) = .{},
    count: u32 = 0,
    dropped: u32 = 0,
    failed: bool = false, // 结果标成 isError

    const max_lines: u32 = 200;
    const max_bytes: usize = 24 * 1024;

    // 一行：out.add($"…")（插值贴进调用处、直接写进缓冲）
    inline fn add(self: *Lines, s: fmt.Interp) void {
        if (!self.room()) return;
        #write(self as io.Writer, s) catch {};
        self.end_line();
    }

    // 出错：这一行加上去，结果标成 isError
    inline fn fail(self: *Lines, s: fmt.Interp) void {
        self.failed = true;
        if (!self.room()) return;
        #write(self as io.Writer, s) catch {};
        self.end_line();
    }

    // 还能再加一行；满了只数着
    fn room(self: *Lines) bool {
        if (self.count < max_lines and self.buf.items.len < max_bytes) return true;
        self.dropped += 1;
        return false;
    }

    fn end_line(self: *Lines) void {
        self.buf.push(self.a, '\n') catch {};
        self.count += 1;
    }

    fn write(self: *Lines, bytes: []const u8) io.Error!void {
        self.buf.append_slice(self.a, bytes) catch return error.out_of_memory;
    }

    // 一段原样的输出（子进程的）：一行一行加（去掉末尾的 \r），整段末尾的空白不要
    fn raw(self: *Lines, s: []const u8) void {
        var rest = trim_end(s);
        while (rest.len > 0) {
            const cut = index_of(rest, '\n') orelse rest.len;
            var l = rest[0..cut];
            if (l.len > 0 and l[l.len - 1] == '\r') l = l[0 .. l.len - 1];
            self.add($"{l}");
            rest = if (cut < rest.len) rest[cut + 1 ..] else rest[rest.len..];
        }
    }

    fn text(self: *Lines) []const u8 {
        if (self.dropped > 0) { // 不受上限管：一定加上
            const note = fmt.alloc_print(self.a, $"… {self.dropped} more line(s) not shown: narrow the request (a smaller line range, one file)\n") catch "";
            self.buf.append_slice(self.a, note) catch {};
            self.dropped = 0;
        }
        var s = self.buf.items;
        while (s.len > 0 and s[s.len - 1] == '\n') s = s[0 .. s.len - 1];
        return s;
    }
};

// 一行上的名字并成 "a; b"，同一个只一次（同 C++ 版：空的也算见过、不加分隔）
const Joined = struct {
    a: mem.Allocator,
    seen: List([]const u8) = .{},
    text: List(u8) = .{},

    fn add(self: *Joined, s: []const u8) void {
        for (self.seen.items) |x| {
            if (x == s) return;
        }
        self.seen.push(self.a, s) catch return;
        if (self.text.items.len > 0) self.text.append_slice(self.a, "; ") catch return;
        self.text.append_slice(self.a, s) catch return;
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

// 照 C++ 版的 tools/list 生成（描述、JSON Schema 一字不差；run 的描述照这里的实际）
const tool_list = [_]mcp.protocol.Tool{
    .{ .name = "check", .description = "Check a basalt file and what it imports: one line per diagnostic, file:line:col: error[CODE]: message (notes and machine fixes under it).", .input_schema = .{ .text =
        \\{"properties":{"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"}},"required":["file"],"type":"object"}
    } },
    .{ .name = "types", .description = "Print lines of a file with the type of every name on each line, and the inferred type of variables written without one.", .input_schema = .{ .text =
        \\{"properties":{"end_line":{"description":"Last line (default: line; at most 100 lines)","type":"integer"},"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"},"line":{"description":"First 1-based line","type":"integer"}},"required":["file","line"],"type":"object"}
    } },
    .{ .name = "definition", .description = "Where a name on a given line is declared, with its type, the declaration's source line and its doc comment (the comment right above it: text, @param, @return, @error).", .input_schema = .{ .text =
        \\{"properties":{"column":{"description":"Optional 1-based column, to pick one of several uses of the name on the line","type":"integer"},"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"},"line":{"description":"1-based line","type":"integer"},"name":{"description":"The name on that line","type":"string"}},"required":["file","line","name"],"type":"object"}
    } },
    .{ .name = "references", .description = "Every use of the declaration that a name on a given line refers to (in the file and the files it imports).", .input_schema = .{ .text =
        \\{"properties":{"column":{"description":"Optional 1-based column, to pick one of several uses of the name on the line","type":"integer"},"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"},"line":{"description":"1-based line","type":"integer"},"name":{"description":"The name on that line","type":"string"}},"required":["file","line","name"],"type":"object"}
    } },
    .{ .name = "symbols", .description = "The declarations of a file with their kinds; members of structs, enums and unions indented.", .input_schema = .{ .text =
        \\{"properties":{"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"}},"required":["file"],"type":"object"}
    } },
    .{ .name = "rename", .description = "Rename a local, parameter, function, method, global, type, field, enum member or union variant (the name on a given line) together with every use in its package, and write the files; dry_run lists the places only. Refused: names in std or a downloaded package, interface methods, modules, and pub names in a file outside any package.", .input_schema = .{ .text =
        \\{"properties":{"column":{"description":"Optional 1-based column, to pick one of several uses of the name on the line","type":"integer"},"dry_run":{"type":"boolean"},"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"},"line":{"description":"1-based line","type":"integer"},"name":{"description":"The name on that line","type":"string"},"new_name":{"type":"string"}},"required":["file","line","name","new_name"],"type":"object"}
    } },
    .{ .name = "build", .description = "Build a program (the file has pub fn main) into basalt-out/; its diagnostics if it doesn't compile.", .input_schema = .{ .text =
        \\{"properties":{"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"},"release":{"description":"Optimize","type":"boolean"}},"required":["file"],"type":"object"}
    } },
    .{ .name = "run", .description = "Build and run a program: its output (stdout, then stderr) and exit code; 120 s timeout for building and running. A panic prints 'panic: …' and a stack trace.", .input_schema = .{ .text =
        \\{"properties":{"args":{"description":"Arguments for the program","items":{"type":"string"},"type":"array"},"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"},"release":{"type":"boolean"}},"required":["file"],"type":"object"}
    } },
    .{ .name = "test", .description = "Build and run the test blocks of a file: one line per test ('ok   NAME' / 'FAIL NAME  (file:line)' with the failed #expect and its values above it), a summary and the exit code.", .input_schema = .{ .text =
        \\{"properties":{"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"},"filter":{"description":"Only tests whose name contains this (or any of these)","items":{"type":"string"},"type":["string","array"]},"release":{"type":"boolean"}},"required":["file"],"type":"object"}
    } },
    .{ .name = "explain", .description = "What an error code (S021, L004, P001, B002, C001…) means, with examples.", .input_schema = .{ .text =
        \\{"properties":{"code":{"type":"string"}},"required":["code"],"type":"object"}
    } },
    .{ .name = "format", .description = "Format a .bsl file in basalt's one format (whitespace only); check lists whether it would change instead of writing.", .input_schema = .{ .text =
        \\{"properties":{"check":{"type":"boolean"},"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"}},"required":["file"],"type":"object"}
    } },
    .{ .name = "fix", .description = "Apply the machine fixes the diagnostics carry (unused imports, unused locals, unused results) to the file's package; dry_run lists them.", .input_schema = .{ .text =
        \\{"properties":{"dry_run":{"type":"boolean"},"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"}},"required":["file"],"type":"object"}
    } },
};

// ---------------------------------------------------------------- 小工具

// 文字里第 line 行（从 1 数）上叫 name 的那个名字（整个词）在 LSP 里的位置（行从 0 数、列是 UTF-16 码元）；
// 给了 column（从 1 数、按码点，同 C++ 版）时挑离它最近的
const At = struct {
    line: i32,
    character: i32,
};

fn name_at(text: []const u8, line: i64, name: []const u8, column: ?i64) ?At {
    const l = line_of(text, line - 1) orelse return null;
    var best: ?usize = null;
    var i: usize = 0;
    while (i + name.len <= l.len) : (i += 1) {
        if (!mem.eql(l[i .. i + name.len], name)) continue;
        const whole = (i == 0 or !ident(l[i - 1])) and (i + name.len == l.len or !ident(l[i + name.len]));
        if (!whole) continue;
        const col = column orelse {
            best = i;
            break;
        };
        if (best) |b| {
            if (abs_diff(code_points(l[0..i]) + 1, col) < abs_diff(code_points(l[0..b]) + 1, col)) best = i;
        } else {
            best = i;
        }
    }
    const b = best orelse return null;
    return .{ .line = (line - 1) as i32, .character = utf16_len(l[0..b]) as i32 };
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
    const end = at + (index_of(text[at..], '\n') orelse text.len - at);
    const s = text[at..end];
    return if (s.len > 0 and s[s.len - 1] == '\r') s[0 .. s.len - 1] else s;
}

// 有几行（同编译器的 SourceFile：换行的个数加一）
fn line_count(text: []const u8) i64 {
    var n: i64 = 1;
    for (text) |c| {
        if (c == '\n') n += 1;
    }
    return n;
}

fn ident(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
}

fn abs_diff(x: i64, y: i64) i64 {
    return if (x > y) x - y else y - x;
}

// UTF-8 的一段有几个码点 / 按 UTF-16 算有几个码元（四字节的算两个）
fn code_points(s: []const u8) i64 {
    var n: i64 = 0;
    for (s) |c| {
        if ((c & 0xC0) != 0x80) n += 1;
    }
    return n;
}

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

fn trim_end(s: []const u8) []const u8 {
    var e = s.len;
    while (e > 0 and (s[e - 1] == ' ' or s[e - 1] == '\t' or s[e - 1] == '\r' or s[e - 1] == '\n')) e -= 1;
    return s[0..e];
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

// C 接口给的 JSON（出错、不是 JSON、null 都当没有）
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

// 数组的元素；不是数组是空的
fn list_of(v: ?json.Value) []const json.Value {
    const x = v orelse return &.{};
    return if (x == .array) x.array else &.{};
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

fn walk_symbols(out: *Lines, list: []const json.Value, depth: u32) void {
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
        walk_symbols(out, list_of(s.get("children")), depth + 1);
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

test "selfhost 的 MCP 服务器：check / definition / references / symbols / types / rename 经 C 接口（输出同 C++ 版），explain 起 basalt" {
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
    try #expect(text_has(text_of(got[9].?), "would rename 2 place(s) to 'reply'") and text_has(text_of(got[9].?), "clean.bsl:1:7: const answer: u32 = 42;"));

    // 真改：再开一个会话跑不带 dry_run 的 rename，文件写回
    const done = mcp_rename_direct(&tools, al, file2);
    try #expect(text_has(done, "renamed 2 place(s) to 'reply'"));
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
