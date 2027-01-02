//*
给 AI 代理的工具：MCP 服务器（basalt mcp）和同样的命令行（basalt def / refs / types / symbols / rename / actions / complete，见文件末尾的 cli；
用户 2026-12-14 要的：编辑、重构、类型、LSP 这些也有命令行，代理直接调）。两边是同一套实现：类型化的实参进、一行一行的文字出。
工具的名字、描述、参数在 tool_list。
- check / definition / references / symbols / types / rename 查 basalt 写的分析（analysis.bsl、queries.bsl），排成一行一条的文字
  （行从 1 数、列按码点数）；actions 列出一段上的快速修复和重构（同编辑器的灯泡）、apply 给编号就套上写回，complete 是光标处的补全；
- build / run / test / explain / format / fix 起这个程序自己（basalt 的同名命令），输出一行一行收（限时 120 s：编译加运行，
  到时间连它起的进程一起结束）。
- debug_start / debug_step / debug_eval / debug_view / debug_breakpoints / debug_stop：basalt 自己的调试器（mcp_debug.bsl，会话在专用线程里）；
- read / edit / grep：按声明读、按文本改、按文本找（mcp_files.bsl；symbols 的大纲也在那边，从语法树上来、不查类型）；
- check / symbols 收 files 一次几个文件，definition / references 收 at 一次答同一个文件里的几个位置（只分析一次）。
输出最多 200 行、24 KiB，多的说一声还有几行；出错的那一行加上去、结果标成 isError。
文件相对服务器的当前目录也行；显示时在当前目录下面的写成相对的。一次调用分析一次（以磁盘上的为准）；调用并发地来，各分析各的。
*//

import std.io;
import std.io.process;
import std.core.mem;
import std.core.text.ascii;
import std.core.json;
import std.core.fmt;
import std.core.time;
import std.core.seq;
import std.core.text.{LineIndex, Edits, clip, matches_words, at_word};
import std.core.collections.{HashMap, List, RawList, Set};
import std.mcp;
import std.thread.sync;
import basalt.front.checker.{Said, Span};
import basalt.front.code_index;
import basalt.front.load;
import basalt.front.phrasebook;
import basalt.front.whereabouts;
import basalt.front.types;
import basalt.driver.docgen;
import basalt.driver.workspace;
import ..analysis;
import ..queries;
import ..completion;
import ..dependents.{Dependents, Target};
import ..importing.{Outlines};
import .mcp_debug.{Debug};

const keep_live = 2;

// 找引用时最多再查几个用到它的包（一个包一份分析，几秒）；改名要改全，不设上限
const max_dependents = 6;
const all_dependents: usize = 1 << 30;

// 一个文件里的改动（改名在别的包里的那些：算好了一起写）
const FileEdits = struct { path: []const u8, edits: []const queries.RenameEdit };

// 查了用到它的哪几个包、哪几个没查，说一声
fn say_looked(a: mem.Allocator, deps: *const Dependents, out: *Lines) void {
    if (deps.found.items.len != 0) {
        const names = mem.alloc(a, []const u8, deps.found.items.len);
        for *n, x in names, deps.found.items { n.* = x.name; }
        out.add($"(also looked in the workspace's packages that use it and mention '{deps.name}': {join(a, names)})");
    }
    if (deps.skipped.items.len != 0)
        out.add($"(not looked in, over the limit of {deps.limit} packages: {join(a, deps.skipped.items)})");
}

// 上几次调用查完的分析（至多 keep_live 份）：下次跟上磁盘上的改动接着用，不每次从头查。MCP 服务器的 Tools 自己一份；
// 命令行的是整个进程一份（process_live）：在常驻进程里一条命令查完的，下一条接着用，单独跑的进程退出时就没了
pub const Live = struct {
    lock: sync.Mutex = .{},
    items: RawList(*analysis.Analysis) = .{},
    home: []const u8 = "", // 查它们时的 BASALT_HOME：换了就是另一份 std，都不能接着用

    pub fn drop(self: *Live, a: mem.Allocator) void {
        var g = self.lock.lock();
        defer g.deinit();
        for an in self.items.items { an.release(); }
        self.items.deinit(a);
        self.items = .{};
        if (self.home.len != 0) mem.free(a, self.home);
        self.home = "";
    }
};

var process_live: Live = .{};

/// 常驻进程退出前：放掉命令行留着的分析
pub fn drop_live(a: mem.Allocator) void {
    process_live.drop(a);
}

