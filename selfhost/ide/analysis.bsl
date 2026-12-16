//*
给编辑器和代理的分析（同 C++ 版 compiler/daemon/queries.cpp 的 analyze、diagnostics）：把一个文件当入口装整个程序、
按测试构建查一遍（test / bench / fuzz 块也查），顺手记 LSP 的索引（sema/code_index.bsl）；没存盘的文件由 Session 给。
查完的 Analysis 只读，几个请求并发查同一份；位置按协商的编码换算（std.lsp 的 Encoding）。

    // Session.init(a) 创建会话，set_file 更新未保存的文本，analyze 得到本次分析。
    // diagnostics 读取结果后调用 an.destroy()，整个会话结束时再调用 s.deinit()。

和 C++ 版不同（自己定的）：编译器出了 bug（越界、断言）时整个进程停下，没有 C++ 版那样从崩溃里恢复的办法
（basalt 没有跨栈帧的恢复；以后按需要放到子进程里分析）。
*//

import std.core.mem;
import std.heap;
import std.core.fmt;
import std.io;
import std.core.collections.{List, HashMap};
import std.core.text.{LineIndex, line_starts};
import std.lsp;
import std.lsp.{Encoding, Text};
import ..load;
import ..sema.types;
import ..sema.checker.{World, Span, Diag, check_world};
import ..sema.code_index.{CodeIndex, Probe};
import ..driver.build;
import ..platform;

import std.lsp.protocol;

// 编辑器里打开着的文件（没存盘的那份）；分析从它读，没有的从磁盘读
pub const Session = struct {
    a: mem.Allocator,
    overlay: HashMap([]const u8, []u8) = .{}, // 文件的键（load.file_key）→ 文字

    pub fn init(a: mem.Allocator) Session {
        return .{ .a };
    }

    pub fn deinit(self: *Session) void {
        var it = self.overlay.iter();
        while (it.next()) |e| {
            mem.free(self.a, e.key);
            mem.free(self.a, e.value);
        }
        self.overlay.deinit(self.a);
    }

    // path 的文字换成 text（null 是回到磁盘上的）
    pub fn set_file(self: *Session, path: []const u8, text: ?[]const u8) mem.Error!void {
        var arena = mem.Arena.init(self.a);
        const key = io.path.absolute(arena.allocator(), path).!;
        if (self.overlay.remove_entry(key)) |old| {
            mem.free(self.a, old.key);
            mem.free(self.a, old.value);
        }
        const t = text orelse { arena.deinit(); return; };
        const k = mem.dupe(self.a, u8, key) catch |err| { arena.deinit(); return err; };
        const v = mem.dupe(self.a, u8, t) catch |err| { mem.free(self.a, k); arena.deinit(); return err; };
        self.overlay.put(self.a, k, v) catch |err| { mem.free(self.a, v); mem.free(self.a, k); arena.deinit(); return err; };
        arena.deinit();
    }

    // 把 path 当入口查一遍（没存盘的照 overlay）；结果归调用的人（destroy 放掉）
    pub fn analyze(self: *Session, path: []const u8) mem.Error!*Analysis {
        return Analysis.run(self.a, path, &self.overlay, null);
    }

    // 补全：path 的文字换成 text（光标处的名字换成了探针）再查一遍，探针记下那里能写的名字（不记索引）
    pub fn probe(self: *Session, path: []const u8, text: []const u8, p: *Probe) mem.Error!*Analysis {
        var arena = mem.Arena.init(self.a);
        const al = arena.allocator();
        var ov: HashMap([]const u8, []u8) = .{}; // 借着 overlay 的文字，只换 path 的
        const run_probe: Fn() mem.Error!*Analysis = || => {
            var it = self.overlay.iter();
            while (it.next()) |e| (ov.put(al, e.key, e.value) catch |err| return err);
            ov.put(al, io.path.absolute(al, path).!, mem.dupe(al, u8, text) catch |err| return err) catch |err| return err;
            return Analysis.run(self.a, path, &ov, p);
        };
        const outcome = run_probe();
        ov.deinit(al);
        arena.deinit();
        return outcome;
    }
};

