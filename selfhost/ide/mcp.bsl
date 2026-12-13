//*
用 basalt 写的 basalt 的 MCP 服务器（给 AI 代理的工具）：工具的名字、描述、参数照 C++ 版的 compiler/daemon/mcp.cpp（tool_list 是从它的
tools/list 生成的），输出也一样（对照过：同样的调用两边回的文字一样；不一样的只有 run，见下）。
- check / definition / references / symbols / types / rename 查 basalt 写的分析（analysis.bsl、queries.bsl），排成一行一条的文字
  （行从 1 数、列按码点数，同 C++ 版）；
- build / run / test / explain / format / fix 起这个程序自己（basalt-selfhost 的同名命令），输出一行一行收（限时 120 s：编译加运行，
  到时间连它起的进程一起结束；C++ 版在进程里编、只给运行限时 30 s，标准输出和标准错误交错在一起——run 的描述照这里的实际写了）。
输出同 C++ 版：最多 200 行、24 KiB，多的说一声还有几行；出错的那一行加上去、结果标成 isError。
文件相对服务器的当前目录也行；显示时在当前目录下面的写成相对的。一次调用分析一次（以磁盘上的为准）；调用并发地来，各分析各的。
*//

import std.core.io;
import std.core.io.process;
import std.core.mem;
import std.core.json;
import std.core.fmt;
import std.core.time;
import std.core.collections.List;
import std.mcp;
import std.lsp.protocol;
import ..sema.checker.{Span};
import .analysis;
import .queries;