pub const Tools = struct {
    a: mem.Allocator,
    fs: io.Io,
    exe: []const u8, // build / run / … 起的程序（默认是这个程序自己）
    cwd: []u8, // 分隔符换成了 /
    own: Live = .{},
    shared: ?*Live = null, // 命令行：用整个进程的那份（cli 设的）
    debug: *Debug, // debug_* 工具的会话（自己的线程；mcp_debug.bsl）
    outlines: Outlines, // 没读进来的文件里有哪些名字（actions 的“加上 import”）

    pub fn init(fs: io.Io, a: mem.Allocator) !Tools {
        const dir = process.cwd(a) catch return error.out_of_memory;
        for *ch in dir {
            if (ch.* == '\\') ch.* = '/';
        }
        const self_exe = (process.exe_path(a) catch null) ?? (mem.dupe(a, u8, "basalt"));
        const debug = mem.create(a, Debug);
        debug.* = Debug.init(a, self_exe, dir);
        return .{ .a, .fs, .exe = self_exe, .cwd = dir, .debug, .outlines = .{ .a } };
    }

    pub fn deinit(self: *Tools) void {
        self.own.drop(self.a);
        self.outlines.deinit();
        self.debug.deinit();
        mem.destroy(self.a, self.debug);
        mem.free(self.a, self.cwd);
        mem.free(self.a, self.exe);
    }

    // ------------------------------------------------------------ mcp.Handler

    pub fn tools(self: *Tools) []const mcp.protocol.Tool {
        _ = self;
        return &tool_list;
    }

    pub fn call_tool(self: *Tools, call: *mcp.Call) void {
        const a = call.arena();
        var out = Lines{ .a };
        self.run(a, call.name, if (call.arguments) |r| r.text else "{}", &out);
        if (out.failed) call.fail(out.text()) else call.text(out.text());
    }

    // 一次调用：工具名和 JSON 的实参（键照工具的 JSON Schema）；结果写进 out
    fn run(self: *Tools, a: mem.Allocator, name: []const u8, raw: []const u8, out: *Lines) void {
        if (name == "read") {
            if (parse_args(ReadArgs, a, name, raw, out)) |x| read_tool(self, a, x, out);
        } else if (name == "edit") {
            if (parse_args(EditArgs, a, name, raw, out)) |x| edit_tool(self, a, x, out);
        } else if (name == "grep") {
            if (parse_args(GrepArgs, a, name, raw, out)) |x| grep_tool(self, a, x, out);
        } else if (name == "check" or name == "symbols") {
            const x = parse_args(FilesArgs, a, name, raw, out) ?? return;
            var files = List([]const u8).init(a);
            defer files.deinit();
            if (x.file) |f| files.push(f);
            if (x.files) |fs| files.append_slice(fs);
            if (files.items.len == 0) {
                out.fail($"error: give 'file' or 'files'");
                return;
            }
            for f in files.items {
                if (files.items.len > 1) out.add($"== {self.shown(a, f)}");
                if (name == "check") self.check(a, .{ .file = f }, out) else symbols_tool(self, a, f, out);
            }
        } else if (name == "definition" or name == "references") {
            if (parse_args(LookupArgs, a, name, raw, out)) |x| self.lookup(a, name == "definition", x, out);
        } else if (name == "types") {
            if (parse_args(TypesArgs, a, name, raw, out)) |x| self.types(a, x, out);
        } else if (name == "rename") {
            if (parse_args(RenameArgs, a, name, raw, out)) |x| self.rename(a, x, out);
        } else if (name == "move") {
            if (parse_args(MoveArgs, a, name, raw, out)) |x| self.move(a, x, out);
        } else if (name == "actions") {
            if (parse_args(ActionArgs, a, name, raw, out)) |x| self.actions(a, x, out);
        } else if (name == "complete") {
            if (parse_args(PlaceArgs, a, name, raw, out)) |x| self.complete(a, x, out);
        } else if (name == "search") {
            if (parse_args(SearchArgs, a, name, raw, out)) |x| self.search(a, x, out);
        } else if (name == "context") {
            if (parse_args(ContextArgs, a, name, raw, out)) |x| self.context(a, x, out);
        } else if (name == "api") {
            if (parse_args(ApiArgs, a, name, raw, out)) |x| self.api(a, x, out);
        } else if (name.starts_with("debug_")) {
            const r = self.debug.call(a, name, raw);
            out.raw(r.text);
            out.failed = r.failed;
        } else {
            if (parse_args(RunArgs, a, name, raw, out)) |x| self.delegate(a, name, x, out);
        }
    }

    // ------------------------------------------------------------ 查分析的

    pub fn check(self: *Tools, a: mem.Allocator, args: FileArgs, out: *Lines) void {
        var o = self.open(a, out, args.file) ?? return;
        const an = o.an;
        var count: usize = 0;
        var errors: usize = 0;
        for d in an.prog.diags.items { // 装模块时报的（语法错、import 找不到）都是错误
            count += 1;
            errors += 1;
            out.add($"{self.where_file(a, an, d.file, d.begin)}: error[{d.code}]: {d.message}");
            if (d.fix) |f| out.add($"  fix: {f.title} ({applies(f.guess)})");
        }
        for x in an.w.said_once(a) {
            const d = x.diag;
            if (d.severity == .note or !an.known(d.span)) continue;
            // 提示级的（多余的 .! 这种）只列被查的这个文件自己的：它 import 到的文件里的提示和这次问的没关系，
            // 一个大包能列出几十条（改一行、自带的检查打出 selfhost 里 60 条提示）
            if (d.severity == .hint and (!args.hints or d.span.unit != o.unit)) continue;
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
            for n in d.notes.items {
                if (an.known(n.span)) out.add($"  note: {self.where(a, an, n.span)}: {n.message}");
            }
            for f in d.fixes.items {
                out.add($"  fix: {f.title} ({applies(f.guess)})");
            }
            if (x.more.items.len == 0) continue;
            const at = mem.alloc(a, usize, x.more.items.len);
            for *l, y in at, x.more.items { l.* = an.lines_of(y.unit).line_of(y.begin); }
            out.add($"  {Said.also(a, at)}");
        }
        if (count == 0) out.add($"no problems in {self.shown(a, o.path)} and what it imports");
        if (errors > 0) out.failed = true;
        o.deinit();
    }

    // definition：声明的位置和它的说法、声明那一行、文档；references：声明（标出来）和每一处用到的地方
    fn lookup(self: *Tools, a: mem.Allocator, definition: bool, args: LookupArgs, out: *Lines) void {
        var places = List(NamePlace).init(a);
        defer places.deinit();
        if (args.line) |l| places.push(.{ .line = l, .name = args.name ?? "", .column = args.column });
        if (args.at) |xs| places.append_slice(xs);
        if (places.items.len == 0) {
            out.fail($"error: give 'line' and 'name', or 'at' (a list of {{line, name}})");
            return;
        }
        var o = self.open(a, out, args.file) ?? return;
        defer o.deinit();
        for pl in places.items {
            if (places.items.len > 1) out.add($"== line {pl.line} {pl.name}");
            self.lookup_one(a, definition, &o, pl, args.here ?? false, out);
        }
    }

    fn lookup_one(
        self: *Tools, a: mem.Allocator, definition: bool, o: *Opened, args: NamePlace, here: bool, out: *Lines
    ) void {
        const an = o.an;
        const at = self.name_or_fail(a, out, o, args.line, args.name, args.column) ?? return;
        const name = word(o.text, at); // 没写名字（只给了列）时就是那里写的
        if (definition) {
            const decl = queries.decl_at(an, o.unit, at);
            const r = queries.ref_at(an, o.unit, at);
            if (decl == null) {
                if (r != null) { // 内建的（len、builtin.os、error.x）：没有声明可跳，说明照给
                    out.add($"(built in, no declaration): {code_index.detail_text(a, r)}");
                    return;
                }
                out.fail($"error: '{name}' there isn't a name the checker resolved (a keyword, a field in an initializer, or code that isn't checked)");
                return;
            }
            var detail: []const u8 = if (r != null) code_index.detail_text(a, r) else "";
            for *x in an.index.refs.items { // 在声明上：拿用到它的那些里的说法
                if (detail.len == 0 and x.decl.unit == decl.unit and x.decl.begin == decl.begin)
                    detail = code_index.detail_text(a, x);
            }
            var b = at; // 光标上的名字（文档里按名字找 @param 这些）
            var e = at;
            while (b > 0 and ascii.is_ident(o.text[b - 1])) b -= 1;
            while (e < o.text.len and ascii.is_ident(o.text[e])) e += 1;
            out.add($"{self.where(a, an, decl)}: {detail}");
            out.add($"    {trimmed_line(an, decl)}");
            var rest = queries.doc_of(an, a, decl, if (r != null) r.kind else .function, o.text[b..e]).trim_end();
            while (rest.len > 0) { // 文档的每一行（去掉末尾的空白再按 \n 分）
                const cut_at = rest.index_of("\n") ?? rest.len;
                out.add($"    | {rest[0..cut_at]}");
                rest = if (cut_at < rest.len) rest[cut_at + 1 ..] else rest[rest.len..];
            }
        } else {
            const decl = queries.decl_at(an, o.unit, at);
            if (decl == null) {
                out.fail($"error: '{name}' there isn't a name the checker resolved");
                return;
            }
            out.add($"{self.where(a, an, decl)}: (declaration) {trimmed_line(an, decl)}");
            const uses = queries.uses_of(an, a, decl, true)[1..]; // 第一个是声明自己
            for x in uses { out.add($"{self.where(a, an, x)}: {trimmed_line(an, x)}"); }
            const elsewhere = if (here) 0 else self.uses_in_workspace(a, an, decl, out);
            if (uses.len == 0 and elsewhere == 0) out.add($"(no uses in {self.shown(a, o.path)} and what it imports)");
            // 接口、接口里的方法：谁实现了它（按结构满足的类型、各个类型里的那个方法；同 LSP 的“转到实现”）
            var implemented = false;
            for i in an.index.impls.items {
                if (i.iface.unit != decl.unit or i.iface.begin != decl.begin or !an.known(i.ty)) continue;
                if (!implemented) out.add("implemented by:");
                implemented = true;
                out.add($"{self.where(a, an, i.ty)}: {trimmed_line(an, i.ty)}");
            }
            for i in an.index.impl_methods.items {
                if (i.want.unit != decl.unit or i.want.begin != decl.begin or !an.known(i.have)) continue;
                if (!implemented) out.add("implemented by:");
                implemented = true;
                out.add($"{self.where(a, an, i.have)}: {trimmed_line(an, i.have)}");
            }
        }
    }

    // 工作区里别的包对 decl 的用处，打出来、给有几处（找引用）
    fn uses_in_workspace(
        self: *Tools, a: mem.Allocator, an: *const analysis.Analysis, decl: Span, out: *Lines
    ) usize {
        const who = Target.of(a, an, decl);
        var deps = Dependents.of(self.fs, a, &who, max_dependents);
        defer deps.deinit();
        var found: usize = 0;
        deps.each(|path| => self.borrow(path), |x| => self.give_back(x), |d| => {
            for x in d.uses(a, &who) {
                out.add($"{self.where(a, d.an, x)}: {trimmed_line(d.an, x)}");
                found += 1;
            }
        });
        say_looked(a, &deps, out);
        return found;
    }

    // 工作区里别的包用到 decl 的地方改成 new_name：每处打一行，给按文件分好的改动（还没写：都算好了一起写，
    // 写了以后位置就变了）。改名要改全：用到它的包都查，不设上限
    fn rename_in_workspace(
        self: *Tools, a: mem.Allocator, an: *const analysis.Analysis, decl: Span,
        new_name: []const u8, out: *Lines
    ) []const FileEdits {
        var files = List(FileEdits).init(a);
        const who = Target.of(a, an, decl);
        var deps = Dependents.of(self.fs, a, &who, all_dependents);
        defer deps.deinit();
        deps.each(|path| => self.borrow(path), |x| => self.give_back(x), |d| => {
            const edits = d.renames(a, &who, new_name);
            for u in [0..d.an.unit_count()) {
                const path = d.an.path_of(u as u32);
                var mine = List(queries.RenameEdit).init(a);
                for e in edits {
                    if (e.at.unit != u) continue;
                    mine.push(e);
                    out.add($"{self.where(a, d.an, e.at)}: {trimmed_line(d.an, e.at)}");
                }
                if (mine.items.len != 0) files.push(.{ .path = mem.dupe(a, u8, path), .edits = mine.to_owned_slice() })
                else mine.deinit();
            }
        });
        say_looked(a, &deps, out);
        return files.to_owned_slice();
    }

    // 按名字找声明（同 gopls 的 go_search）：这个文件和它 import 到的（std 也算）里，名字对得上的类型、函数、方法、常量、字段、
    // 枚举成员；一样的排前面，再是开头对上的、含着的（不分大小写）；这些一个都没有时才列按字的先后对上的。
    // 同一档里这个文件所在的包的在前、标准库的在后，名字短的先；最多 60 个
    fn search(self: *Tools, a: mem.Allocator, args: SearchArgs, out: *Lines) void {
        if (!args.file.ends_with(".bsl")) return search_files(self, a, args.file, args.query, out);
        var o = self.open(a, out, args.file) ?? return;
        defer o.deinit();
        const an = o.an;
        if (args.query.len == 0) {
            out.fail($"error: give 'query' (a name or part of one)");
            return;
        }
        var hits = List(Hit).init(a);
        var seen: Set(u64) = .{};
        const home = an.prog.units.items[o.unit].package;
        for d in an.index.decls.items {
            if (d.kind == .local
                    or d.kind == .param
                    or d.kind == .type_param
                    or d.kind == .module
                    or d.kind == .operator)
                continue;
            if (!an.known(d.name) or an.prog.units.items[d.name.unit].is_c) continue;
            if (!seen.put(a, (d.name.unit as u64) << 32 | d.name.begin)) continue; // 同一个声明（泛型的实例）只列一次
            const name = an.span_text(d.name);
            const rank = match_rank(name, args.query) ?? continue;
            const u = &an.prog.units.items[d.name.unit];
            const far: u8 = if (u.package == home) 0 else if (u.prefix.starts_with("std")) 2 else 1;
            hits.push(.{ .rank, .far, .len = name.len, .d });
        }
        hits.items.sort_by(Hit.less);
        // 照词头对上的（gop 对 get_or_put）：有更像的就不列
        var shown = hits.items;
        if (shown.len != 0 and shown[0].rank < 4) {
            const most: u8 = if (shown[0].rank < 3) 2 else 3;
            var n: usize = 0;
            while (n < shown.len and shown[n].rank <= most) n += 1;
            shown = shown[0..n];
        }
        for h in shown[0..#min(shown.len, 60)] {
            out.add($"{self.where(a, an, h.d.name)}: {queries.kind_word(h.d.kind)} {an.span_text(h.d.name)}  | {trimmed_line(an, h.d.name)}");
        }
        if (shown.len > 60) out.add($"(… {shown.len - 60} more; narrow the query)");
        if (hits.items.len == 0) {
            out.add($"no declaration matches '{args.query}' in {self.shown(a, o.path)} and what it imports");
            for how in phrasebook.known_as(a, args.query) { out.add($"in basalt: {how}"); }
        }
        seen.deinit(a);
        hits.deinit();
    }

    // 这个文件用到的、声明在别的模块里的名字（同 gopls 的 go_file_context）：按声明所在的文件分组，写出那是怎么看得见的——
    // import 的、同文件夹（basalt 里同文件夹别的文件 pub 的不用 import，光看这个文件看不出来）、auto import 的；每个名字一行
    // （声明的那一行）。默认只列同一个包里的（别的包、std 看 api）；all 连它们一起列
    fn context(self: *Tools, a: mem.Allocator, args: ContextArgs, out: *Lines) void {
        var o = self.open(a, out, args.file) ?? return;
        const an = o.an;
        const me = &an.prog.units.items[o.unit];
        var seen: Set(u64) = .{};
        var by_unit = List(RawList(Span)).init(a); // 下标是模块
        for _ in [0..an.prog.units.items.len) { by_unit.push(.{}); }
        for r in an.index.refs.items {
            if (r.use.unit != o.unit or r.decl.unit == o.unit or !an.known(r.decl)) continue;
            if (r.kind == .field
                    or r.kind == .method
                    or r.kind == .enum_member
                    or r.kind == .local
                    or r.kind == .param
                    or r.kind == .module)
                continue; // 成员跟着类型
            const u = &an.prog.units.items[r.decl.unit];
            if (u.is_c or (!args.all and u.package != me.package)) continue;
            if (!seen.put(a, (r.decl.unit as u64) << 32 | r.decl.begin)) continue;
            by_unit.items[r.decl.unit].push(a, r.decl);
        }
        var groups: usize = 0;
        for decls, unit in by_unit.items, [0..) {
            if (decls.items.len == 0) continue;
            groups += 1;
            const u = &an.prog.units.items[unit];
            out.add($"== {self.shown(a, an.path_of(unit as u32))} ({how_visible(me, unit as u32, u)})");
            decls.items.sort_by(|x, y| => x.begin < y.begin);
            for d in decls.items { out.add($"  {an.lines_of(d.unit).line_of(d.begin)}: {trimmed_line(an, d)}"); }
        }
        for *l in by_unit.items { l.deinit(a); }
        if (groups == 0)
            out.add($"{self.shown(a, o.path)} uses nothing declared in other modules of its package{if (args.all) "" else " (all: true lists other packages and std too)"}");
        by_unit.deinit();
        seen.deinit(a);
        o.deinit();
    }

    // 一个模块对外的接口（同 gopls 的 go_package_api）：import 时写的名字（std.io、当前目录的包依赖里的 ui.kit），或者 .bsl 文件 /
    // 文件夹的路径；一项一行：pub import 转出的、函数的签名、类型和它的字段 / pub 的方法，带文档的第一句（docgen 的 module_outline）。
    // 给 name 时只要那一个（转出来的跟到声明它的模块里）
    fn api(self: *Tools, a: mem.Allocator, args: ApiArgs, out: *Lines) void {
        var p = load.Program.init(a);
        defer p.deinit();
        p.fetcher = packages.fetcher();
        const .{ unit, member } = self.api_unit(a, &p, args.module, out) ?? return;
        const want = args.name ?? member; // import std.io.fs.File：最后一段是模块里的一个声明
        if (want.len == 0) {
            for line in docgen.module_outline(a, &p.units.items[unit], &p).trim_end().split("\n") {
                out.add($"{line}");
            }
            return;
        }
        // 几个名字（逗号隔开）：一个个来；同一个文件的那段说明只写一遍
        var told: RawList([]const u8) = .{};
        defer told.deinit(a);
        var first = true;
        for each in want.split(",") {
            const one = each.trim();
            if (one.len == 0) continue;
            var text = docgen.named_outline(a, &p, unit, one) ?? {
                const from = if (args.name == null) args.module.strip_suffix(fmt.alloc_print(
                    a, $".{one}"
                )) ?? args.module
                    else args.module;
                const lead = fmt.alloc_print(a, $"pub import .{one}.");
                var inside = false; // std.crypto.hash 是个没有 index.bsl 的文件夹：列出 std.crypto 从它里面转出来的
                for line in docgen.module_outline(a, &p.units.items[unit]).split("\n") {
                    if (!line.starts_with(lead)) continue;
                    if (!inside)
                        out.add($"'{one}' is a folder of '{from}', which exports these from it (import {from}):");
                    inside = true;
                    out.add($"{line}");
                }
                if (inside) continue;
                if (docgen.known_as(&p, unit, one)) |own| { // std.io 的 Channel 在这里叫 Queue
                    if (!first) out.add($"");
                    first = false;
                    out.add($"'{one}' is called '{own}' here:\n{docgen.named_outline(a, &p, unit, own) ?? ""}");
                    continue;
                }
                if (deeper(a, &p, from, one)) |home| { // std.io 的 Progress 在 std.io.terminal 里
                    out.fail($"error: '{from}' has no pub name '{one}': it's in '{home}' (import {home}), 'api {home} {one}'");
                    continue;
                }
                const own = whereabouts.std_module_path(one); // std.core.compress：在 std.compress
                const way = phrasebook.module_way(from, one); // fmt.hex：写成 {x:x}
                out.fail($"error: '{from}' has no pub name '{one}'{if (own != null or way != null) ": " else ""}{if (own) |x| fmt.alloc_print(a, $"it's the module '{x}'") else if (way) |w| w.how else " (without a name, 'api' lists what it offers)"}");
                continue;
            };
            if (text.index_of("\nabout ")) |i| {
                if (told.items.any(|x| => x == text[i..])) text = text[0..i] else told.push(a, text[i..]);
            }
            if (!first) out.add($"");
            first = false;
            for line in text.trim_end().split("\n") { out.add($"{line}"); }
        }
    }

    // 要看的模块装进 p，给它的编号；找不到的报进 out
    fn api_unit(
        self: *Tools, a: mem.Allocator, p: *load.Program, module: []const u8, out: *Lines
    ) ?.{ u32, []const u8 } {
        if (self.module_file(a, p, module)) |path| {
            if (p.load(path) and p.units.items.len != 0) return .{ 0, "" };
            out.fail($"error: can't load {self.shown(a, path)}{if (p.failure.len != 0) fmt.alloc_print(a, $": {p.failure}") else ""}");
            return null;
        }
        if (self.imported(a, p, module, self.cwd)) |x| return x;
        if (self.member_named(a, module)) |dir| { if (self.imported(a, p, module, dir)) |x| return x; } // 工作区里那个名字的成员自己看自己的
        const last = module[if (module.last_index_of(".")) |i| i + 1 else 0..];
        if (whereabouts.std_module_path(last)) |own| { // std.core.compress.zstd、zstd：在 std.compress.zstd
            if (own != module) {
                out.fail($"error: can't find module '{module}': it's '{own}'");
                return null;
            }
        }
        out.fail($"error: can't find module '{module}': give the name an import here would use (std.io, a dependency in {self.shown(a, self.cwd)}'s package.jsonc), or the path of a .bsl file or a folder with index.bsl");
        return null;
    }

    // 名字：照 dir 里写着 import 它的一个文件来找——依赖、std 转出来的（std.core.random）都照语言的规矩认
    fn imported(
        self: *Tools, a: mem.Allocator, p: *load.Program, module: []const u8, dir: []const u8
    ) ?.{ u32, []const u8 } {
        const path = fmt.alloc_print(a, $"{dir}/__api__.bsl");
        var typed: HashMap([]const u8, []u8) = .{};
        defer typed.deinit(a);
        typed.put(a, io.path.absolute(a, path).!, mem.dupe(a, u8, fmt.alloc_print(a, $"import {module};\n")));
        if (p.units.items.len != 0 or p.packages.items.len != 0) { // 上一回没找着的
            const fetcher = p.fetcher;
            p.deinit();
            p.* = load.Program.init(a);
            p.fetcher = fetcher;
        }
        p.overlay = &typed;
        p.entry_only = true;
        const ok = p.load(path) and p.units.items.len != 0 and p.units.items[0].imports.items.len != 0;
        p.overlay = null;
        if (!ok) return null;
        const e = p.units.items[0].imports.items[0];
        return if (e.target.unit != load.no_unit) .{ e.target.unit, e.target.member } else null;
    }

    // 工作区里包名对得上 module 开头的那个成员（几个都对得上取最长的）在哪
    fn member_named(self: *const Tools, a: mem.Allocator, module: []const u8) ?[]const u8 {
        const root = load.workspace_dir_of(a, self.cwd);
        if (root.len == 0) return null;
        var best: ?[]const u8 = null;
        var long: usize = 0;
        for m in (workspace.members(a, root) ?? return null) {
            const dir = io.path.join(a, root, m);
            const text = io.read_file(io.blocking(), a, io.path.join(a, dir, "package.jsonc")) catch continue;
            const j = json.parse(json.Value, a, text, .{ .jsonc = true }) catch continue;
            const v = (if (j == .object) j.get("name") else null) ?? continue;
            const name = if (v is .string s) s else continue;
            if (name.len <= long or !module.starts_with(name)) continue;
            if (module.len != name.len and module[name.len] != '.') continue;
            best = dir;
            long = name.len;
        }
        return best;
    }

    // 是个能在里面找的地方：.bsl 文件、文件夹、标准库的模块
    fn is_place(self: *const Tools, a: mem.Allocator, s: []const u8) bool {
        return s.len != 0 and (s.ends_with(".bsl") or self.folder_of(a, s) != null);
    }

    /// 文件夹，或者 std、std.io 这样的模块（一个文件的给那个文件）的绝对路径；都不是给 null
    pub fn folder_of(self: *const Tools, a: mem.Allocator, s: []const u8) ?[]const u8 {
        if (s == "std" or s.starts_with("std.")) {
            const root = io.path.parent(load.std_dir(a));
            const dir = if (s == "std") root else fmt.alloc_print(a, $"{root}/{s["std.".len..].replace(a, ".", "/")}");
            if (io.exists(self.fs, dir)) return dir;
            const file = fmt.alloc_print(a, $"{dir}.bsl");
            return if (io.exists(self.fs, file)) file else self.taken_out(a, dir);
        }
        const dir = self.absolute(a, s);
        return if (io.exists(self.fs, dir)) dir else null;
    }

    // 从底下转出来的：std.core.random 是 std/core/index.bsl 里的 pub import .math.random;，在 math/random.bsl
    fn taken_out(self: *const Tools, a: mem.Allocator, dir: []const u8) ?[]const u8 {
        const up = io.path.parent(dir);
        const text = io.read_file(self.fs, a, fmt.alloc_print(a, $"{up}/index.bsl")) catch return null;
        for line in text.lines() {
            const whole = (line.trim().strip_prefix("pub import .") ?? continue).before(";");
            const from = whole.before(" as ").trim();
            const name = if (from.len < whole.len) whole.after(" as ").trim()
                else from[if (from.last_index_of(".")) |k| k + 1 else 0..];
            if (name != io.path.file_name(dir)) continue;
            const at = fmt.alloc_print(a, $"{up}/{from.replace(a, ".", "/")}");
            if (io.exists(self.fs, at)) return at;
            const file = fmt.alloc_print(a, $"{at}.bsl");
            return if (io.exists(self.fs, file)) file else null;
        }
        return null;
    }

    // 直接对得上文件的：.bsl 的路径照用，文件夹是它的 index.bsl；std.a.b 是 std 底下的 a/b.bsl、a/b/index.bsl
    // （import 只认文件夹转出来的，这里单看一个文件也行：std.core.collections.list）。别的是 null
    fn module_file(self: *const Tools, a: mem.Allocator, p: *load.Program, m: []const u8) ?[]const u8 {
        if (m.ends_with(".bsl")) return self.absolute(a, m);
        var dir: []const u8 = self.absolute(a, m);
        if (m == "std" or m.starts_with("std.")) {
            const root = io.path.parent(load.std_dir(a)); // std.core 的上一级
            if (root.len == 0) return null;
            dir = fmt.alloc_print(a, $"{root}/{m[#min(m.len, 4)..].replace(a, ".", "/")}"); // std.io.fs → io/fs
            const file = fmt.alloc_print(a, $"{dir}.bsl");
            // 大小写也要对：std.mcp.Server 是 mcp 里的一个声明，Windows 上开得了 Server.bsl（server.bsl）
            const here = p.list_dir(io.path.parent(file));
            if (here.files.items.contains(io.path.file_name(file))) return file;
            if (!here.dirs.items.contains(io.path.file_name(dir)) and m != "std") return null;
        }
        const index = fmt.alloc_print(a, $"{dir}/index.bsl");
        return if (io.exists(io.blocking(), index)) index else null;
    }

    // 第 line～end_line 行（从 1 数，最多 100 行）：每行原样，下面是这行上推出来的类型和每个名字的说法（同一个只一次）
    fn types(self: *Tools, a: mem.Allocator, args: TypesArgs, out: *Lines) void {
        var o = self.open(a, out, args.file) ?? return;
        defer o.deinit();
        const an = o.an;
        const lines = o.lines.count() as i64;
        if (args.line < 1 or args.line > lines) {
            out.fail($"error: 'line' is outside the file");
            return;
        }
        const last = #min(#min(args.end_line ?? args.line, lines), args.line + 99);
        const line_of_off: Fn(u32) i64 = |off| => (an.position(o.unit, off, .utf8).line as i64) + 1;
        var n = args.line;
        while (n <= last) : (n += 1) {
            out.add($"{n}: {o.lines.line_text(n as u32)}");
            var names = Joined{ .a };
            for h in an.index.hints.items { // 没写类型的变量、捕获推出来的：名字接上 ": T"
                if (h.at.unit != o.unit or line_of_off(h.at.begin) != n) continue;
                var b = h.at.begin;
                while (b > 0 and ascii.is_ident(o.text[b - 1])) b -= 1;
                names.add(fmt.alloc_print(a, $"{o.text[b..h.at.begin]}: {types.type_name(a, h.ty)}"));
            }
            for *r in an.index.refs.items {
                if (r.use.unit == o.unit and line_of_off(r.use.begin) == n) names.add(code_index.detail_text(a, r));
            }
            if (names.text.items.len > 0) out.add($"    {names.text.items}");
        }
    }

    // 改名：一个名字和用到它的地方都改成 new_name（一个文件一段，列出每一处），写回文件；dry_run 只列出来
    fn rename(self: *Tools, a: mem.Allocator, args: RenameArgs, out: *Lines) void {
        var o = self.open(a, out, args.file) ?? return;
        const an = o.an;
        const at = self.name_or_fail(a, out, &o, args.line, args.name, args.column) ?? { o.deinit(); return; };
        const edits = switch (queries.rename_edits(an, a, o.unit, at, args.new_name)) {
            .why => |why| {
                out.fail($"error: can't rename: {why}");
                o.deinit();
                return;
            },
            .edits => |x| x,
        };
        // 按文件分好（文件按装进来的先后）
        for u in [0..an.unit_count()) {
            for e in edits {
                if (e.at.unit == u) out.add($"{self.where(a, an, e.at)}: {trimmed_line(an, e.at)}");
            }
        }
        // 工作区里用到它的别的包里的也改（here：只改自己的包）
        var elsewhere: []const FileEdits = &.{};
        if (!(args.here ?? false)) {
            if (queries.decl_at(an, o.unit, at)) |decl|
                elsewhere = self.rename_in_workspace(a, an, decl, args.new_name, out);
        }
        var places = edits.len;
        for f in elsewhere { places += f.edits.len; }
        if (!args.dry_run) {
            self.apply_edits(a, an, edits, out);
            for f in elsewhere {
                if (!self.write_edits(a, f.path, f.edits)) out.fail($"error: can't write {self.shown(a, f.path)}");
            }
        }
        if (args.dry_run) {
            out.add($"would rename {places} place(s) to '{args.new_name}'");
        } else {
            out.add($"renamed {places} place(s) to '{args.new_name}'");
        }
        o.deinit();
    }

    // 几个顶层的声明挪到同一个文件夹里的另一个文件：要补的 pub、两边的 import 一起改
    fn move_names(self: *Tools, a: mem.Allocator, args: MoveArgs, names: []const []const u8, out: *Lines) void {
        var o = self.open(a, out, args.from) ?? return;
        defer o.deinit();
        const an = o.an;
        var to = self.absolute(a, args.to);
        // 只写了文件名：放在原来那个文件旁边
        if (args.to.index_of("/") == null and args.to.index_of("\\") == null)
            to = io.path.join(a, io.path.parent(o.path), args.to);
        const r = queries.move_names(an, a, o.unit, names, to);
        if (r.why.len != 0) return out.fail($"error: can't move out of {self.shown(a, o.path)}: {r.why}");
        for e in r.edits {
            const old = an.span_text(e.at);
            if (e.at.unit == o.unit and old.contains("\n") and !old.starts_with("import ")) { // 挪走的一段：不把字都打出来
                const ix = an.lines_of(e.at.unit);
                out.add($"{self.where(a, an, e.at)}: moved out, to line {ix.line_of(e.at.end - 1)}");
                if (e.text.len != 0) out.add($"{self.where(a, an, e.at)}: + {e.text.trim()}");
            } else {
                out.add($"{self.where(a, an, e.at)}: {describe(an, a, e)}");
            }
        }
        const what = fmt.alloc_print(
            a, $"{r.names.len} declaration(s) to {self.shown(a, to)}: {r.names.join(a, ", ")}"
        );
        if (args.dry_run) return out.add($"would move {what}");
        if (r.create) |f| {
            io.write_file(self.fs, f.path, f.text)
                catch return out.fail($"error: can't write {self.shown(a, f.path)}");
        }
        self.apply_edits(a, an, r.edits, out);
        if (!out.failed) out.add($"moved {what}");
    }

    // 文件挪到别的文件夹（或者只换个名字）：包里别处的 import、它自己的跟着改，写好了再挪
    fn move(self: *Tools, a: mem.Allocator, args: MoveArgs, out: *Lines) void {
        if (args.names) |names| return self.move_names(a, args, names, out);
        const whole = self.absolute(a, args.from);
        const folder = io.is_dir(self.fs, whole);
        const file = if (folder) queries.source_in(a, whole)
            ?? return out.fail($"error: there are no .bsl files in {args.from}") else args.from;
        var o = self.open(a, out, file) ?? return;
        defer o.deinit();
        const an = o.an;
        const from = if (folder) whole else o.path;
        var to = self.absolute(a, args.to);
        // 给的是放到哪个文件夹里（文件：没写 .bsl 的；文件夹：那个文件夹已经有了）
        if (if (folder) io.is_dir(self.fs, to) else !args.to.ends_with(".bsl"))
            to = io.path.join(a, to, io.path.file_name(from));
        const found: queries.MovedFolder = if (folder) queries.relocate_folder_edits(an, a, whole, to)
            else switch (queries.relocate_edits(an, a, o.unit, to)) {
                .why => |why| .{ .why },
                .edits => |x| .{ .edits = x }
            };
        if (found.why.len != 0) return out.fail($"error: can't move {self.shown(a, from)}: {found.why}");
        const edits = found.edits;
        var files: usize = 0;
        for u in [0..an.unit_count()) {
            var here = false;
            for e in edits {
                if (e.at.unit != u) continue;
                here = true;
                const said = if (e.at.begin == e.at.end) fmt.alloc_print(a, $"+ {e.text.trim()}")
                    else fmt.alloc_print(a, $"{an.span_text(e.at)} -> {e.text}");
                out.add($"{self.where(a, an, e.at)}: {said}");
            }
            if (here) files += 1;
        }
        var many = edits.len;
        for *f in found.loose { // 给别的系统的文件
            for e in f.edits {
                out.add($"{self.shown(a, f.path)}: {f.text[e.at.begin as usize .. e.at.end as usize]} -> {e.text.trim()}");
            }
            files += 1;
            many += f.edits.len;
        }
        if (args.dry_run)
            return out.add($"would move {self.shown(a, from)} to {self.shown(a, to)}, with {many} edit(s) in {files} file(s)");
        self.apply_edits(a, an, edits, out);
        for *f in found.loose {
            if (!self.write_edits(a, f.path, f.edits)) out.fail($"error: can't write {self.shown(a, f.path)}");
        }
        if (out.failed) return;
        self.fs.make_path(io.path.parent(to)) catch {};
        self.fs.rename(from, to)
            catch |e| return out.fail($"error: the imports are changed, but it can't be moved to {self.shown(a, to)}: {e}");
        out.add($"moved {self.shown(a, from)} to {self.shown(a, to)}, with {many} edit(s) in {files} file(s)");
    }

    // 快速修复和重构（同编辑器的灯泡）：一段上能做的，编号、种类、标题，下面一行一处改动；apply 给编号时套上、写回文件。
    // 段是 line[:column] 到 end_line[:end_column]（不写列：整行）；抽成常量要正好选中一个表达式
    fn actions(self: *Tools, a: mem.Allocator, args: ActionArgs, out: *Lines) void {
        var o = self.open(a, out, args.file) ?? return;
        defer o.deinit();
        const an = o.an;
        const last = args.end_line ?? args.line;
        const begin = (if (args.column) |c| offset_at(&o.lines, args.line, c) else offset_at(&o.lines, args.line, 1));
        if (begin == null) {
            out.fail($"error: line {args.line} isn't in {self.shown(a, o.path)}");
            return;
        }
        const end = (if (args.end_column) |c| offset_at(&o.lines, last, c) else line_end(&o.lines, last));
        if (end == null) {
            out.fail($"error: line {last} isn't in {self.shown(a, o.path)}");
            return;
        }
        if (end < begin) {
            out.fail($"error: the range ends before it begins");
            return;
        }
        self.outlines.stale(); // 两次调用之间文件可能改过
        const list = queries.changes(an, a, o.unit, begin, end, &self.outlines);
        if (args.apply) |k| {
            if (k < 1 or k > (list.len as i64)) {
                out.fail($"error: there are {list.len} action(s) here: apply one of 1..{list.len}");
                return;
            }
            const c = list[(k - 1) as usize];
            if (c.create) |f| {
                out.add($"new file {self.shown(a, f.path)}");
                io.write_file(self.fs, f.path, f.text) catch {
                    out.fail($"error: can't write {self.shown(a, f.path)}");
                    return;
                };
            }
            for e in c.edits { out.add($"{self.where(a, an, e.at)}: {describe(an, a, e)}"); }
            self.apply_edits(a, an, c.edits, out);
            if (!out.failed) out.add($"applied: {c.title}");
            return;
        }
        for c, i in list, [1..) {
            out.add($"{i}. [{c.kind}] {c.title}");
            if (c.create) |f| out.add($"    new file {self.shown(a, f.path)}");
            for e in c.edits { out.add($"    {self.where(a, an, e.at)}: {describe(an, a, e)}"); }
        }
        if (list.len == 0) out.add($"(no fixes or refactorings here)");
    }

    // 光标处能写的名字（同编辑器的补全）：一行一个「名字  种类  说明」
    fn complete(self: *Tools, a: mem.Allocator, args: PlaceArgs, out: *Lines) void {
        const path = self.absolute(a, args.file);
        const text = io.read_file(self.fs, a, path) catch {
            out.fail($"error: can't read {self.shown(a, path)}");
            return;
        };
        const lines = LineIndex.init(a, text);
        const at = offset_at(&lines, args.line, args.column);
        if (at == null) {
            out.fail($"error: line {args.line} isn't in {self.shown(a, path)}");
            return;
        }
        var s = analysis.Session.init(self.a);
        const list = completion.completion(&s, a, path, text, at, null);
        for it in list.items {
            const kind: []const u8 = if (it.kind) |k| #tag_name(k) else "";
            out.add($"{it.label}  {kind}  {it.detail ?? ""}"); // 还没 import 的：说明是要补的那条 import
        }
        if (list.items.len == 0) out.add($"(nothing to complete here)");
        s.deinit();
    }

    // 改动按文件分好、一个文件一次套上写回（文件按装进来的先后）；写不了的记下出错
    fn apply_edits(
        self: *Tools, a: mem.Allocator, an: *const analysis.Analysis, edits: []const queries.RenameEdit, out: *Lines
    ) void {
        for u in [0..an.unit_count()) {
            var mine = List(queries.RenameEdit).init(a);
            for e in edits {
                if (e.at.unit == u) mine.push(e);
            }
            if (mine.items.len == 0) { mine.deinit(); continue; };
            const path = an.path_of(u as u32);
            if (!self.write_edits(a, path, mine.items)) out.fail($"error: can't write {self.shown(a, path)}");
            mine.deinit();
        }
    }

    // 一个文件的改动（字节偏移）一次套上（text.Edits）、写回；读写不了、改动重叠是 false
    fn write_edits(self: *Tools, a: mem.Allocator, path: []const u8, edits: []const queries.RenameEdit) bool {
        const src = io.read_file(self.fs, a, path) catch return false;
        var ed = Edits.init(src);
        defer ed.deinit(a);
        for e in edits { ed.replace(a, e.at.begin, e.at.end, e.text) catch return false; }
        const out = ed.apply(a) catch return false;
        io.write_file(self.fs, path, out) catch return false;
        return true;
    }

    // ------------------------------------------------------------ 起 basalt 的

    fn delegate(self: *Tools, a: mem.Allocator, n: []const u8, args: RunArgs, out: *Lines) void {
        var argv = List([]const u8).init(a);
        defer argv.deinit();
        argv.push(self.exe);
        if (n == "explain") {
            argv.push("explain");
            const code = args.code;
            if (code == null) {
                out.fail($"error: give 'code'");
                return;
            }
            argv.push(code);
        } else {
            const file = args.file;
            if (file == null) {
                out.fail($"error: give 'file'");
                return;
            }
            argv.push(if (n == "format") "fmt" else n);
            if ((n == "format" and args.check) or (n == "fix" and args.dry_run)) argv.push("--check");
            argv.push(self.shown(a, file)); // 在当前目录下面的传相对的（子进程的当前目录一样），报错、panic 里的路径短
            if (args.release and n != "format" and n != "fix") argv.push("--release");
            var extra = List([]const u8).init(a);
            if (n == "run") {
                if (args.args) |xs| extra.append_slice(xs);
            } else if (n == "test") {
                if (args.filter) |f| {
                    if (f == .string) extra.push(f.string);
                    if (f == .array) {
                        for x in f.array {
                            if (x == .string) extra.push(x.string);
                        }
                    }
                }
            }
            if (extra.items.len > 0) {
                argv.push("--");
                argv.append_slice(extra.items);
            }
            extra.deinit();
        }
        var r = process.run(self.fs, a, .{ .argv = argv.items, .stdin = .ignore }, .{
            .timeout = time.Duration.from_ms(120000)
        }) catch |e| {
            out.fail($"error: can't start {self.exe}: {#error_name(e)}");
            return;
        };
        out.raw(r.stdout);
        out.raw(r.stderr);
        if (r.timed_out) out.add($"(stopped after 120 s)");
        if (n == "run" or n == "test") out.add($"exit code {r.code}");
        if (out.count == 0) {
            const none: []const u8 = if (n == "format") (if (args.check) "formatted already" else "done")
                else if (n == "fix") "nothing to fix"
                else "done";
            out.add($"{none}");
        }
        // run 的退出码是程序自己的（结果的一部分）；别的不是 0 就是没做成
        out.failed = r.timed_out or (r.code != 0 and n != "run" and !(n == "format" and args.check));
        r.deinit(a);
    }

    // ------------------------------------------------------------ 路径和分析

    // 把 file 当入口查一遍；读不了时记下出错、给 null
    fn open(self: *Tools, a: mem.Allocator, out: *Lines, file: []const u8) ?Opened {
        const path = self.absolute(a, file);
        const text = io.read_file(self.fs, a, path) catch {
            out.fail($"error: can't read {self.shown(a, path)}");
            return null;
        };
        const lines = LineIndex.init(a, text);
        const an = self.take_live(a, path) ?? self.analyze(path);
        const unit = an.unit_of(a, path);
        if (unit == null) {
            an.release();
            out.fail($"error: can't load {self.shown(a, path)}");
            return null;
        }
        return .{ .path, .text, .lines, .an, .unit, .tools = self };
    }

    fn analyze(self: *Tools, path: []const u8) *analysis.Analysis {
        var s = analysis.Session.init(self.a);
        defer s.deinit();
        return s.analyze_live(path);
    }

    // 上几次调用留下的分析里装着 path 的：跟上磁盘上的改动就接着用（一次一个调用用；同时来的别的调用自己查一份）
    fn take_live(self: *Tools, a: mem.Allocator, path: []const u8) ?*analysis.Analysis {
        var found: ?*analysis.Analysis = null;
        const live = self.shared ?? &self.own;
        var g = live.lock.lock();
        for an, i in live.items.items, [0..) {
            if (!an.covers(a, path)) continue;
            found = live.items.remove(i);
            break;
        }
        g.deinit();
        const an = found ?? return null;
        if (an.refresh()) return an;
        an.release();
        return null;
    }

    // 以 path 所在的包为根的一份：留着的，没有就现查；用完 give_back。几个线程一起叫
    fn borrow(self: *Tools, path: []const u8) ?*analysis.Analysis {
        var tmp = mem.Arena.init(self.a);
        defer tmp.deinit();
        return self.take_live(tmp.allocator(), path) ?? self.analyze(path);
    }

    // 用完的留着给下一次（至多 keep_live 份，旧的放掉）
    fn give_back(self: *Tools, an: *analysis.Analysis) void {
        var old: ?*analysis.Analysis = null;
        const live = self.shared ?? &self.own;
        var g = live.lock.lock();
        live.items.push(self.a, an);
        if (live.items.items.len > keep_live) old = live.items.remove(0);
        g.deinit();
        if (old) |x| x.release();
    }

    // 第 line 行（从 1 数）上叫 name 的名字的字节偏移；不对时记下出错、给 null
    fn name_or_fail(
        self: *const Tools, a: mem.Allocator, out: *Lines, o: *const Opened, line: i64, name: []const u8, column: ?i64
    ) ?u32 {
        if (line < 1 or line > (o.lines.count() as i64) or (name.len == 0 and column == null)) {
            out.fail($"error: give 'line' (1-based, inside the file) and 'name' (or 'column': the name written there)");
            return null;
        }
        if (name.len == 0) { // 只给了列：就是那一列上写的名字
            return word_at(&o.lines, line as u32, column.!) ?? {
                out.fail($"error: no name at column {column.!} of line {line} of {self.shown(a, o.path)}");
                return null;
            };
        }
        return name_at(&o.lines, line as u32, name, column) ?? {
            out.fail($"error: no '{name}' on line {line} of {self.shown(a, o.path)}");
            return null;
        };
    }

    // 相对当前目录的换成绝对的；分隔符都换成 /
    pub fn absolute(self: *const Tools, a: mem.Allocator, file: []const u8) []u8 {
        const abs = (file.len > 0 and (file[0] == '/' or file[0] == '\\')) or (file.len > 1 and file[1] == ':');
        var rel = file; // "."、"./x"：就是当前目录、它下面的 x
        while (rel.starts_with("./") or rel.starts_with(".\\")) rel = rel[2..];
        const out = if (abs) (mem.dupe(a, u8, file))
            else if (rel.len == 0 or rel == ".") mem.dupe(a, u8, self.cwd)
            else fmt.alloc_print(a, $"{self.cwd}/{rel}");
        for *ch in out {
            if (ch.* == '\\') ch.* = '/';
        }
        return out;
    }

    // 显示用：在当前目录下面的写成相对的
    pub fn shown(self: *const Tools, a: mem.Allocator, path: []const u8) []const u8 {
        const p = self.absolute(a, path);
        const base = self.cwd;
        if (p.len > base.len + 1 and p[base.len] == '/' and same_prefix(p[0..base.len], base))
            return p[base.len + 1 ..];
        return p;
    }

    // 路径:行:列（行从 1 数、列按码点从 1 数）
    fn where(self: *const Tools, a: mem.Allocator, an: *const analysis.Analysis, sp: Span) []const u8 {
        const ix = an.lines_of(sp.unit);
        return fmt.alloc_print(a, $"{self.shown(a, an.path_of(sp.unit))}:{ix.line_of(sp.begin)}:{ix.col_of(sp.begin)}");
    }

    // 装模块时报的：文件是显示的路径（是模块的按它的文字算行列，不是的从磁盘读）
    fn where_file(
        self: *const Tools, a: mem.Allocator, an: *const analysis.Analysis, file: []const u8, begin: u32
    ) []const u8 {
        for u, i in an.prog.units.items, [0..) {
            if (u.path == file) return self.where(a, an, .{ .unit = i as u32, .begin, .end = begin });
        }
        const text = io.read_file(self.fs, a, file) catch "";
        const ix = LineIndex.init(a, text);
        return fmt.alloc_print(a, $"{self.shown(a, file)}:{ix.line_of(begin)}:{ix.col_of(begin)}");
    }
};

// 声明 / 用到的地方所在的那一行，去掉两头的空白
fn trimmed_line(an: *const analysis.Analysis, sp: Span) []const u8 {
    const ix = an.lines_of(sp.unit);
    return ix.line_text(ix.line_of(sp.begin)).trim();
}

// 一次分析：入口的路径、磁盘上的文字、分析和入口的模块
const Opened = struct {
    path: []u8,
    text: []u8,
    lines: LineIndex, // text 的行表
    an: *analysis.Analysis,
    unit: u32,
    tools: *Tools,

    fn deinit(self: *Opened) void {
        self.tools.give_back(self.an);
    }
};

// 一行一行攒的输出（从调用的 arena 分配）：最多 200 行、24 KiB（read 给得多些），多的只数着，最后说一声
pub const Lines = struct {
    a: mem.Allocator,
    buf: RawList(u8) = .{},
    count: u32 = 0,
    dropped: u32 = 0,
    failed: bool = false, // 结果标成 isError
    unlimited: bool = false, // 命令行：不限行数（MCP 的结果进模型的上下文，限着）
    max_lines: u32 = 200,
    max_bytes: usize = 24 * 1024,

    // 一行：out.add($"…")（插值贴进调用处、直接写进缓冲）
    pub fn add(self: *Lines, s: fmt.Interp) void {
        if (!self.unlimited and (self.count >= self.max_lines or self.buf.items.len >= self.max_bytes)) {
            self.dropped += 1;
            return;
        }
        #write(self as io.Writer, s) catch {};
        self.buf.push(self.a, '\n');
        self.count += 1;
    }

    // 出错：这一行加上去，结果标成 isError
    pub fn fail(self: *Lines, s: fmt.Interp) void {
        self.failed = true;
        self.add(s);
    }

    pub fn write(self: *Lines, bytes: []const u8) !void {
        self.buf.append_slice(self.a, bytes);
    }

    // 一段原样的输出（子进程的）：一行一行加（去掉末尾的 \r），整段末尾的空白不要
    pub fn raw(self: *Lines, s: []const u8) void {
        var rest = s.trim_end();
        while (rest.len > 0) {
            const cut = rest.index_of("\n") ?? rest.len;
            var l = rest[0..cut];
            if (l.len > 0 and l[^1] == '\r') l = l[0..^1];
            self.add($"{l}");
            rest = if (cut < rest.len) rest[cut + 1 ..] else rest[rest.len..];
        }
    }

    pub fn text(self: *Lines) []const u8 {
        if (self.dropped > 0) { // 不受上限管：一定加上
            const note = fmt.alloc_print(
                self.a,
                $"… {self.dropped} more line(s) not shown: narrow the request (a smaller line range, one file)\n"
            );
            self.buf.append_slice(self.a, note);
            self.dropped = 0;
        }
        var s = self.buf.items;
        while (s.len > 0 and s[^1] == '\n') s = s[0..^1];
        return s;
    }
};

// 一行上的名字并成 "a; b"，同一个只一次（空的也算见过、不加分隔）
const Joined = struct {
    a: mem.Allocator,
    seen: RawList([]const u8) = .{},
    text: RawList(u8) = .{},

    fn add(self: *Joined, s: []const u8) void {
        for x in self.seen.items {
            if (x == s) return;
        }
        self.seen.push(self.a, s);
        if (self.text.items.len > 0) self.text.append_slice(self.a, "; ");
        self.text.append_slice(self.a, s);
    }
};

// 给代理的说明（MCP 的 initialize 回的 instructions；同 gopls 的 MCP 服务的那份：读代码、改代码各按什么顺序用哪些工具）
pub const instructions =
    \\basalt: a systems language (.bsl files) close to C, with a self-hosted compiler. Lines and columns count from 1.
    \\Things that differ from other languages: names declared `pub` in other files of the SAME FOLDER are visible without an import;
    \\a folder's index.bsl may `auto import` names for the whole folder; `name.windows.bsl` / `name.posix.bsl` / `name.x86_64.bsl` are
    \\per-target implementations of one module (the build picks one; their pub declarations must match).
    \\
    \\Read workflow:
    \\1. `symbols` on a file for its outline, then `read` the declarations you need by name (symbol: 'Type.method') rather than whole files;
    \\   `context` right after reading a file the first time (where its names come from).
    \\2. `search` to find a declaration by (part of) its name; `definition` / `references` for a name on a given line;
    \\   `grep` for text (it says which declaration each match is in; only: code / comments / strings).
    \\3. `api` for what a module offers (std.io, std.core.collections.list, or a path) instead of reading its whole source.
    \\4. `types` for the inferred type of every name on some lines.
    \\
    \\Edit workflow:
    \\1. Before changing a declaration, `references` to find every use; `rename` renames a name and its uses across the package.
    \\2. `edit` replaces exact text (scope it with symbol), or replaces / deletes / inserts next to a whole declaration; several edits
    \\   in one call are all made or none. It checks the edited files itself; `explain` an error code you don't know; `fix` applies the machine fixes;
    \\   `actions` lists quick fixes and refactorings at a place (apply one by number).
    \\3. `format` before finishing; `test` runs a file's test blocks, `run` / `build` a program with pub fn main.
    \\
    \\Debug workflow (basalt's own debugger, Windows and Linux):
    \\1. `debug_start` with a .bsl program (built with debug info first) and breakpoints ('main.bsl:12', 'parse', 'main.bsl:30 if n >= 3', 'main.bsl:30 log n={n}': prints and keeps running);
    \\   it stops at the first breakpoint and shows the call stack, the source around the line, the locals and the program's output.
    \\2. `debug_step` (next / into / finish / continue, or until: 'main.bsl:30'), `debug_eval` for variables, calling the program's functions (`add(1, n)`) or raw
    \\   debugger commands, `debug_view` to look again.
    \\3. `debug_breakpoints` adds or removes breakpoints; `debug_stop` ends the program.
;

// ---------------------------------------------------------------- 工具的参数和列表

pub const FileArgs = struct {
    file: []const u8,
    hints: bool = true, // 提示级的也列（只列这个文件自己的）；edit 改完自带的检查不要
};

// check / symbols：一个文件或几个
const FilesArgs = struct {
    file: ?[]const u8 = null,
    files: ?[]const []const u8 = null,
};

// 文件里的一个位置：第几行上叫 name 的名字（同一行有几个时给 column）
const NamePlace = struct {
    line: i64,
    name: []const u8,
    column: ?i64 = null,
};

// definition / references：一个位置（line、name），或者同一个文件里的几个（at）
const LookupArgs = struct {
    file: []const u8,
    line: ?i64 = null,
    name: ?[]const u8 = null,
    column: ?i64 = null,
    at: ?[]const NamePlace = null,
    here: ?bool = null, // references：只看声明所在的包，不去工作区里别的包找
};

const SearchArgs = struct {
    file: []const u8 = "", // 不写：当前目录底下的和标准库；也能是文件夹、std.io 这样的
    query: []const u8,
};

const ContextArgs = struct {
    file: []const u8,
    all: bool = false,
};

const ApiArgs = struct {
    module: []const u8,
    name: ?[]const u8 = null,
};

// search 的一项：名字对上的程度（0 一样、1 开头、2 从一个词开始含着、3 照词头、4 夹在词中间：Properties 里的 rope），同一档里近的先（0 同一个包、1 别的包、2 标准库），
// 再是名字短的先
const Hit = struct {
    rank: u8,
    far: u8,
    len: usize,
    d: code_index.Decl,

    fn less(x: *const Hit, y: *const Hit) bool {
        if (x.rank != y.rank) return x.rank < y.rank;
        return if (x.far != y.far) x.far < y.far else x.len < y.len;
    }
};

pub fn match_rank(name: []const u8, q: []const u8) ?u8 {
    if (ascii.eql_ignore_case(name, q)) return 0;
    if (name.len >= q.len and ascii.eql_ignore_case(name[0..q.len], q)) return 1;
    var inside = false;
    var i: usize = 1;
    while (i + q.len <= name.len) : (i += 1) {
        if (!ascii.eql_ignore_case(name[i .. i + q.len], q)) continue;
        if (at_word(name, i)) return 2;
        inside = true;
    }
    return if (matches_words(name, q)) 3 else if (inside) 4 else null;
}

// 别的模块里的声明在 me 里是怎么看得见的
fn how_visible(me: *const load.Unit, unit: u32, u: *const load.Unit) []const u8 {
    for im in me.imports.items {
        if (im.target.unit == unit) return "imported";
    }
    for x in me.siblings.items {
        if (x == unit) return if (u.is_index) "the folder's index.bsl" else "same folder: no import needed";
    }
    return "through an import or an auto import";
}

const TypesArgs = struct {
    file: []const u8,
    line: i64,
    end_line: ?i64 = null,
};

const RenameArgs = struct {
    file: []const u8,
    line: i64,
    name: []const u8 = "", // 给了 column 时可以不写：那一列上写的名字
    new_name: []const u8,
    column: ?i64 = null,
    dry_run: bool = false,
    here: ?bool = null, // 只改声明所在的包，不去工作区里别的包改
};

const MoveArgs = struct {
    from: []const u8,
    to: []const u8,
    names: ?[]const []const u8 = null, // 只挪这几个声明（Vec、a..b）
    dry_run: bool = false,
};

const PlaceArgs = struct {
    file: []const u8,
    line: i64,
    column: i64,
};

const ActionArgs = struct {
    file: []const u8,
    line: i64,
    column: ?i64 = null,
    end_line: ?i64 = null,
    end_column: ?i64 = null,
    apply: ?i64 = null,
};

// 实参按 T 读（键照工具的 JSON Schema 原样）；不对时记下出错（说是哪个字段）、给 null
fn parse_args(T: type, a: mem.Allocator, name: []const u8, raw: []const u8, out: *Lines) ?T {
    var d = json.Diagnostic{};
    if (json.parse_diag(T, a, raw, .{}, &d)) |v| {
        return v;
    } else |e| {
        out.fail($"invalid arguments for '{name}': {#error_name(e)} at {d.path()}");
        return null;
    }
}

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

// tools/list 的回答：描述、参数的 JSON Schema
const tool_list = [_]mcp.protocol.Tool{
    .{ .name = "read",
        .description = "Read basalt source with line numbers: declarations by name ('Form.render', 'State.clear', just 'render', a test's name) together with the comment above them, a line range, or a whole file (a long file gives its outline instead: every declaration with its lines). Several symbols and files per call; a name that is not in the file but is declared in another file of the same folder is read from there. Works on any text file by line; declarations need a .bsl file (they come from the syntax tree, so the file may have errors).",
        .input_schema = .{ .text =
            \\{"properties":{"end_line":{"description":"Last line (default: 60 lines from 'line')","type":"integer"},"file":{"description":"Path of the file (relative to the server's working directory or absolute)","type":"string"},"items":{"description":"Several reads at once, each {file, symbol | symbols | line, end_line}","items":{"properties":{"end_line":{"type":"integer"},"file":{"type":"string"},"line":{"type":"integer"},"symbol":{"type":"string"},"symbols":{"items":{"type":"string"},"type":"array"}},"required":["file"],"type":"object"},"type":"array"},"line":{"description":"First 1-based line of a range","type":"integer"},"symbol":{"description":"A declaration: its dotted path (Type.method, Type.field), the last part of it, or a test's name","type":"string"},"symbols":{"description":"Several declarations of the file","items":{"type":"string"},"type":"array"}},"type":"object"}
        } },
    .{ .name = "edit",
        .description = "Change files by exact text: 'old' must be in the file exactly once (all=true replaces every one) and is replaced by 'new'; 'symbol' narrows the search to one declaration. With 'symbol' and no 'old', 'new' replaces that whole declaration (its doc comment stays unless 'new' starts with a comment; an empty 'new' deletes both), or is inserted before / after it ('place'). A file that doesn't exist is created from 'new'. All the edits of one call are made or none is; then the edited .bsl files are checked and their problems listed. Keeps CRLF and BOM.",
        .input_schema = .{ .text =
            \\{"properties":{"all":{"description":"Replace every occurrence of 'old'","type":"boolean"},"check":{"description":"Check the edited .bsl files afterwards (default true)","type":"boolean"},"dry_run":{"description":"Say what would change without writing","type":"boolean"},"edits":{"description":"Several edits at once (any files), each {file, old, new, symbol, place, all}","items":{"properties":{"all":{"type":"boolean"},"file":{"type":"string"},"new":{"type":"string"},"old":{"type":"string"},"place":{"type":"string"},"symbol":{"type":"string"}},"required":["file"],"type":"object"},"type":"array"},"file":{"description":"Path of the file (relative to the server's working directory or absolute)","type":"string"},"new":{"description":"The new text (with its indentation and the blank lines you want)","type":"string"},"old":{"description":"The exact text to replace, with enough around it to be the only one","type":"string"},"place":{"description":"With 'symbol' and no 'old': replace (default), before or after the declaration","type":"string"},"symbol":{"description":"A declaration (dotted path, its last part, or a test's name): the scope of 'old', or what 'new' replaces","type":"string"}},"type":"object"}
        } },
    .{ .name = "grep",
        .description = "Find text (or a regular expression) in a file or a folder's .bsl files: each matching line with its number and the declaration it is in. 'only' keeps matches in code, in comments or in string literals. Folders starting with '.', basalt-out, node_modules build output (a 'build' folder with no .bsl directly in it) and what .gitignore ignores are skipped. For declarations by name use search; for the uses of a name use references.",
        .input_schema = .{ .text =
            \\{"properties":{"context":{"description":"Lines to show before and after each match (at most 10)","type":"integer"},"files_only":{"description":"Only the files and how many lines match","type":"boolean"},"glob":{"description":"Which files of a folder: '*.bsl' (default), '*.md', '*' or several separated by commas; with a '/' it is matched against the path","type":"string"},"ignore_case":{"type":"boolean"},"only":{"description":"code, comments or strings (.bsl files)","type":"string"},"path":{"description":"A file or a folder (default: the server's working directory)","type":"string"},"paths":{"description":"Several files or folders instead of 'path'","items":{"type":"string"},"type":"array"},"pattern":{"description":"Plain text; a\\|b matches either","type":"string"},"patterns":{"description":"Several: a line matching any of them","items":{"type":"string"},"type":"array"},"regex":{"description":"The pattern is a regular expression (RE2 syntax); default is plain text","type":"boolean"}},"type":"object"}
        } },
    .{ .name = "search",
        .description = "Find declarations by name (types, functions, methods, constants, fields, enum members) in a file and everything it imports, std included, or (no file) in every .bsl file of this folder and std: exact matches first, then prefix, substring and fuzzy matches; one line each, 'file:line:col: kind name  | the declaration line'.",
        .input_schema = .{ .text =
            \\{"properties":{"file":{"description":"A .bsl file to start from (its package and imports are searched); a folder or a module (std.io) searches the files in it; left out: this folder and std","type":"string"},"query":{"description":"A name or part of one (case-insensitive; 'rdfl' finds read_file)","type":"string"}},"required":["query"],"type":"object"}
        } },
    .{ .name = "context",
        .description = "The names a file uses that are declared in other modules of its package, grouped by the file that declares them, with how each is visible (imported; same folder, which needs no import in basalt; the folder's index.bsl). Use it right after reading a file for the first time.",
        .input_schema = .{ .text =
            \\{"properties":{"all":{"description":"Also list names from other packages and std (default: only this package)","type":"boolean"},"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"}},"required":["file"],"type":"object"}
        } },
    .{ .name = "api",
        .description = "The public API of a module: re-exports (pub import), function signatures, types with their fields and pub methods, constants, each with the first sentence of its doc comment. Takes the name an import would use (std.io, or a dependency of the package in the server's working directory) or the path of a .bsl file or a package folder; with 'name' only that declaration (or several: 'Client, FetchOptions'), followed through re-exports.",
        .input_schema = .{ .text =
            \\{"properties":{"module":{"description":"A module name as in an import (std.io, std.core.text.str, a dependency like ui.kit), or a path to a .bsl file or a folder with index.bsl","type":"string"},"name":{"description":"Only this declaration (a type, function or constant the module offers); several with commas","type":"string"}},"required":["module"],"type":"object"}
        } },
    .{ .name = "check",
        .description = "Check a basalt file and what it imports: one line per diagnostic, file:line:col: error[CODE]: message (notes and machine fixes under it).",
        .input_schema = .{ .text =
            \\{"properties":{"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"},"files":{"description":"Several files at once","items":{"type":"string"},"type":"array"}},"type":"object"}
        } },
    .{ .name = "types",
        .description = "Print lines of a file with the type of every name on each line, and the inferred type of variables written without one.",
        .input_schema = .{ .text =
            \\{"properties":{"end_line":{"description":"Last line (default: line; at most 100 lines)","type":"integer"},"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"},"line":{"description":"First 1-based line","type":"integer"}},"required":["file","line"],"type":"object"}
        } },
    .{ .name = "definition",
        .description = "Where a name on a given line is declared, with its type, the declaration's source line and its doc comment (the comment right above it: text, @param, @return, @error).",
        .input_schema = .{ .text =
            \\{"properties":{"at":{"description":"Several places in the file at once, instead of line / name / column","items":{"properties":{"column":{"type":"integer"},"line":{"type":"integer"},"name":{"type":"string"}},"required":["line","name"],"type":"object"},"type":"array"},"column":{"description":"Optional 1-based column, to pick one of several uses of the name on the line","type":"integer"},"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"},"line":{"description":"1-based line","type":"integer"},"name":{"description":"The name on that line","type":"string"}},"required":["file"],"type":"object"}
        } },
    .{ .name = "references",
        .description = "Every use of the declaration that a name on a given line refers to: in its package, and in the other packages of the workspace (basalt.workspace.jsonc) that depend on it. For an interface or one of its methods it also lists what implements it (the types that satisfy it, or their methods).",
        .input_schema = .{ .text =
            \\{"properties":{"at":{"description":"Several places in the file at once, instead of line / name / column","items":{"properties":{"column":{"type":"integer"},"line":{"type":"integer"},"name":{"type":"string"}},"required":["line","name"],"type":"object"},"type":"array"},"column":{"description":"Optional 1-based column, to pick one of several uses of the name on the line","type":"integer"},"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"},"here":{"description":"Only the declaration's own package: don't look in the workspace's other packages","type":"boolean"},"line":{"description":"1-based line","type":"integer"},"name":{"description":"The name on that line (can be left out when column is given: the name written there)","type":"string"}},"required":["file"],"type":"object"}
        } },
    .{ .name = "symbols",
        .description = "The declarations of a file with their kinds; members of structs, enums and unions indented.",
        .input_schema = .{ .text =
            \\{"properties":{"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"},"files":{"description":"Several files at once","items":{"type":"string"},"type":"array"}},"type":"object"}
        } },
    .{ .name = "rename",
        .description = "Rename a local, parameter, function, method, global, type, field, enum member or union variant (the name on a given line) together with every use in its package and in the workspace's other packages that use it, and write the files; dry_run lists the places only. Refused: names in std or a downloaded package, interface methods, modules, and pub names in a file outside any package.",
        .input_schema = .{ .text =
            \\{"properties":{"column":{"description":"Optional 1-based column, to pick one of several uses of the name on the line","type":"integer"},"dry_run":{"type":"boolean"},"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"},"here":{"description":"Only the declaration's own package: don't rename in the workspace's other packages","type":"boolean"},"line":{"description":"1-based line","type":"integer"},"name":{"description":"The name on that line","type":"string"},"new_name":{"type":"string"}},"required":["file","line","new_name"],"type":"object"}
        } },
    .{ .name = "move",
        .description = "Move a .bsl file or a whole folder to another folder of its package (or give it another name): imports of it everywhere in the package, its own relative imports and #embed_file paths change with it, and names that were visible only because the files shared a folder get an import. With names: move only those top-level declarations of the file to another file of the same folder (new, or appended to); their comments go with them, the imports they use are copied, and what both files now need becomes pub. Writes the files; dry_run lists the edits only.",
        .input_schema = .{ .text =
            \\{"properties":{"dry_run":{"type":"boolean"},"from":{"description":"Path of the .bsl file or the folder (relative to the server's working directory or absolute)","type":"string"},"names":{"description":"Move only these top-level declarations: names, or 'first..last' for everything from one to the other","items":{"type":"string"},"type":"array"},"to":{"description":"The folder to move it into, or its new path (a file's ends in .bsl; a folder's is one that doesn't exist yet)","type":"string"}},"required":["from","to"],"type":"object"}
        } },
    .{ .name = "actions",
        .description = "Quick fixes and refactorings on a line or a range (like an editor's light bulb): numbered, with each edit they make (file:line:col: insert / replace / delete). Give apply (a number from the list) to make that one's edits and write the files. Extract-into-a-constant needs the range to be exactly one expression (give column and end_column).",
        .input_schema = .{ .text =
            \\{"properties":{"apply":{"description":"Number of the action to apply (from a previous call's list)","type":"integer"},"column":{"description":"Optional 1-based column where the range starts (default: start of the line)","type":"integer"},"end_column":{"description":"Optional 1-based column just past the range's end (default: end of end_line)","type":"integer"},"end_line":{"description":"Optional last line of the range (default: line)","type":"integer"},"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"},"line":{"description":"1-based line","type":"integer"}},"required":["file","line"],"type":"object"}
        } },
    .{ .name = "complete",
        .description = "What can be written at a position (like an editor's completion): one line per name, 'label  kind  detail' (members after a '.', names in scope, keywords, builtins after '#', attributes after '@').",
        .input_schema = .{ .text =
            \\{"properties":{"column":{"description":"1-based column (counted in code points) of the cursor","type":"integer"},"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"},"line":{"description":"1-based line","type":"integer"}},"required":["file","line","column"],"type":"object"}
        } },
    .{ .name = "build",
        .description = "Build a program (the file has pub fn main) into basalt-out/; its diagnostics if it doesn't compile.",
        .input_schema = .{ .text =
            \\{"properties":{"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"},"release":{"description":"Optimize","type":"boolean"}},"required":["file"],"type":"object"}
        } },
    .{ .name = "run",
        .description = "Build and run a program: its output (stdout, then stderr) and exit code; 120 s timeout for building and running. A panic prints 'panic: …' and a stack trace.",
        .input_schema = .{ .text =
            \\{"properties":{"args":{"description":"Arguments for the program","items":{"type":"string"},"type":"array"},"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"},"release":{"type":"boolean"}},"required":["file"],"type":"object"}
        } },
    .{ .name = "test",
        .description = "Build and run the test blocks of a file: one line per test ('ok   NAME' / 'FAIL NAME  (file:line)' with the failed #expect and its values above it), a summary and the exit code.",
        .input_schema = .{ .text =
            \\{"properties":{"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"},"filter":{"description":"Only tests whose name contains this (or any of these)","items":{"type":"string"},"type":["string","array"]},"release":{"type":"boolean"}},"required":["file"],"type":"object"}
        } },
    .{ .name = "explain",
        .description = "What an error code (S021, L004, P001, B002, C001…) means, with examples.",
        .input_schema = .{ .text =
            \\{"properties":{"code":{"type":"string"}},"required":["code"],"type":"object"}
        } },
    .{ .name = "format",
        .description = "Format a .bsl file in basalt's one format (whitespace only); check lists whether it would change instead of writing.",
        .input_schema = .{ .text =
            \\{"properties":{"check":{"type":"boolean"},"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"}},"required":["file"],"type":"object"}
        } },
    .{ .name = "fix",
        .description = "Apply the machine fixes the diagnostics carry (unused imports, unused locals, unused results) to the file's package; dry_run lists them.",
        .input_schema = .{ .text =
            \\{"properties":{"dry_run":{"type":"boolean"},"file":{"description":"Path of the .bsl file (relative to the server's working directory or absolute)","type":"string"}},"required":["file"],"type":"object"}
        } },
    .{ .name = "debug_start",
        .description = "Start a program under basalt's own debugger (Windows and Linux; no LLDB), set breakpoints, run until the first stop or exit, and show where it stopped: call stack, source around the line, local variables and the program's output. A .bsl file is built with debug info first; 'pid' attaches to a running process instead. One session at a time: starting again ends the old one.",
        .input_schema = .{ .text =
            \\{"properties":{"program":{"description":"A .bsl file with pub fn main (built first) or an executable built with debug info","type":"string"},"pid":{"description":"Attach to this running process instead of starting a program (debug_stop lets it go on)","type":"integer"},"args":{"description":"Command-line arguments","items":{"type":"string"},"type":"array"},"breakpoints":{"description":"'file.bsl:LINE', a function name or 'file.bsl:FUNCTION', optionally followed by ' if CONDITION' (x >= 2) and / or ' log MESSAGE' (a log point: prints the message with {expressions} filled in and keeps running instead of stopping)","items":{"type":"string"},"type":"array"},"stop_on_entry":{"description":"Don't run: just start and set the breakpoints","type":"boolean"},"stdin":{"description":"Text for the program's standard input (it reads end-of-input after it; without this it reads end-of-input at once)","type":"string"},"stdin_open":{"description":"Keep the standard input open after 'stdin': write more with the debug_eval commands 'input LINE' and close it with 'eof'","type":"boolean"}},"type":"object"}
        } },
    .{ .name = "debug_step",
        .description = "Resume the debugged program: continue, next (step over a line), into (step into), finish (step out) or step (one instruction); count repeats it. until runs to a place instead (a temporary breakpoint, removed when it stops); jump moves the next statement to a line of the same function without running anything (go back and run it again, skip a line). Shows the same view as debug_start.",
        .input_schema = .{ .text =
            \\{"properties":{"action":{"description":"continue, next (default), into, finish or step","type":"string"},"count":{"description":"Repeat this many times (stops early when the program exits)","type":"integer"},"until":{"description":"Run to this place and stop there: 'main.bsl:30' or a function name (instead of action)","type":"string"},"jump":{"description":"Set the next statement to this line, '30' or 'main.bsl:30' (instead of action): nothing runs, variables keep their values","type":"string"}},"type":"object"}
        } },
    .{ .name = "debug_eval",
        .description = "Print variables or expressions in the stopped program (a local, a parameter, fields: x, p.name, items[3]), call one of its functions (add(1, n), list.len(), greet(\"bob\"), twice(i32)(4): it really runs, side effects stay) or run raw debugger commands (bt, threads, into NAME to step into that call of the line and run the others, reg for the registers, x WHERE BYTES for memory at a variable, register or 0x address, disas for the machine code around here, set NAME = VALUE, watch NAME, frame N, input LINE and eof for the program's standard input when debug_start had stdin_open, help).",
        .input_schema = .{ .text =
            \\{"properties":{"expressions":{"items":{"type":"string"},"type":"array"},"commands":{"items":{"type":"string"},"type":"array"},"frame":{"description":"Select this frame of the call stack first","type":"integer"}},"type":"object"}
        } },
    .{ .name = "debug_view",
        .description = "Show the debug session again: where it stopped, call stack, source, locals and new program output; threads=true lists the threads too.",
        .input_schema = .{ .text =
            \\{"properties":{"variables":{"description":"Show locals (default true)","type":"boolean"},"threads":{"type":"boolean"}},"type":"object"}
        } },
    .{ .name = "debug_breakpoints",
        .description = "Add or remove breakpoints in the running session (clear=true removes all first) and list them.",
        .input_schema = .{ .text =
            \\{"properties":{"add":{"description":"'file.bsl:LINE', a function name or 'file.bsl:FUNCTION', optionally ' if CONDITION' and / or ' log MESSAGE' (print it with {expressions} filled in, don't stop)","items":{"type":"string"},"type":"array"},"remove":{"description":"Breakpoint numbers","items":{"type":"string"},"type":"array"},"clear":{"type":"boolean"}},"type":"object"}
        } },
    .{ .name = "debug_stop",
        .description = "End the debug session (the program is ended) and show the rest of its output.",
        .input_schema = .{ .text =
            \\{"properties":{},"type":"object"}
        } },
};