pub const Analysis = struct {
    gpa: mem.Allocator,
    arena: mem.Arena, // 下面的都从它分配（除了 prog 自己的 arena）
    prog: load.Program,
    tt: types.TypeTable,
    w: World,
    index: CodeIndex,
    reader: load.CReader = undefined,
    path: []const u8, // 入口（调用的人给的写法）
    loaded: bool = false,
    lines: [][]u32 = &.{}, // 每个模块每行开头的字节偏移

    fn run(gpa: mem.Allocator, path: []const u8, overlay: *const HashMap([]const u8, []u8), probe: ?*Probe) mem.Error!*Analysis {
        const self = mem.create(gpa, Analysis) catch |err| return err;
        self.* = .{ .gpa, .arena = mem.Arena.init(gpa), .prog = load.Program.init(gpa), .tt = undefined, .w = undefined, .index = undefined, .path = "" };
        const al = self.arena.allocator();
        self.tt = types.TypeTable.init(al);
        self.index = .{ .a = al };
        self.path = mem.dupe(al, u8, path).!;
        // 包写了 "target" 按它（GPU 的计算核、固件）；打开的是某个平台的变体（evented.linux.bsl）时按它的标签，
        // 是在这个目标上被变体盖住的默认那份（Windows 上的 roots_system.bsl）时换一个用它的目标
        const base = load.package_target(al, path) orelse platform.host;
        const target = load.target_of_file(al, path, base);
        self.reader = build.c_reader(target);
        const p = &self.prog;
        p.tests = true; // test / bench / fuzz 块也查
        p.target = target;
        p.overlay = overlay;
        p.c_reader = &self.reader;
        self.w = .{ .a = al, .prog = p, .types = &self.tt, .opts = .{ .tests = true, .index = if (probe == null) &self.index else null, .probe, .target } };
        self.loaded = p.load(self.path); // 装模块记着入口的写法（disk）：给它分析自己的那份
        p.overlay = null; // overlay 归 Session：之后不再读
        if (self.loaded) {
            self.w.setup();
            check_world(&self.w);
            self.w.adjust_warnings();
        }
        self.lines = mem.alloc(al, []u32, p.units.items.len).!;
        for u, i in p.units.items, [0..) { self.lines[i] = line_starts(al, u.text).!; }
        return self;
    }

    pub fn destroy(self: *Analysis) void {
        const gpa = self.gpa;
        self.reader.deinit();
        self.tt.deinit();
        self.prog.deinit();
        self.arena.deinit();
        mem.destroy(gpa, self);
    }

    pub fn unit_count(self: *const Analysis) u32 {
        return self.prog.units.items.len as u32;
    }

    pub fn text_of(self: *const Analysis, unit: u32) Text {
        return .{ .bytes = self.prog.units.items[unit].text, .lines = self.lines[unit] };
    }

    // 同一份行表按编译器的写法：行、列从 1 数，列按码点
    pub fn lines_of(self: *const Analysis, unit: u32) LineIndex {
        return .{ .text = self.prog.units.items[unit].text, .starts = self.lines[unit] };
    }

    // 模块的路径（照入口的写法拼的：诊断按它分文件，编辑器给的 URI 换回来的路径和它一样写）
    pub fn path_of(self: *const Analysis, unit: u32) []const u8 {
        return self.prog.disk.items[unit];
    }

    // path 是分析里的哪个模块（按文件的键比，写法不同也认）
    pub fn unit_of(self: *const Analysis, tmp: mem.Allocator, path: []const u8) ?u32 {
        const key = io.path.absolute(tmp, path).!;
        for u, i in self.prog.units.items, [0..) {
            if (u.key == key) return i as u32;
        }
        return null;
    }

    pub fn position(self: *const Analysis, unit: u32, offset: u32, enc: Encoding) protocol.Position {
        return self.text_of(unit).position_of(offset, enc);
    }

    pub fn range(self: *const Analysis, s: Span, enc: Encoding) protocol.Range {
        const t = self.text_of(s.unit);
        return .{ .start = t.position_of(s.begin, enc), .end = t.position_of(s.end, enc) };
    }

    pub fn offset(self: *const Analysis, unit: u32, pos: protocol.Position, enc: Encoding) u32 {
        return self.text_of(unit).offset_of(pos, enc) as u32;
    }

    pub fn location(self: *const Analysis, a: mem.Allocator, s: Span, enc: Encoding) mem.Error!protocol.Location {
        return .{ .uri = lsp.path_to_uri(a, self.path_of(s.unit)) catch |err| return err, .range = self.range(s, enc) };
    }

    pub fn span_text(self: *const Analysis, s: Span) []const u8 {
        const t = self.prog.units.items[s.unit].text;
        return t[#min(s.begin as usize, t.len)..#min(s.end as usize, t.len)];
    }

    pub fn known(self: *const Analysis, s: Span) bool {
        return s.unit < self.prog.units.items.len;
    }
};

// ---------------------------------------------------------------- 诊断

// 一个文件的诊断（分析里的每个文件都有，没诊断的 items 是空的）
pub const FileDiagnostics = struct {
    path: []const u8,
    items: List(protocol.Diagnostic) = .{},
};

// 按文件分好的诊断：装模块时的（语法错、import 找不到）和检查的；从 a 分配
pub fn diagnostics(an: *const Analysis, a: mem.Allocator, enc: Encoding) mem.Error![]FileDiagnostics {
    var files: List(FileDiagnostics) = .{};
    for u in [0..an.unit_count()) { (files.push(a, .{ .path = an.path_of(u as u32) }) catch |err| return err); } // C 头文件翻出来的模块没有路径（是空的）：不发
    for d in an.prog.diags.items {
        const unit = unit_by_display(an, d.file);
        if (unit) |u| {
            files.items[u].items.push(a, .{ .range = an.range(.{ .unit = u, .begin = d.begin, .end = d.end }, enc), .severity = .error_, .code = .{ .string = d.code }, .source = "basalt", .message = .{ .string = d.message } }) catch |err| return err;
        } else { // 不是模块的文件（package.jsonc）：从磁盘读来换算位置
            const text = io.read_file(io.blocking(), a, d.file) catch "";
            const t = Text.init(a, text) catch |err| return err;
            var at: ?usize = null;
            for f, i in files.items, [0..) {
                if (f.path == d.file) at = i;
            }
            var i: usize = undefined;
            if (at) |existing| i = existing else {
                files.push(a, .{ .path = d.file }) catch |err| return err;
                i = files.items.len - 1;
            }
            files.items[i].items.push(a, .{ .range = .{ .start = t.position_of(d.begin, enc), .end = t.position_of(d.end, enc) }, .severity = .error_, .code = .{ .string = d.code }, .source = "basalt", .message = .{ .string = d.message } }) catch |err| return err;
        }
    }
    for *d in an.w.diags.items {
        if (d.severity == .note or !an.known(d.span)) continue;
        files.items[d.span.unit].items.push(a, diagnostic(an, a, d, enc) catch |err| return err) catch |err| return err;
    }
    return files.to_owned_slice(a);
}

// 检查的一条诊断 → LSP 的（附注成 relatedInformation）
pub fn diagnostic(an: *const Analysis, a: mem.Allocator, d: *const Diag, enc: Encoding) mem.Error!protocol.Diagnostic {
    var related: List(protocol.DiagnosticRelatedInformation) = .{};
    for n in d.notes.items {
        if (!an.known(n.span)) continue;
        related.push(a, .{ .location = an.location(a, n.span, enc) catch |err| return err, .message = n.message }) catch |err| return err;
    }
    return .{
        .range = an.range(d.span, enc),
        .severity = switch (d.severity) {
            .error_ => .error_,
            .warning => .warning,
            .hint => .hint,
            .note => .information,
        },
        .code = if (d.code.len == 0) null else .{ .string = d.code },
        .source = "basalt",
        .message = .{ .string = d.message },
        .related_information = if (related.items.len == 0) null else related.to_owned_slice(a) catch |err| return err,
    };
}

fn unit_by_display(an: *const Analysis, file: []const u8) ?u32 {
    for u, i in an.prog.units.items, [0..) {
        if (u.path == file) return i as u32;
    }
    return null;
}

// ---------------------------------------------------------------- 优化备注

// path 的程序按 release 档、测试构建编一遍（只出目标文件、不链接；产物放在临时目录，不碰项目的 basalt-out），
// 用户自己的包里的优化备注（做了的、没做的内联、向量化、展开）按文件分好，位置在 .bsl（同 C++ 版的 remark_diagnostics）
pub fn remark_diagnostics(a: mem.Allocator, path: []const u8, enc: Encoding) []FileDiagnostics {
    const tmp = process.temp_dir(a) catch "/tmp";
    const gpa = heap.gpa(); // 生成的几个线程同时从它分配：要线程安全的（a 多半是请求的 arena）
    const r = build.build(gpa, path, .{ .release = true, .tests = true, .compile_only = true, .remarks = true, .quiet = true, .out_dir = io.path.join(a, tmp, "basalt-lsp").! });
    if (!r.ok) { const exit_value: []FileDiagnostics = &.{}; build.free_result(gpa, r); return exit_value; };
    var files: List(FileDiagnostics) = .{};
    var texts: List(Text) = .{}; // 和 files 一一对应
    for x in r.remarks {
        var at: ?usize = null;
        for f, i in files.items, [0..) {
            if (f.path == x.file) at = i;
        }
        var i: usize = undefined;
        if (at) |existing| i = existing else {
            const text = io.read_file(io.blocking(), a, x.file) catch continue;
            files.push(a, .{ .path = mem.dupe(a, u8, x.file).! }).!;
            texts.push(a, Text.init(a, text).!).!;
            i = files.items.len - 1;
        }
        const t = texts.items[i];
        if (x.line == 0 or x.line > t.lines.len) continue;
        var off = t.lines[x.line - 1] as usize;
        var col: u32 = 1;
        while (col < x.col and off < t.bytes.len and t.bytes[off] != '\n') : (col += 1) { // 列按码点数
            off += 1;
            while (off < t.bytes.len and (t.bytes[off] & 0xC0) == 0x80) off += 1;
        }
        const pos = t.position_of(off, enc);
        files.items[i].items.push(a, .{ .range = .{ .start = pos, .end = pos }, .severity = .hint, .source = "basalt optimizer", .code = .{ .string = mem.dupe(a, u8, x.pass).! }, .message = .{ .string = mem.dupe(a, u8, x.message).! } }).!;
    }
    const exit_value: []FileDiagnostics = files.to_owned_slice(a).!;
    texts.deinit(a);
    build.free_result(gpa, r);
    return exit_value;
}

import std.io.process;

// ---------------------------------------------------------------- 转储（basalt dump index）

// path 当入口分析一遍，打出 path 那个模块的索引（查 LSP 的问题用）：装没装上、诊断数；每个引用一行
// 「行:列-行:列 种类 说明 -> 文件:行:列」、每个声明一行「decl 行:列 种类」、行内提示「hint 行:列 文字」（行列从 1 数，列按 UTF-8 字节）
pub fn dump_index(a: mem.Allocator, path: []const u8) u8 {
    var s = Session.init(a);
    const an = s.analyze(path) catch { s.deinit(); return 1; };
    var arena = mem.Arena.init(a);
    const al = arena.allocator();
    io.println($"loaded {an.loaded}, {an.unit_count()} modules, {an.w.diags.items.len} diagnostics, {an.prog.diags.items.len} load diagnostics, {an.index.refs.items.len} refs");
    for d in an.prog.diags.items { io.println($"! {d.file}: {d.code} {d.message}"); }
    const unit = an.unit_of(al, path) orelse {
        io.println($"{path} isn't a module of the analysis");
        arena.deinit();
        an.destroy();
        s.deinit();
        return 1;
    };
    const where: Fn(Span) []const u8 = |sp| => if (!an.known(sp)) "-" else fmt.alloc_print(al, $"{io.path.file_name(an.path_of(sp.unit))}:{an.position(sp.unit, sp.begin, .utf8).line + 1}:{an.position(sp.unit, sp.begin, .utf8).character + 1}").!;
    for r in an.index.refs.items {
        if (r.use.unit != unit) continue;
        const b = an.position(unit, r.use.begin, .utf8);
        const e = an.position(unit, r.use.end, .utf8);
        io.println($"{b.line + 1}:{b.character + 1}-{e.line + 1}:{e.character + 1} {#tag_name(r.kind)} {r.detail} -> {where(r.decl)}");
    }
    for d in an.index.decls.items {
        if (d.name.unit == unit) io.println($"decl {where(d.name)} {#tag_name(d.kind)}");
    }
    for h in an.index.hints.items {
        if (h.at.unit == unit) io.println($"hint {where(h.at)} {h.label}");
    }
    arena.deinit();
    an.destroy();
    s.deinit();
    return 0;
}