pub const Tools = struct {
    a: mem.Allocator,
    fs: io.Io,
    exe: []const u8, // build / run / … 起的程序（默认是这个程序自己）
    cwd: []u8, // 分隔符换成了 /

    pub fn init(fs: io.Io, a: mem.Allocator) mem.Error!Tools {
        const dir = process.cwd(a) catch return error.out_of_memory;
        errdefer mem.free(a, dir);
        for (dir) |*ch| {
            if (ch.* == '\\') ch.* = '/';
        }
        const self_exe = (process.exe_path(a) catch null) orelse try mem.dupe(a, u8, "basalt-selfhost");
        return .{ .a, .fs, .exe = self_exe, .cwd = dir };
    }

    pub fn deinit(self: *Tools) void {
        mem.free(self.a, self.cwd);
        mem.free(self.a, self.exe);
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

    // ------------------------------------------------------------ 查分析的

    fn check(self: *Tools, call: *mcp.Call, out: *Lines) void {
        const args = call.args(FileArgs) orelse return;
        var o = self.open(call, out, args.file) orelse return;
        defer o.deinit();
        const a = call.arena();
        const an = o.an;
        var count: usize = 0;
        var errors: usize = 0;
        for (an.prog.diags.items) |d| { // 装模块时报的（语法错、import 找不到）都是错误
            count += 1;
            errors += 1;
            out.add($"{self.where_file(a, an, d.file, d.begin)}: error[{d.code}]: {d.message}");
            if (d.fix) |f| out.add($"  fix: {f.title} (basalt fix applies it)");
        }
        for (an.w.diags.items) |*d| {
            if (d.severity == .note or !an.known(d.span)) continue;
            count += 1;
            const sev: []const u8 = switch (d.severity) {
                .error_ => "error",
                .hint => "hint",
                else => "warning",
            };
            if (d.severity == .error_) errors += 1;
            if (d.code.len > 0) {
                out.add($"{self.where(a, an, d.span)}: {sev}[{d.code}]: {d.message}");
            } else {
                out.add($"{self.where(a, an, d.span)}: {sev}: {d.message}");
            }
            for (d.notes.items) |n| {
                if (an.known(n.span)) out.add($"  note: {self.where(a, an, n.span)}: {n.message}");
            }
            for (d.fixes.items) |f| out.add($"  fix: {f.title} (basalt fix applies it)");
        }
        if (count == 0) out.add($"no problems in {self.shown(a, o.path)} and what it imports");
        out.failed = errors > 0;
    }

    // definition：声明的位置和它的说法、声明那一行、文档；references：声明（标出来）和每一处用到的地方
    fn lookup(self: *Tools, call: *mcp.Call, out: *Lines) void {
        const args = call.args(NameArgs) orelse return;
        var o = self.open(call, out, args.file) orelse return;
        defer o.deinit();
        const a = call.arena();
        const an = o.an;
        const at = self.name_or_fail(a, out, &o, args.line, args.name, args.column) orelse return;
        if (call.name == "definition") {
            const decl = queries.decl_at(an, o.unit, at) orelse {
                out.fail($"error: '{args.name}' there isn't a name the checker resolved (a keyword, a field in an initializer, or code that isn't checked)");
                return;
            };
            const r = queries.ref_at(an, o.unit, at);
            var detail: []const u8 = if (r) |x| x.detail else "";
            for (an.index.refs.items) |x| { // 在声明上：拿用到它的那些里的说法
                if (detail.len == 0 and x.decl.unit == decl.unit and x.decl.begin == decl.begin) detail = x.detail;
            }
            var b = at; // 光标上的名字（文档里按名字找 @param 这些）
            var e = at;
            while (b > 0 and ident(o.text[b - 1])) b -= 1;
            while (e < o.text.len and ident(o.text[e])) e += 1;
            out.add($"{self.where(a, an, decl)}: {detail}");
            out.add($"    {trimmed_line(an, decl)}");
            var rest = trim_end(queries.doc_of(an, a, decl, if (r) |x| x.kind else .function, o.text[b..e]));
            while (rest.len > 0) { // 文档的每一行（同 C++ 版：去掉末尾的空白再按 \n 分）
                const cut_at = index_of(rest, '\n') orelse rest.len;
                out.add($"    | {rest[0..cut_at]}");
                rest = if (cut_at < rest.len) rest[cut_at + 1 ..] else rest[rest.len..];
            }
        } else {
            const decl = queries.decl_at(an, o.unit, at) orelse {
                out.fail($"error: '{args.name}' there isn't a name the checker resolved");
                return;
            };
            out.add($"{self.where(a, an, decl)}: (declaration) {trimmed_line(an, decl)}");
            const uses = queries.uses_of(an, a, decl, true)[1..]; // 第一个是声明自己
            for (uses) |x| out.add($"{self.where(a, an, x)}: {trimmed_line(an, x)}");
            if (uses.len == 0) out.add($"(no uses in {self.shown(a, o.path)} and what it imports)");
        }
    }

    fn symbols(self: *Tools, call: *mcp.Call, out: *Lines) void {
        const args = call.args(FileArgs) orelse return;
        var o = self.open(call, out, args.file) orelse return;
        defer o.deinit();
        walk_symbols(out, queries.document_symbols(o.an, call.arena(), o.unit, .utf16), 0);
    }

    // 第 line～end_line 行（从 1 数，最多 100 行）：每行原样，下面是这行上推出来的类型和每个名字的说法（同一个只一次）
    fn types(self: *Tools, call: *mcp.Call, out: *Lines) void {
        const args = call.args(TypesArgs) orelse return;
        var o = self.open(call, out, args.file) orelse return;
        defer o.deinit();
        const a = call.arena();
        const an = o.an;
        const lines = line_count(o.text);
        if (args.line < 1 or args.line > lines) {
            out.fail($"error: 'line' is outside the file");
            return;
        }
        const last = #min(#min(args.end_line orelse args.line, lines), args.line + 99);
        const line_of_off: Fn(u32) i64 = |off| (an.position(o.unit, off, .utf8).line as i64) + 1;
        var n = args.line;
        while (n <= last) : (n += 1) {
            out.add($"{n}: {line_of(o.text, n - 1) orelse ""}");
            var names = Joined{ .a };
            for (an.index.hints.items) |h| { // 没写类型的变量、捕获推出来的：名字接上 ": T"
                if (h.at.unit != o.unit or line_of_off(h.at.begin) != n) continue;
                var b = h.at.begin;
                while (b > 0 and ident(o.text[b - 1])) b -= 1;
                names.add(fmt.alloc_print(a, $"{o.text[b..h.at.begin]}{h.label}") catch continue);
            }
            for (an.index.refs.items) |r| {
                if (r.use.unit == o.unit and line_of_off(r.use.begin) == n) names.add(r.detail);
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
        const an = o.an;
        const at = self.name_or_fail(a, out, &o, args.line, args.name, args.column) orelse return;
        const edits = switch (queries.rename_edits(an, a, o.unit, at, args.new_name)) {
            .why => |why| {
                out.fail($"error: can't rename: {why}");
                return;
            },
            .edits => |x| x,
        };
        // 按文件分好（文件按装进来的先后）
        for (0..an.unit_count()) |u| {
            var mine: List(queries.RenameEdit) = .{};
            defer mine.deinit(a);
            for (edits) |e| {
                if (e.at.unit == u) mine.push(a, e) catch return;
            }
            if (mine.items.len == 0) continue;
            for (mine.items) |e| out.add($"{self.where(a, an, e.at)}: {trimmed_line(an, e.at)}");
            const path = an.path_of(u as u32);
            if (!args.dry_run and !self.write_edits(a, path, mine.items)) out.fail($"error: can't write {self.shown(a, path)}");
        }
        if (args.dry_run) {
            out.add($"would rename {edits.len} place(s) to '{args.new_name}'");
        } else {
            out.add($"renamed {edits.len} place(s) to '{args.new_name}'");
        }
    }

    // 一个文件的改动（字节偏移）从后往前套上、写回；读写不了是 false
    fn write_edits(self: *Tools, a: mem.Allocator, path: []const u8, edits: []const queries.RenameEdit) bool {
        const text = io.read_file(self.fs, a, path) catch return false;
        var order: List(usize) = .{}; // 按 begin 从大到小（插入排序：改名的地方不多）
        defer order.deinit(a);
        for (0..edits.len) |k| {
            order.push(a, k) catch return false;
            var m = order.items.len - 1;
            while (m > 0 and edits[order.items[m - 1]].at.begin < edits[order.items[m]].at.begin) : (m -= 1) {
                const t = order.items[m];
                order.items[m] = order.items[m - 1];
                order.items[m - 1] = t;
            }
        }
        var buf: List(u8) = .{};
        defer buf.deinit(a);
        buf.append_slice(a, text) catch return false;
        for (order.items) |k| {
            const b = edits[k].at.begin as usize;
            const e = edits[k].at.end as usize;
            if (b > e or e > buf.items.len) return false;
            buf.replace_range(a, b, e - b, edits[k].text) catch return false;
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
        argv.push(a, self.exe) catch return;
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
            out.fail($"error: can't start {self.exe}: {#error_name(e)}");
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
        var s = analysis.Session.init(self.a);
        defer s.deinit();
        const an = s.analyze(path) catch {
            out.fail($"error: out of memory");
            return null;
        };
        const unit = an.unit_of(a, path) orelse {
            an.destroy();
            out.fail($"error: can't load {self.shown(a, path)}");
            return null;
        };
        return .{ .path, .text, .an, .unit };
    }

    // 第 line 行（从 1 数）上叫 name 的名字的字节偏移；不对时记下出错（同 C++ 版的说法）、给 null
    fn name_or_fail(self: *const Tools, a: mem.Allocator, out: *Lines, o: *const Opened, line: i64, name: []const u8, column: ?i64) ?u32 {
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

    // 路径:行:列（行从 1 数、列按码点从 1 数）
    fn where(self: *const Tools, a: mem.Allocator, an: *const analysis.Analysis, sp: Span) []const u8 {
        const t = an.text_of(sp.unit);
        const line = an.position(sp.unit, sp.begin, .utf8).line;
        const start = t.lines[line] as usize;
        const col = code_points(t.bytes[start..#min(sp.begin as usize, t.bytes.len)]) + 1;
        return fmt.alloc_print(a, $"{self.shown(a, an.path_of(sp.unit))}:{line + 1}:{col}") catch "";
    }

    // 装模块时报的：文件是显示的路径（是模块的按它的文字算行列，不是的从磁盘读）
    fn where_file(self: *const Tools, a: mem.Allocator, an: *const analysis.Analysis, file: []const u8, begin: u32) []const u8 {
        for (an.prog.units.items, 0..) |u, i| {
            if (u.path == file) return self.where (a, an, .{ .unit = i as u32, .begin, .end = begin });
        }
        const text = io.read_file(self.fs, a, file) catch "";
        var line: i64 = 1;
        var start: usize = 0;
        for (text[0..#min(begin as usize, text.len)], 0..) |c, k| {
            if (c == '\n') {
                line += 1;
                start = k + 1;
            }
        }
        const col = code_points(text[start..#min(begin as usize, text.len)]) + 1;
        return fmt.alloc_print(a, $"{self.shown(a, file)}:{line}:{col}") catch file;
    }
};

// 声明 / 用到的地方所在的那一行，去掉两头的空白
fn trimmed_line(an: *const analysis.Analysis, sp: Span) []const u8 {
    const t = an.text_of(sp.unit);
    const line = an.position(sp.unit, sp.begin, .utf8).line as usize;
    const start = t.lines[line] as usize;
    const end = if (line + 1 < t.lines.len) t.lines[line + 1] as usize else t.bytes.len;
    return t.bytes[start..end].trim();
}

// 一次分析：入口的路径、磁盘上的文字、分析和入口的模块
const Opened = struct {
    path: []u8,
    text: []u8,
    an: *analysis.Analysis,
    unit: u32,

    fn deinit(self: *Opened) void {
        self.an.destroy();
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
        if (self.count >= max_lines or self.buf.items.len >= max_bytes) {
            self.dropped += 1;
            return;
        }
        #write(self as io.Writer, s) catch {};
        self.buf.push(self.a, '\n') catch {};
        self.count += 1;
    }

    // 出错：这一行加上去，结果标成 isError
    inline fn fail(self: *Lines, s: fmt.Interp) void {
        self.failed = true;
        self.add(s);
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
fn name_at(text: []const u8, line: i64, name: []const u8, column: ?i64) ?u32 {
    const l = line_of(text, line - 1) orelse return null;
    var best: ?usize = null;
    var i: usize = 0;
    while (i + name.len <= l.len) : (i += 1) {
        if (l[i .. i + name.len] != name) continue;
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
    return (#int_from_ptr(l.ptr) - #int_from_ptr(text.ptr) + b) as u32; // l 是 text 的一段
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

fn kind_name(k: protocol.SymbolKind) []const u8 {
    return switch (k) {
        .function, .method => "fn",
        .field => "field",
        .constant => "const",
        .variable => "var",
        .struct_ => "struct",
        .enum_ => "enum",
        .enum_member => "member",
        .interface_ => "interface",
        else => "",
    };
}

fn walk_symbols(out: *Lines, list: []const protocol.DocumentSymbol, depth: u32) void {
    for (list) |sym| {
        const pad = "                                        ";
        const indent = pad[0..#min(depth * 2, pad.len)];
        out.add($"{indent}{sym.selection_range.start.line + 1}: {kind_name(sym.kind)} {sym.name}");
        if (sym.children) |kids| walk_symbols(out, kids, depth + 1);
    }
}

// ---------------------------------------------------------------- 测试

import builtin;
import std.core.testing;
import std.jsonrpc.framing;
import ..load;

const Seen = struct {
    id: i64,
    result: ?json.Value = null,
};

fn text_has(s: []const u8, part: []const u8) bool {
    if (part.len > s.len) return false;
    for (0 .. s.len - part.len + 1) |i| {
        if (s[i .. i + part.len] == part) return true;
    }
    return false;
}

test "selfhost 的 MCP 服务器：check / definition / references / symbols / types / rename 查分析（输出同 C++ 版），explain 起 basalt" {
    const a = testing.allocator();
    var tools = try Tools.init(io.blocking(), a);
    defer tools.deinit();
    // 测试程序自己没有 explain 这些命令：起编译器库旁边的 basalt（basalt test 起的时候有 BASALT_LIB）
    const lib = try process.env_var(a, "BASALT_LIB");
    defer if (lib) |x| mem.free(a, x);
    if (lib) |x| {
        mem.free(a, tools.exe);
        tools.exe = try fmt.alloc_print(a, $"{load.dir_of(x)}basalt{if (builtin.os == .windows) ".exe" else ""}"); // 归 tools（deinit 放）
    }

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
    var ow = io.ListWriter{ .list = &out, .a };
    var srv = mcp.Server.init(io.blocking(), a, src.reader(), ow.writer(), .{ .name = "basalt (selfhost)", .version = "test" });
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
    if (lib != null) try #expect(!is_error(got[6].?) and text_has(text_of(got[6].?), "Unknown name")); // basalt explain S001 的输出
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