// ---------------------------------------------------------------- 小工具

// 文字里第 line 行（从 1 数）上叫 name 的那个名字（整个词）的字节偏移；
// 给了 column（从 1 数、按码点）时挑离它最近的
fn name_at(ix: *const LineIndex, line: u32, name: []const u8, column: ?i64) ?u32 {
    const l = ix.line_text(line);
    var best: ?usize = null;
    var i: usize = 0;
    while (i + name.len <= l.len) : (i += 1) {
        if (l[i .. i + name.len] != name) continue;
        const whole = (i == 0 or !ascii.is_ident(l[i - 1]))
            and (i + name.len == l.len or !ascii.is_ident(l[i + name.len]));
        if (!whole) continue;
        const col = column;
        if (col == null) {
            best = i;
            break;
        }
        if (best) |b| {
            if ((ix.col_of(ix.line_start(line) + (i as u32)) as i64).abs_diff(col)
                    < (ix.col_of(ix.line_start(line) + (b as u32)) as i64).abs_diff(col))
                best = i;
        } else {
            best = i;
        }
    }
    const b = best ?? return null;
    return ix.line_start(line) + (b as u32);
}

// 第 line 行第 column 列（都从 1 数，列按码点）上写的那个名字开头的字节偏移；光标紧跟在名字后面的也算
fn word_at(ix: *const LineIndex, line: u32, column: i64) ?u32 {
    const l = ix.line_text(line);
    var i: usize = 0;
    var col: i64 = 1;
    while (i < l.len and col < column) {
        i += 1;
        while (i < l.len and l[i] & 0xC0 == 0x80) i += 1;
        col += 1;
    }
    if (col != column) return null; // 这一行没有这么多列
    if (i == l.len or !ascii.is_ident(l[i])) {
        if (i == 0 or !ascii.is_ident(l[i - 1])) return null;
        i -= 1;
    }
    while (i > 0 and ascii.is_ident(l[i - 1])) i -= 1;
    return ix.line_start(line) + (i as u32);
}

// 几个名字用 ", " 连起来
fn join(a: mem.Allocator, names: []const []const u8) []const u8 {
    var out = List(u8).init(a);
    for n, i in names, [0..) {
        if (i != 0) out.append_slice(", ");
        out.append_slice(n);
    }
    return out.to_owned_slice();
}

// text 里从 at 开始的那个名字
fn word(text: []const u8, at: u32) []const u8 {
    var e = at as usize;
    while (e < text.len and ascii.is_ident(text[e])) e += 1;
    return text[at..e];
}

// 改法后面说怎么套上
fn applies(guess: bool) []const u8 {
    return if (guess) "a guess: basalt fix --guesses applies it" else "basalt fix applies it";
}

// 模块 from 底下哪个模块对外有 name：最浅的那个（转出它的那一层 index.bsl）；没有是 null
fn deeper(a: mem.Allocator, p: *const load.Program, from: []const u8, name: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    for *u, i in p.units.items, [0 as u32 ..) {
        if (!u.is_index or u.prefix.len <= from.len + 1 or !u.prefix.starts_with(from) or u.prefix[from.len] != '.')
            continue;
        if (best != null and best.len <= u.prefix.len) continue;
        if (docgen.named_outline(a, p, i, name) != null) best = u.prefix;
    }
    return best;
}

fn same_prefix(x: []const u8, y: []const u8) bool {
    if (x.len != y.len) return false;
    for c, i in x, [0..) {
        if (c == y[i]) continue;
        if (builtin.os != .windows) return false;
        if (ascii.to_lower(c) != ascii.to_lower(y[i])) return false;
    }
    return true;
}

// 第 line 行（从 1 数）第 column 列（从 1 数、按码点）的字节偏移；行在文字外是 null，列超过行尾时是行尾
fn offset_at(ix: *const LineIndex, line: i64, column: i64) ?u32 {
    if (line < 1 or line > (ix.count() as i64)) return null;
    const l = ix.line_text(line as u32);
    var col: i64 = 1;
    var i: usize = 0;
    while (i < l.len and col < column) : (i += 1) {
        if (i + 1 >= l.len or (l[i + 1] & 0xC0) != 0x80) col += 1;
    }
    return ix.line_start(line as u32) + (i as u32);
}

// 第 line 行的行尾（不含换行）的字节偏移
fn line_end(ix: *const LineIndex, line: i64) ?u32 {
    if (line < 1 or line > (ix.count() as i64)) return null;
    return ix.line_start(line as u32) + (ix.line_text(line as u32).len as u32);
}

// 一处改动的说法：insert "…" / delete "…" / replace "…" with "…"（换行写成 \n，长的截断）
fn describe(an: *const analysis.Analysis, a: mem.Allocator, e: queries.RenameEdit) []const u8 {
    const old = an.text_of(e.at.unit).bytes[e.at.begin..e.at.end];
    if (old.len == 0) return fmt.alloc_print(a, $"insert {short(a, e.text)}");
    if (e.text.len == 0) return fmt.alloc_print(a, $"delete {short(a, old)}");
    return fmt.alloc_print(a, $"replace {short(a, old)} with {short(a, e.text)}");
}

fn short(a: mem.Allocator, s: []const u8) []const u8 {
    var out = List(u8).init(a);
    out.push('"');
    const shown = clip(s, 120); // 不从一个字中间断开
    for c in shown {
        if (c == '\n') out.append_slice("\\n") else if (c == '"') out.append_slice("\\\"") else out.push(c);
    }
    if (shown.len < s.len) out.append_slice("…");
    out.push('"');
    return out.to_owned_slice();
}

// ---------------------------------------------------------------- 命令行（给代理：同名的工具，输出一样，不限行数）

// basalt 的这几个命令由 cli 做（main.bsl 按它分派；客户端交给常驻进程）
pub fn is_command(what: []const u8) bool {
    for c in ([_][]const u8{
        "def", "refs", "types", "symbols", "rename", "mv", "actions", "complete", "search", "context", "api", "read",
        "grep",
        "edit"
    }) {
        if (c == what) return true;
    }
    return false;
}

const cli_usage =
    \\usage (lines and columns count from 1, columns in code points; a range is FILE:LINE[:COL]-LINE[:COL]):
    \\  basalt def FILE:LINE[:COL] [NAME]         where NAME on that line is declared: its type, the line, its doc comment
    \\                                            (with COL, NAME can be left out: the name written there; refs and rename too)
    \\  basalt refs FILE:LINE[:COL] [NAME] [--here]   every use of what NAME on that line refers to: in its package and in
    \\                                            the workspace's packages that use it (--here: only its own package)
    \\  basalt types FILE:LINE[-LINE]             those lines with the type of every name on them (at most 100 lines)
    \\  basalt symbols FILE                       the file's declarations, members indented
    \\  basalt rename FILE:LINE[:COL] [NAME] NEW [--dry-run] [--here]   rename it and every use, in its package and in the
    \\                                            workspace's packages that use it (--here: only its own package), writing the files
    \\  basalt mv FILE.bsl FOLDER|NEW.bsl [--dry-run]   move a file inside its package: imports of it, its own and names the
    \\                                            two folders' files saw without an import change with it
    \\  basalt mv FILE.bsl OTHER.bsl --names=A,B,C..D [--dry-run]   move those top-level declarations (C..D: everything from C to
    \\                                            D) to another file of the folder: new, or added at its end
    \\  basalt actions FILE:LINE[:COL][-LINE[:COL]] [--apply=N]   quick fixes and refactorings there; --apply=N makes the edits of number N
    \\  basalt complete FILE:LINE:COL             what can be written at that position
    \\  basalt search [WHERE] QUERY               declarations whose name matches QUERY: in this folder and std, or WHERE is
    \\                                            a FILE (it and what it imports), a folder, a module (std.io)
    \\  basalt context FILE [--all]               names FILE uses from other modules of its package, and how they're visible
    \\  basalt api MODULE [NAME …]                the public API of a module (std.io, a dependency like ui.kit, a .bsl file or a
    \\                                            folder), or of one name in it
    \\
++ files_usage;

/// cmd 这一个命令的用法（--help、写错了实参时）：只有它的几行，不打整张表
pub fn usage_of(a: mem.Allocator, cmd: []const u8) []const u8 {
    var out: RawList(u8) = .{};
    out.append_slice(a, "usage (lines and columns count from 1, columns in code points):\n");
    const head = fmt.alloc_print(a, $"  basalt {cmd} ");
    var on = false;
    for line in cli_usage.lines() {
        on = line.starts_with(head) or (on and line.starts_with("     ")); // 接着上一行写的说明
        if (!on) continue;
        out.append_slice(a, line);
        out.push(a, '\n');
    }
    return out.to_owned_slice(a);
}

// 位置：文件:行[:列][-行[:列]]（文件名里可以有 : 和 -：从后往前认）
const Place = struct {
    file: []const u8,
    line: i64,
    column: ?i64 = null,
    end_line: ?i64 = null,
    end_column: ?i64 = null
};

fn parse_place(s: []const u8) ?Place {
    var head = s;
    var end_line: ?i64 = null;
    var end_column: ?i64 = null;
    if (s.last_index_of("-")) |k| {
        if (line_col(s[k + 1 ..])) |r| {
            head = s[0..k];
            end_line = r.line;
            end_column = r.column;
        }
    }
    const c1 = head.last_index_of(":") ?? return null;
    const n1 = number(head[c1 + 1 ..]) ?? return null;
    const before = head[0..c1];
    if (before.last_index_of(":")) |c0| {
        if (number(before[c0 + 1 ..])) |n0|
            return .{ .file = before[0..c0], .line = n0, .column = n1, .end_line, .end_column };
    }
    return .{ .file = before, .line = n1, .end_line, .end_column };
}

const LineCol = struct { line: i64, column: ?i64 };

fn line_col(s: []const u8) ?LineCol {
    if (s.index_of(":")) |c| {
        return .{ .line = number(s[0..c]) ?? return null, .column = number(s[c + 1 ..]) ?? return null };
    }
    return .{ .line = number(s) ?? return null, .column = null };
}

fn number(s: []const u8) ?i64 {
    if (s.len == 0) return null;
    return fmt.parse_int(i64, s, 10) catch return null;
}

// basalt <命令> …：结果打到标准输出；出错（找不到名字、写不了文件……）是退出码 1，用法不对是 2
pub fn cli(a: mem.Allocator, cmd: []const u8, argv: []const []const u8) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tools = Tools.init(io.blocking(), a) catch return 1;
    defer tools.deinit();
    // 常驻进程里上一条命令查完的接着用（请求一次一个）；这一条的 BASALT_HOME 不一样就先放掉
    const home: []const u8 = (process.env_var(al, "BASALT_HOME") catch null) ?? "";
    if (process_live.home != home) {
        process_live.drop(a);
        process_live.home = mem.dupe(a, u8, home);
    }
    tools.shared = &process_live;
    var out = Lines{ .a = al, .unlimited = true };
    if (cmd == "read" or cmd == "grep" or cmd == "edit") {
        if (!files_cli(&tools, al, cmd, argv, &out)) {
            io.eprint(usage_of(al, cmd));
            return 2;
        }
        io.println(out.text());
        return if (out.failed) 1 else 0;
    }
    var pos = List([]const u8).init(al);
    defer pos.deinit();
    var dry_run = false;
    var all = false;
    var here = false;
    var apply: ?i64 = null;
    var names: ?[]const []const u8 = null;
    for x in argv {
        if (x == "--dry-run") {
            dry_run = true;
        } else if (x == "--here") {
            here = true;
        } else if (x == "--all") {
            all = true;
        } else if (cmd == "mv" and x.starts_with("--names=")) {
            names = seq.of(x["--names=".len..].split(",")).collect(al).items;
        } else if (x.starts_with("--apply=")) {
            const found_apply = number(x["--apply=".len..]);
            if (found_apply == null) {
                io.eprint(usage_of(al, cmd));
                return 2;
            }
            apply = found_apply;
        } else {
            pos.push(x);
        }
    }
    const want: usize = if (cmd == "def" or cmd == "refs" or cmd == "search" or cmd == "mv") 2
        else if (cmd == "rename") 3 else 1;
    // def / refs / rename：位置带着列的可以不写名字（就是那一列上写的那个）
    if ((cmd == "def" or cmd == "refs" or cmd == "rename") and pos.items.len + 1 == want and pos.items.len != 0) {
        if (parse_place(pos.items[0])) |p| {
            if (p.column != null) pos.insert(1, "");
        }
    }
    if (cmd == "search") {
        if (pos.items.len == 1) pos.insert(0, "");
        // 反着写的（basalt search Watcher std.io）：后面那个才是地方
        if (pos.items.len == 2 and tools.is_place(al, pos.items[1]) and !tools.is_place(al, pos.items[0]))
            .{ pos.items[0], pos.items[1] } = .{ pos.items[1], pos.items[0] };
    }
    if (pos.items.len != want and !(cmd == "api" and pos.items.len >= 2)) {
        io.eprint(usage_of(al, cmd));
        return 2;
    }
    if (cmd == "symbols") {
        symbols_tool(&tools, al, pos.items[0], &out);
    } else if (cmd == "search") {
        tools.search(al, .{ .file = pos.items[0], .query = pos.items[1] }, &out);
    } else if (cmd == "mv") {
        tools.move(al, .{ .from = pos.items[0], .to = pos.items[1], .names, .dry_run }, &out);
    } else if (cmd == "context") {
        tools.context(al, .{ .file = pos.items[0], .all }, &out);
    } else if (cmd == "api") {
        const only = if (pos.items.len > 1) pos.items[1..].join(al, ",") else null;
        tools.api(al, .{ .module = pos.items[0], .name = only }, &out);
    } else {
        const p = parse_place(pos.items[0]);
        if (p == null) {
            io.eprintln($"error: write the place as FILE:LINE[:COLUMN] (got '{pos.items[0]}')");
            return 2;
        }
        if (cmd == "types") {
            tools.types(al, .{ .file = p.file, .line = p.line, .end_line = p.end_line }, &out);
        } else if (cmd == "def" or cmd == "refs") {
            tools.lookup(
                al,
                cmd == "def",
                .{ .file = p.file, .line = p.line, .name = pos.items[1], .column = p.column, .here },
                &out
            );
        } else if (cmd == "rename") {
            tools.rename(
                al,
                .{
                    .file = p.file,
                    .line = p.line,
                    .name = pos.items[1],
                    .new_name = pos.items[2],
                    .column = p.column,
                    .dry_run,
                    .here
                },
                &out
            );
        } else if (cmd == "actions") {
            tools.actions(
                al,
                .{
                    .file = p.file,
                    .line = p.line,
                    .column = p.column,
                    .end_line = p.end_line,
                    .end_column = p.end_column,
                    .apply
                },
                &out
            );
        } else {
            const column = p.column;
            if (column == null) {
                io.eprintln($"error: complete needs FILE:LINE:COLUMN");
                return 2;
            }
            tools.complete(al, .{ .file = p.file, .line = p.line, .column }, &out);
        }
    }
    io.println(out.text());
    return if (out.failed) 1 else 0;
}

// ---------------------------------------------------------------- 测试

import builtin;
import std.core.testing;
import std.jsonrpc.framing;
import basalt.pkg.packages;

const Seen = struct {
    id: i64,
    result: ?json.Value = null,
};

test "MCP 服务器：check / definition / references / symbols / types / rename 查分析，explain 起 basalt" {
    const a = testing.allocator();
    var tools = try Tools.init(io.blocking(), a);
    defer tools.deinit();
    // 直接启动 build --test 产物时没有 BASALT_LIB。这里只在能定位独立编译器时发送 explain，
    // 否则 Tools.init 保留的测试程序路径会让子进程再次运行这组测试。
    const lib = try process.env_var(a, "BASALT_LIB");
    defer { if (lib) |x| mem.free(a, x); }
    var can_explain = false;
    if (lib) |x| {
        const name = fmt.alloc_print(a, $"basalt{io.path.exe_suffix}");
        const compiler = io.path.sibling(a, x, name);
        can_explain = compiler != tools.exe and x.len != 0;
        mem.free(a, tools.exe);
        tools.exe = compiler; // 归 tools（deinit 放）
        mem.free(a, name);
    }

    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try io.TempDir.create(a, "basalt-mcp-test");
    defer tmp.deinit();
    const dir = tmp.path; // 分隔符是 /：直接放进 JSON 的字符串里
    const file = fmt.alloc_print(al, $"{dir}/main.bsl");
    try io.write_file(
        io.blocking(), file,
        "const answer: u32 = 42;\n\npub fn main() void {\n    const x = answer + nope;\n    _ = x;\n}\n"
    );
    const file2 = fmt.alloc_print(al, $"{dir}/clean.bsl"); // 没有错的：types、rename 用
    try io.write_file(
        io.blocking(), file2,
        "const answer: u32 = 42;\n\npub fn main() void {\n    const y = answer + 1;\n    _ = y;\n}\n"
    );
    const msgs = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"c\",\"version\":\"1\"}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{{\"name\":\"check\",\"arguments\":{{\"file\":\"{file}\"}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{{\"name\":\"definition\",\"arguments\":{{\"file\":\"{file}\",\"line\":4,\"name\":\"answer\"}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{{\"name\":\"references\",\"arguments\":{{\"file\":\"{file}\",\"line\":1,\"name\":\"answer\"}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{{\"name\":\"symbols\",\"arguments\":{{\"file\":\"{file}\"}}}}}}"
        ),
        if (can_explain) "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"explain\",\"arguments\":{\"code\":\"S001\"}}}"
            else "",
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{{\"name\":\"definition\",\"arguments\":{{\"file\":\"{file}\",\"line\":4,\"name\":\"missing\"}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{{\"name\":\"types\",\"arguments\":{{\"file\":\"{file2}\",\"line\":4}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{{\"name\":\"rename\",\"arguments\":{{\"file\":\"{file2}\",\"line\":1,\"name\":\"answer\",\"new_name\":\"reply\",\"dry_run\":true}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{{\"name\":\"check\",\"arguments\":{{\"files\":[\"{file}\",\"{file2}\"]}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\",\"params\":{{\"name\":\"definition\",\"arguments\":{{\"file\":\"{file2}\",\"at\":[{{\"line\":4,\"name\":\"answer\"}},{{\"line\":4,\"name\":\"y\"}}]}}}}}}"
        ),
    };
    var input = List(u8).init(a);
    defer input.deinit();
    for m in msgs {
        if (m.len == 0) continue;
        input.append_slice(m);
        input.push('\n');
    }
    var src = io.BytesReader.init(input.items);
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    var ow = io.ListWriter{ .list = &out, .a };
    var srv = mcp.Server.init(io.blocking(), a, src.reader(), ow.writer(), .{
        .name = "basalt (selfhost)",
        .version = "test"
    });
    defer srv.deinit();
    try srv.run(&tools as mcp.Handler);

    var got: [12]?json.Value = undefined;
    for *g in &got { g.* = null; }
    var back = io.BytesReader.init(out.items);
    var r = framing.Reader{ .r = back.reader() };
    defer r.deinit(a);
    while (try r.next(a, .newline)) |body| {
        const s = try json.parse(Seen, al, body, .{});
        got[s.id as usize] = s.result;
    }
    const check = mcp.protocol.result_text(got[2].!);
    try #expect(mcp.protocol.result_is_error(got[2].!)
        and check.contains("main.bsl:4:")
        and check.contains("error[S001]")
        and check.contains("nope"));
    const def = mcp.protocol.result_text(got[3].!);
    try #expect(def.contains("main.bsl:1:") and def.contains("const answer: u32 = 42;") and def.contains("u32"));
    const refs = mcp.protocol.result_text(got[4].!);
    try #expect(refs.contains("main.bsl:1:") and refs.contains("main.bsl:4:"));
    const syms = mcp.protocol.result_text(got[5].!);
    try #expect(syms.contains("1: const answer") and syms.contains("3: fn main"));
    if (can_explain) {
        try #expect(!mcp.protocol.result_is_error(got[6].!)
            and mcp.protocol.result_text(got[6].!).contains("Unknown name"));
    } else try #expect(got[6] == null);
    try #expect(mcp.protocol.result_is_error(got[7].!)
        and mcp.protocol.result_text(got[7].!).contains("no 'missing' on line 4"));
    try #expect(mcp.protocol.result_text(got[8].!).contains("4:     const y = answer + 1;")
        and mcp.protocol.result_text(got[8].!).contains("y: u32"));
    try #expect(mcp.protocol.result_text(got[9].!).contains("would rename 2 place(s) to 'reply'")
        and mcp.protocol.result_text(got[9].!).contains("clean.bsl:1:7: const answer: u32 = 42;"));

    // 一次几个：check 两个文件（有一个有错就算出错），definition 同一个文件里两个位置
    const both = mcp.protocol.result_text(got[10].!);
    try #expect(mcp.protocol.result_is_error(got[10].!)
        and both.contains("== ")
        and both.contains("error[S001]")
        and both.contains("no problems in"));
    const two = mcp.protocol.result_text(got[11].!);
    try #expect(two.contains("== line 4 answer")
        and two.contains("== line 4 y")
        and two.contains("const answer: u32 = 42;")
        and two.contains("const y = answer + 1;"));

    // 真改：再开一个会话跑不带 dry_run 的 rename，文件写回
    const done = mcp_rename_direct(&tools, al, file2);
    try #expect(done.contains("renamed 2 place(s) to 'reply'"));
    const after = try io.read_file(io.blocking(), al, file2);
    try #expect(after.contains("const reply: u32 = 42;") and after.contains("const y = reply + 1;"));
}

test "给代理的命令行：位置的写法；actions 列出快速修复和重构、按编号套上；complete" {
    const p = parse_place("C:/a b/x-y.bsl:12:5-14:9").!;
    try #expect(p.file == "C:/a b/x-y.bsl"
        and p.line == 12
        and p.column.! == 5
        and p.end_line.! == 14
        and p.end_column.! == 9);
    const q = parse_place("x.bsl:3").!;
    try #expect(q.file == "x.bsl" and q.line == 3 and q.column == null and q.end_line == null);
    const r = parse_place("my-file.bsl:3-7").!;
    try #expect(r.file == "my-file.bsl" and r.line == 3 and r.end_line.! == 7 and r.end_column == null);
    try #expect(parse_place("x.bsl") == null);

    const a = testing.allocator();
    var tools = try Tools.init(io.blocking(), a);
    defer tools.deinit();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try io.TempDir.create(a, "basalt-actions-test");
    defer tmp.deinit();
    const file = tmp.file(al, "act.bsl");
    try io.write_file(io.blocking(), file, "pub fn main() void {\n    const x = 1 + 2;\n    _ = x;\n}\n");
    // 第 2 行的 1 + 2（第 15 列起、第 20 列前）：能抽成常量
    var listed = Lines{ .a = al, .unlimited = true };
    tools.actions(al, .{ .file, .line = 2, .column = 15, .end_column = 20 }, &listed);
    try #expect(!listed.failed
        and listed.text().contains("1. [refactor.extract] Extract into a constant 'value'")
        and listed.text().contains("act.bsl:2:15: replace \"1 + 2\" with \"value\""));
    var applied = Lines{ .a = al };
    tools.actions(al, .{ .file, .line = 2, .column = 15, .end_column = 20, .apply = 1 }, &applied);
    try #expect(!applied.failed and applied.text().contains("applied: Extract into a constant 'value'"));
    const after = try io.read_file(io.blocking(), al, file);
    try #expect(after.contains("    const value = 1 + 2;\n    const x = value;"));
    var bad = Lines{ .a = al };
    tools.actions(al, .{ .file, .line = 2, .apply = 9 }, &bad);
    try #expect(bad.failed and bad.text().contains("apply one of"));
    // 第 4 行 `_ = x;` 的 x 后面：补全里有 x
    var done = Lines{ .a = al, .unlimited = true };
    tools.complete(al, .{ .file, .line = 4, .column = 10 }, &done);
    var found = false;
    var it = done.text().lines();
    while (it.next()) |l| found = found or l.starts_with("x  ");
    try #expect(found);
}

test "给代理的命令行：references 在接口和接口的方法上另外列出谁实现了它" {
    const a = testing.allocator();
    var tools = try Tools.init(io.blocking(), a);
    defer tools.deinit();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try io.TempDir.create(a, "basalt-impl-test");
    defer tmp.deinit();
    const file = tmp.file(al, "shapes.bsl");
    try io.write_file(
        io.blocking(), file,
        \\const Shape = interface {
        \\    fn area(self: *const Self) f32;
        \\};
        \\
        \\const Square = struct {
        \\    side: f32,
        \\
        \\    pub fn area(self: *const Square) f32 {
        \\        return self.side * self.side;
        \\    }
        \\};
        \\
        \\const Dot = struct { x: f32 };
        \\
        \\pub fn main() void {
        \\    const s = Square{ .side = 2 };
        \\    const d = Dot{ .x = 0 };
        \\    _ = (&s as *const Shape).area() + d.x;
        \\}
        \\
    );
    var on_iface = Lines{ .a = al, .unlimited = true };
    tools.lookup(al, false, .{ .file, .line = 1, .name = "Shape" }, &on_iface);
    try #expect(!on_iface.failed and on_iface.text().contains("implemented by:"));
    try #expect(on_iface.text().contains("shapes.bsl:5:7: const Square = struct {")
        and !on_iface.text().contains("Dot = struct"));
    var on_method = Lines{ .a = al, .unlimited = true };
    tools.lookup(al, false, .{ .file, .line = 2, .name = "area" }, &on_method);
    try #expect(on_method.text().contains("implemented by:") and on_method.text().contains("shapes.bsl:8:12:"));
    // 不是接口的：没有这一段
    var plain = Lines{ .a = al, .unlimited = true };
    tools.lookup(al, false, .{ .file, .line = 13, .name = "Dot" }, &plain);
    try #expect(!plain.failed and !plain.text().contains("implemented by:"));
}

test "给代理的命令行：references 算上工作区里用到它的别的包；--here 只看自己的包；给了列不用写名字" {
    const a = testing.allocator();
    var tools = try Tools.init(io.blocking(), a);
    defer tools.deinit();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try io.TempDir.create(a, "basalt-ws-refs-test");
    defer tmp.deinit();
    // 工作区：lib（声明）、app（用到它）、other（不依赖 lib，文件里碰巧也有这个词）
    try io.blocking().make_path(tmp.file(al, "lib"));
    try io.blocking().make_path(tmp.file(al, "app"));
    try io.blocking().make_path(tmp.file(al, "other"));
    try io.write_file(
        io.blocking(), tmp.file(al, "basalt.workspace.jsonc"), "{ \"members\": [\"lib\", \"app\", \"other\"] }\n"
    );
    try io.write_file(io.blocking(), tmp.file(al, "lib/package.jsonc"), "{ \"name\": \"lib\" }\n");
    try io.write_file(
        io.blocking(), tmp.file(al, "app/package.jsonc"),
        "{ \"name\": \"app\", \"deps\": { \"lib\": { \"path\": \"../lib\" } } }\n"
    );
    try io.write_file(io.blocking(), tmp.file(al, "other/package.jsonc"), "{ \"name\": \"other\" }\n");
    const file = tmp.file(al, "lib/index.bsl");
    try io.write_file(
        io.blocking(), file,
        \\pub fn twice(n: i32) i32 {
        \\    return n * 2;
        \\}
        \\
        \\pub fn four() i32 {
        \\    return twice(2);
        \\}
        \\
    );
    try io.write_file(
        io.blocking(), tmp.file(al, "app/main.bsl"),
        \\import lib;
        \\
        \\pub fn main() void {
        \\    _ = lib.twice(21);
        \\}
        \\
    );
    try io.write_file(
        io.blocking(), tmp.file(al, "other/main.bsl"), "fn twice() void {}\npub fn main() void {\n    twice();\n}\n"
    );
    var all = Lines{ .a = al, .unlimited = true };
    tools.lookup(al, false, .{ .file, .line = 1, .name = "twice" }, &all);
    try #expect(!all.failed and all.text().contains("index.bsl:6:12: return twice(2);"));
    try #expect(all.text().contains("main.bsl:4:13: _ = lib.twice(21);"));
    try #expect(all.text().contains("mention 'twice': app)") and !all.text().contains("other"));
    // --here：只有自己包里的
    var own = Lines{ .a = al, .unlimited = true };
    tools.lookup(al, false, .{ .file, .line = 1, .name = "twice", .here = true }, &own);
    try #expect(!own.failed and own.text().contains("index.bsl:6:12:") and !own.text().contains("main.bsl"));
    // 改名：别的包里用到的地方一起改；other 里碰巧同名的不动；--here 只改自己的包
    var dry = Lines{ .a = al, .unlimited = true };
    tools.rename(al, .{ .file, .line = 1, .name = "twice", .new_name = "double", .dry_run = true }, &dry);
    try #expect(!dry.failed
        and dry.text().contains("main.bsl:4:13:")
        and dry.text().contains("would rename 3 place(s)"));
    var mine = Lines{ .a = al, .unlimited = true };
    tools.rename(
        al,
        .{ .file, .line = 1, .name = "twice", .new_name = "double", .dry_run = true, .here = true },
        &mine
    );
    try #expect(!mine.failed and !mine.text().contains("main.bsl") and mine.text().contains("would rename 2 place(s)"));
    // 只给列：那一列上写的名字（列在名字中间、紧跟在名字后面都算）；那里不是名字的说一声
    var by_col = Lines{ .a = al, .unlimited = true };
    tools.lookup(al, true, .{ .file, .line = 6, .column = 14 }, &by_col);
    try #expect(!by_col.failed and by_col.text().contains("index.bsl:1:8:"));
    var after = Lines{ .a = al, .unlimited = true };
    tools.lookup(al, true, .{ .file, .line = 6, .column = 17 }, &after);
    try #expect(!after.failed and after.text().contains("index.bsl:1:8:"));
    var nothing = Lines{ .a = al, .unlimited = true };
    tools.lookup(al, true, .{ .file, .line = 6, .column = 3 }, &nothing); // 行首的空白里
    try #expect(nothing.failed and nothing.text().contains("no name at column 3"));
    // 真的改：两个包的文件都写了，别的包里同名的没动；改完两边都还查得过
    var done = Lines{ .a = al, .unlimited = true };
    tools.rename(al, .{ .file, .line = 6, .column = 14, .new_name = "double" }, &done);
    try #expect(!done.failed and done.text().contains("renamed 3 place(s) to 'double'"));
    const lib_now = try io.read_file(io.blocking(), al, file);
    const app_now = try io.read_file(io.blocking(), al, tmp.file(al, "app/main.bsl"));
    const other_now = try io.read_file(io.blocking(), al, tmp.file(al, "other/main.bsl"));
    try #expect(lib_now.contains("pub fn double(n: i32)") and lib_now.contains("return double(2);"));
    try #expect(app_now.contains("lib.double(21)") and other_now.contains("fn twice() void {}"));
    var checked = Lines{ .a = al, .unlimited = true };
    tools.check(al, .{ .file = tmp.file(al, "app/main.bsl") }, &checked);
    try #expect(!checked.failed);
}

test "给代理的命令行：search 按名字找、context 列出同文件夹不用 import 的名字、api 列出模块的接口（同 gopls 的 MCP）" {
    const a = testing.allocator();
    var tools = try Tools.init(io.blocking(), a);
    defer tools.deinit();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try io.TempDir.create(a, "basalt-context-test");
    defer tmp.deinit();
    try io.write_file(io.blocking(), tmp.file(al, "package.jsonc"), "{ \"name\": \"ctx\" }\n");
    const lib = tmp.file(al, "shapes.bsl");
    try io.write_file(
        io.blocking(), lib,
        "// 面积\npub fn area_of(s: Shape) u32 {\n    return s.w * s.h;\n}\n\n// 一个矩形\npub const Shape = struct {\n    w: u32,\n    h: u32,\n    fn hidden(self: Shape) u32 {\n        return self.w;\n    }\n};\n"
    );
    const user = tmp.file(al, "main.bsl");
    try io.write_file(
        io.blocking(), user, "pub fn main() void {\n    const s = Shape{ .w = 2, .h = 3 };\n    _ = area_of(s);\n}\n"
    );
    // context：两个都来自同文件夹的 shapes.bsl，不用 import；字段不单列
    var ctx = Lines{ .a = al, .unlimited = true };
    tools.context(al, .{ .file = user }, &ctx);
    const c = ctx.text();
    try #expect(!ctx.failed
        and c.contains("shapes.bsl (same folder: no import needed)")
        and c.contains("  2: pub fn area_of(s: Shape) u32 {")
        and c.contains("  7: pub const Shape = struct {"));
    try #expect(!c.contains(" w: u32"));
    // search：开头对上的排在含着的前面
    var found = Lines{ .a = al, .unlimited = true };
    tools.search(al, .{ .file = user, .query = "area" }, &found);
    var hits = found.text().lines(); // 只比文件名：macOS 的临时目录 /var 是 /private/var 的链接，分析里记的是解开的路径
    try #expect(!found.failed and hits.next().!.contains("shapes.bsl:2:8: fn area_of"));
    // api：签名和文档的第一句、字段；不 pub 的方法不列
    var listed = Lines{ .a = al, .unlimited = true };
    tools.api(al, .{ .module = lib }, &listed);
    const l = listed.text();
    try #expect(!listed.failed
        and l.contains("pub fn area_of(s: Shape) u32 — 面积")
        and l.contains("pub const Shape (struct) — 一个矩形")
        and l.contains("    w: u32")
        and !l.contains("hidden"));
    var std_api = Lines{ .a = al, .unlimited = true };
    tools.api(al, .{ .module = "std.core.collections.list" }, &std_api);
    try #expect(!std_api.failed and std_api.text().contains("pub fn push(self: *Self, x: T) void"));
    var missing = Lines{ .a = al };
    tools.api(al, .{ .module = "std.nope" }, &missing);
    try #expect(missing.failed);
    // 只看一个：转出来的跟到声明它的文件里；import 得到的名字（文件夹转出来的模块、模块里的一个声明）都认
    var one = Lines{ .a = al, .unlimited = true };
    tools.api(al, .{ .module = "std.core.collections", .name = "List" }, &one);
    try #expect(one.text().contains("/std/core/collections/list.bsl:") and one.text().contains("pub fn push("));
    var random = Lines{ .a = al, .unlimited = true };
    tools.api(al, .{ .module = "std.core.random.Random" }, &random);
    try #expect(!random.failed and random.text().contains("pub fn init(seed: u64) Random"));
    var go = Lines{ .a = al, .unlimited = true }; // 别处的叫法（@also_called）：直接给这里的那个
    tools.api(al, .{ .module = "std.io", .name = "Channel" }, &go);
    try #expect(!go.failed
        and go.text().contains("'Channel' is called 'Queue' here")
        and go.text().contains("pub const Queue"));
    var server = Lines{ .a = al, .unlimited = true }; // 有 server.bsl：不分大小写的文件系统上也不当成那个文件
    tools.api(al, .{ .module = "std.mcp.Server" }, &server);
    try #expect(server.text().contains("pub const Server (struct)")
        and !server.text().contains("pub const Call (struct)"));
}

// 新开一个会话、经协议跑一次 rename（不是 dry_run），给回写出去的所有消息
fn mcp_rename_direct(tools: *Tools, al: mem.Allocator, file: []const u8) []const u8 {
    const msg = fmt.alloc_print(
        al,
        $"{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{{}},\"clientInfo\":{{\"name\":\"c\",\"version\":\"1\"}}}}}}\n{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{{\"name\":\"rename\",\"arguments\":{{\"file\":\"{file}\",\"line\":1,\"name\":\"answer\",\"new_name\":\"reply\"}}}}}}\n"
    );
    var src = io.BytesReader.init(msg);
    var out: RawList(u8) = .{};
    var ow = io.ListWriter{ .list = &out, .a = al };
    var srv = mcp.Server.init(io.blocking(), al, src.reader(), ow.writer(), .{ .name = "t", .version = "1" });
    defer srv.deinit();
    srv.run(tools as mcp.Handler) catch {};
    return out.to_owned_slice(al);
}

test "MCP 服务器：两次调用之间改了文件，接着用上次的分析也跟得上（函数体、签名、多出来的文件）" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try io.TempDir.create(a, "basalt-mcp-live-test");
    defer tmp.deinit();
    const main_file = tmp.file(al, "main.bsl");
    try io.write_file(io.blocking(), tmp.file(al, "package.jsonc"), "{ \"name\": \"live\" }\n");
    try io.write_file(
        io.blocking(), main_file,
        "pub fn main() void {\n    _ = twice(2);\n}\n\nfn twice(x: i32) i32 {\n    return x + x;\n}\n"
    );
    var tools = try Tools.init(io.blocking(), a);
    defer tools.deinit();
    const ask: Fn() []const u8 = || => {
        var out = Lines{ .a = al };
        tools.check(al, .{ .file = main_file }, &out);
        return out.text();
    };
    try #expect(ask().starts_with("no problems"));
    const first = tools.own.items.items[0];
    try #expect(ask().starts_with("no problems") and tools.own.items.items[0] == first); // 没变：同一份
    try io.write_file(
        io.blocking(), main_file,
        "pub fn main() void {\n    _ = twice(2);\n}\n\nfn twice(x: i32) i32 {\n    return x + nope;\n}\n"
    );
    try #expect(ask().contains("main.bsl:6:16: error[S001]") and tools.own.items.items[0] == first); // 只动了函数体：就地改
    try io.write_file(
        io.blocking(), main_file,
        "pub fn main() void {\n    _ = twice(2);\n}\n\nfn twice(x: i64, y: i64) i64 {\n    return x + y;\n}\n"
    );
    try #expect(ask().contains("main.bsl:2:9: error[S010]")); // 签名变了：整个重查
    try io.write_file(io.blocking(), tmp.file(al, "helper.bsl"), "pub fn broken() i32 {\n    return missing;\n}\n");
    try io.write_file(io.blocking(), main_file, "pub fn main() void {}\n");
    try #expect(ask().contains("helper.bsl:2:12: error[S001]")); // 包里多了一个文件
}
