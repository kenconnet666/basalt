//*
编译器的 C 接口（include/basalt.h）的绑定：运行时载进 basalt.dll / libbasalt.so，按名字取出函数，包成 basalt 的样子。
找库：环境变量 BASALT_LIB 给的路径（basalt run / test 跑程序时会设），再这个程序旁边的（构建目录、工具链里 basalt-selfhost
和库放在一起；Linux 的 dlopen 不找程序自己的目录），最后按系统的规矩找 basalt.dll / libbasalt.so；
C 接口没有的（构建、跑、测试……）起库旁边的 basalt 可执行文件（Compiler.exe；按系统规矩找到的库就是 PATH 上的 basalt）。
返回的 C 字符串（LSP 的 JSON）拷一份到调用方给的分配器、交回给 bs_free；路径拷成以 0 结尾的交给 C。

    var cc = try capi.Compiler.load(a);
    defer cc.deinit();
    var s = try cc.session();
    defer s.deinit();
    try s.set_file(a, path, text);
    var an = try s.analyze(a, path);
    defer an.deinit();
    const hover = try an.hover(arena, path, line, character);   // LSP 的 Hover 的 JSON，或者 "null"
*//

import std.core.c;
import std.core.mem;
import std.core.io.process;

pub const Error = error{ not_found, missing_symbol, out_of_memory, invalid_path };

// 一个位置上的查询：(analysis, path, line, character) → JSON
const PosFn = *fn (*anyopaque, [*:0]const u8, i32, i32) ?[*:0]u8;

pub const Compiler = struct {
    a: mem.Allocator,
    exe: []u8, // basalt 可执行文件
    lib: c.Library,
    version_fn: *fn () [*:0]const u8,
    session_new: *fn (?[*:0]const u8) ?*anyopaque,
    session_error: *fn (*anyopaque) ?[*:0]const u8,
    session_free: *fn (*anyopaque) void,
    set_file_fn: *fn (*anyopaque, [*:0]const u8, ?[*:0]const u8) void,
    analyze_fn: *fn (*anyopaque, [*:0]const u8) ?*anyopaque,
    analysis_free: *fn (*anyopaque) void,
    diagnostics_fn: *fn (*anyopaque) ?[*:0]u8,
    hover_fn: PosFn,
    definition_fn: PosFn,
    references_fn: *fn (*anyopaque, [*:0]const u8, i32, i32, i32) ?[*:0]u8,
    document_symbols_fn: *fn (*anyopaque, [*:0]const u8) ?[*:0]u8,
    completion_fn: PosFn,
    remarks_fn: *fn (*anyopaque, [*:0]const u8) ?[*:0]u8,
    check_fn: *fn (*anyopaque) ?[*:0]u8,
    declaration_fn: PosFn,
    uses_fn: PosFn,
    line_names_fn: *fn (*anyopaque, [*:0]const u8, i32, i32) ?[*:0]u8,
    rename_edits_fn: *fn (*anyopaque, [*:0]const u8, i32, i32, [*:0]const u8) ?[*:0]u8,
    inlay_hints_fn: *fn (*anyopaque, [*:0]const u8, i32, i32) ?[*:0]u8,
    rename_fn: *fn (*anyopaque, [*:0]const u8, i32, i32, [*:0]const u8) ?[*:0]u8,
    prepare_rename_fn: PosFn,
    semantic_tokens_fn: *fn (*anyopaque, [*:0]const u8) ?[*:0]u8,
    semantic_legend_fn: *fn () ?[*:0]u8,
    signature_help_fn: *fn (*anyopaque, [*:0]const u8, ?[*:0]const u8, i32, i32) ?[*:0]u8,
    code_actions_fn: *fn (*anyopaque, [*:0]const u8, i32, i32, i32, i32) ?[*:0]u8,
    format_fn: *fn ([*:0]const u8) ?[*:0]u8,
    lex_fn: *fn ([*]const u8, usize) ?[*:0]u8,
    parse_fn: *fn ([*]const u8, usize) ?[*:0]u8,
    docs_fn: *fn ([*]const u8, usize) ?[*:0]u8,
    units_fn: *fn ([*:0]const u8) ?[*:0]u8,
    names_fn: *fn ([*:0]const u8) ?[*:0]u8,
    decls_fn: *fn ([*:0]const u8) ?[*:0]u8,
    free_fn: *fn (?*anyopaque) void,

    // 载进库、取出全部函数（缺一个就是 missing_symbol）
    pub fn load(a: mem.Allocator) Error!Compiler {
        const default_name: []const u8 = if (builtin.os == .windows) "basalt.dll" else "libbasalt.so";
        const exe_name: []const u8 = if (builtin.os == .windows) "basalt.exe" else "basalt";
        // 先 BASALT_LIB，再这个程序旁边的（构建目录、工具链里 basalt-selfhost 和库放在一起；Linux 的 dlopen 不找程序的目录），最后按名字找
        var path = process.env_var(a, "BASALT_LIB") catch return error.out_of_memory;
        defer if (path) |p| mem.free(a, p);
        if (path == null) {
            const self = process.exe_path(a) catch return error.out_of_memory;
            defer if (self) |p| mem.free(a, p);
            if (self) |p| path = sibling(a, p, default_name) catch return error.out_of_memory;
        }
        var lib = c.Library.open(path orelse default_name) catch lib: {
            if (path == null) return error.not_found;
            break :lib c.Library.open(default_name) catch |e| return if (e == error.invalid_path) error.invalid_path else error.not_found;
        };
        errdefer lib.deinit();
        const exe = (if (path) |p| sibling(a, p, exe_name) else mem.dupe(a, u8, exe_name)) catch return error.out_of_memory;
        errdefer mem.free(a, exe);
        return .{
            .a,
            .exe,
            .lib,
            .version_fn = try need(&lib, *fn () [*:0]const u8, "bs_version"),
            .session_new = try need(&lib, *fn (?[*:0]const u8) ?*anyopaque, "bs_session_new"),
            .session_error = try need(&lib, *fn (*anyopaque) ?[*:0]const u8, "bs_session_error"),
            .session_free = try need(&lib, *fn (*anyopaque) void, "bs_session_free"),
            .set_file_fn = try need(&lib, *fn (*anyopaque, [*:0]const u8, ?[*:0]const u8) void, "bs_session_set_file"),
            .analyze_fn = try need(&lib, *fn (*anyopaque, [*:0]const u8) ?*anyopaque, "bs_analyze"),
            .analysis_free = try need(&lib, *fn (*anyopaque) void, "bs_analysis_free"),
            .diagnostics_fn = try need(&lib, *fn (*anyopaque) ?[*:0]u8, "bs_diagnostics"),
            .hover_fn = try need(&lib, PosFn, "bs_hover"),
            .definition_fn = try need(&lib, PosFn, "bs_definition"),
            .references_fn = try need(&lib, *fn (*anyopaque, [*:0]const u8, i32, i32, i32) ?[*:0]u8, "bs_references"),
            .document_symbols_fn = try need(&lib, *fn (*anyopaque, [*:0]const u8) ?[*:0]u8, "bs_document_symbols"),
            .completion_fn = try need(&lib, PosFn, "bs_completion"),
            .remarks_fn = try need(&lib, *fn (*anyopaque, [*:0]const u8) ?[*:0]u8, "bs_remarks"),
            .check_fn = try need(&lib, *fn (*anyopaque) ?[*:0]u8, "bs_check"),
            .declaration_fn = try need(&lib, PosFn, "bs_declaration"),
            .uses_fn = try need(&lib, PosFn, "bs_uses"),
            .line_names_fn = try need(&lib, *fn (*anyopaque, [*:0]const u8, i32, i32) ?[*:0]u8, "bs_line_names"),
            .rename_edits_fn = try need(&lib, *fn (*anyopaque, [*:0]const u8, i32, i32, [*:0]const u8) ?[*:0]u8, "bs_rename_edits"),
            .inlay_hints_fn = try need(&lib, *fn (*anyopaque, [*:0]const u8, i32, i32) ?[*:0]u8, "bs_inlay_hints"),
            .rename_fn = try need(&lib, *fn (*anyopaque, [*:0]const u8, i32, i32, [*:0]const u8) ?[*:0]u8, "bs_rename"),
            .prepare_rename_fn = try need(&lib, PosFn, "bs_prepare_rename"),
            .semantic_tokens_fn = try need(&lib, *fn (*anyopaque, [*:0]const u8) ?[*:0]u8, "bs_semantic_tokens"),
            .semantic_legend_fn = try need(&lib, *fn () ?[*:0]u8, "bs_semantic_legend"),
            .signature_help_fn = try need(&lib, *fn (*anyopaque, [*:0]const u8, ?[*:0]const u8, i32, i32) ?[*:0]u8, "bs_signature_help"),
            .code_actions_fn = try need(&lib, *fn (*anyopaque, [*:0]const u8, i32, i32, i32, i32) ?[*:0]u8, "bs_code_actions"),
            .format_fn = try need(&lib, *fn ([*:0]const u8) ?[*:0]u8, "bs_format"),
            .lex_fn = try need(&lib, *fn ([*]const u8, usize) ?[*:0]u8, "bs_lex"),
            .parse_fn = try need(&lib, *fn ([*]const u8, usize) ?[*:0]u8, "bs_parse"),
            .docs_fn = try need(&lib, *fn ([*]const u8, usize) ?[*:0]u8, "bs_docs"),
            .units_fn = try need(&lib, *fn ([*:0]const u8) ?[*:0]u8, "bs_units"),
            .names_fn = try need(&lib, *fn ([*:0]const u8) ?[*:0]u8, "bs_names"),
            .decls_fn = try need(&lib, *fn ([*:0]const u8) ?[*:0]u8, "bs_decls"),
            .free_fn = try need(&lib, *fn (?*anyopaque) void, "bs_free"),
        };
    }

    pub fn deinit(self: *Compiler) void {
        mem.free(self.a, self.exe);
        self.lib.deinit();
    }

    pub fn version(self: *const Compiler) []const u8 {
        return c.span(self.version_fn());
    }

    // 开一个会话（工具链按库所在的目录找）
    pub fn session(self: *const Compiler) Error!Session {
        const h = self.session_new(null) orelse return error.out_of_memory;
        return .{ .cc = self, .h };
    }

    // 语义着色的图例（SemanticTokensLegend 的 JSON；semantic_tokens 的编号照它）
    pub fn semantic_legend(self: *const Compiler, a: mem.Allocator) Error![]u8 {
        return self.take_json(a, self.semantic_legend_fn());
    }

    // 格式化一段源码；有语法错是 null
    pub fn format(self: *const Compiler, a: mem.Allocator, text: []const u8) Error!?[]u8 {
        const z = c.dupe_z(a, text) catch return error.out_of_memory;
        defer c.free_z(a, z);
        return self.take(a, self.format_fn(z.ptr));
    }

    // C++ 版词法的转储（一行一个记号 / 一条诊断，写法见 include/basalt.h 的 bs_lex）；用 basalt 写的词法拿它对照
    pub fn lex_dump(self: *const Compiler, a: mem.Allocator, text: []const u8) Error![]u8 {
        return (try self.take(a, self.lex_fn(text.ptr, text.len))) orelse return error.out_of_memory;
    }

    // C++ 版语法树和诊断的转储（写法见 include/basalt.h 的 bs_parse）；用 basalt 写的语法拿它对照
    pub fn parse_dump(self: *const Compiler, a: mem.Allocator, text: []const u8) Error![]u8 {
        return (try self.take(a, self.parse_fn(text.ptr, text.len))) orelse return error.out_of_memory;
    }

    // C++ 版装模块的转储（写法见 include/basalt.h 的 bs_units）；用 basalt 写的装模块拿它对照
    pub fn units_dump(self: *const Compiler, a: mem.Allocator, path: []const u8) Error![]u8 {
        const z = c.dupe_z(a, path) catch return error.out_of_memory;
        defer c.free_z(a, z);
        return (try self.take(a, self.units_fn(z.ptr))) orelse return error.out_of_memory;
    }

    // C++ 版收完名字的转储（写法见 include/basalt.h 的 bs_names）；用 basalt 写的检查器（selfhost/sema/module.bsl）拿它对照
    pub fn names_dump(self: *const Compiler, a: mem.Allocator, path: []const u8) Error![]u8 {
        const z = c.dupe_z(a, path) catch return error.out_of_memory;
        defer c.free_z(a, z);
        return (try self.take(a, self.names_fn(z.ptr))) orelse return error.out_of_memory;
    }

    // C++ 版解析完声明的转储（写法见 include/basalt.h 的 bs_decls）；selfhost/sema/resolve.bsl 拿它对照类型和签名
    pub fn decls_dump(self: *const Compiler, a: mem.Allocator, path: []const u8) Error![]u8 {
        const z = c.dupe_z(a, path) catch return error.out_of_memory;
        defer c.free_z(a, z);
        return (try self.take(a, self.decls_fn(z.ptr))) orelse return error.out_of_memory;
    }

    // C++ 版文档注释的转储（写法见 include/basalt.h 的 bs_docs）；用 basalt 写的文档注释拿它对照
    pub fn docs_dump(self: *const Compiler, a: mem.Allocator, text: []const u8) Error![]u8 {
        return (try self.take(a, self.docs_fn(text.ptr, text.len))) orelse return error.out_of_memory;
    }

    // C 给的字符串拷一份到 a，交回给 bs_free；C 给 NULL 是 null
    fn take(self: *const Compiler, a: mem.Allocator, p: ?[*:0]u8) Error!?[]u8 {
        const s = p orelse return null;
        defer self.free_fn(s as *anyopaque);
        return mem.dupe(a, u8, c.span(s)) catch return error.out_of_memory;
    }

    // 同 take，NULL 也当 "null"（查询都给 JSON）
    fn take_json(self: *const Compiler, a: mem.Allocator, p: ?[*:0]u8) Error![]u8 {
        return (try self.take(a, p)) orelse (mem.dupe(a, u8, "null") catch return error.out_of_memory);
    }
};

// path 所在目录里的 name
fn sibling(a: mem.Allocator, path: []const u8, name: []const u8) mem.Error![]u8 {
    var cut: usize = 0;
    for (path, 0..) |ch, i| {
        if (ch == '/' or ch == '\\') cut = i + 1;
    }
    const out = try mem.alloc(a, u8, cut + name.len);
    for (0..cut) |i| out[i] = path[i];
    for (name, 0..) |ch, i| out[cut + i] = ch;
    return out;
}

fn need(lib: *const c.Library, T: type, name: [:0]const u8) Error!T {
    return lib.symbol(T, name) orelse return error.missing_symbol;
}

pub const Session = struct {
    cc: *const Compiler,
    h: *anyopaque,

    pub fn deinit(self: *Session) void {
        self.cc.session_free(self.h);
    }

    // 工具链找不到时的说明（分析、格式化照样能用）；没问题是 null
    pub fn toolchain_error(self: *const Session) ?[]const u8 {
        const p = self.cc.session_error(self.h) orelse return null;
        return c.span(p);
    }

    // 编辑器里打开着、没存盘的文件；text 是 null 时去掉
    pub fn set_file(self: *Session, a: mem.Allocator, path: []const u8, text: ?[]const u8) Error!void {
        const zp = c.dupe_z(a, path) catch return error.out_of_memory;
        defer c.free_z(a, zp);
        if (text) |t| {
            const zt = c.dupe_z(a, t) catch return error.out_of_memory;
            defer c.free_z(a, zt);
            self.cc.set_file_fn(self.h, zp.ptr, zt.ptr);
        } else {
            self.cc.set_file_fn(self.h, zp.ptr, null);
        }
    }

    // 把 path 当入口把整个程序查一遍
    pub fn analyze(self: *Session, a: mem.Allocator, path: []const u8) Error!Analysis {
        const zp = c.dupe_z(a, path) catch return error.out_of_memory;
        defer c.free_z(a, zp);
        const h = self.cc.analyze_fn(self.h, zp.ptr) orelse return error.out_of_memory;
        return .{ .cc = self.cc, .h };
    }

    // 补全（CompletionItem[] 的 JSON）
    pub fn completion(self: *Session, a: mem.Allocator, path: []const u8, line: i32, character: i32) Error![]u8 {
        const zp = c.dupe_z(a, path) catch return error.out_of_memory;
        defer c.free_z(a, zp);
        return self.cc.take_json(a, self.cc.completion_fn(self.h, zp.ptr, line, character));
    }

    // 优化备注：path 当入口按 release 档编一遍（读磁盘上的），{路径: Diagnostic[]}；慢，只读工具链（不用拿会话的锁）
    pub fn remarks(self: *const Session, a: mem.Allocator, path: []const u8) Error![]u8 {
        const zp = c.dupe_z(a, path) catch return error.out_of_memory;
        defer c.free_z(a, zp);
        return self.cc.take_json(a, self.cc.remarks_fn(self.h, zp.ptr));
    }
};

// 一次分析的结果（不变，几个线程能同时查）
pub const Analysis = struct {
    cc: *const Compiler,
    h: *anyopaque,

    pub fn deinit(self: *Analysis) void {
        self.cc.analysis_free(self.h);
    }

    // {"路径": [Diagnostic…], …}
    pub fn diagnostics(self: *const Analysis, a: mem.Allocator) Error![]u8 {
        return self.cc.take_json(a, self.cc.diagnostics_fn(self.h));
    }

    pub fn hover(self: *const Analysis, a: mem.Allocator, path: []const u8, line: i32, character: i32) Error![]u8 {
        return self.at(a, self.cc.hover_fn, path, line, character);
    }

    pub fn definition(self: *const Analysis, a: mem.Allocator, path: []const u8, line: i32, character: i32) Error![]u8 {
        return self.at(a, self.cc.definition_fn, path, line, character);
    }

    pub fn references(self: *const Analysis, a: mem.Allocator, path: []const u8, line: i32, character: i32, include_declaration: bool) Error![]u8 {
        const zp = c.dupe_z(a, path) catch return error.out_of_memory;
        defer c.free_z(a, zp);
        return self.cc.take_json(a, self.cc.references_fn(self.h, zp.ptr, line, character, if (include_declaration) 1 else 0));
    }

    pub fn document_symbols(self: *const Analysis, a: mem.Allocator, path: []const u8) Error![]u8 {
        const zp = c.dupe_z(a, path) catch return error.out_of_memory;
        defer c.free_z(a, zp);
        return self.cc.take_json(a, self.cc.document_symbols_fn(self.h, zp.ptr));
    }

    // 第 first～last 行（从 0 数）推出来的类型（LSP InlayHint[] 的 JSON）
    pub fn inlay_hints(self: *const Analysis, a: mem.Allocator, path: []const u8, first: i32, last: i32) Error![]u8 {
        const zp = c.dupe_z(a, path) catch return error.out_of_memory;
        defer c.free_z(a, zp);
        return self.cc.take_json(a, self.cc.inlay_hints_fn(self.h, zp.ptr, first, last));
    }

    // 改名：WorkspaceEdit 的 JSON；改不了是 {"error": "为什么"}
    pub fn rename(self: *const Analysis, a: mem.Allocator, path: []const u8, line: i32, character: i32, new_name: []const u8) Error![]u8 {
        const zp = c.dupe_z(a, path) catch return error.out_of_memory;
        defer c.free_z(a, zp);
        const zn = c.dupe_z(a, new_name) catch return error.out_of_memory;
        defer c.free_z(a, zn);
        return self.cc.take_json(a, self.cc.rename_fn(self.h, zp.ptr, line, character, zn.ptr));
    }

    // 下面几个给 MCP 的工具：1 起的行、按码点数的列（同 basalt check），结构见 include/basalt.h

    // 诊断按报出来的先后：{errors, items: [{path, line, column, severity, code, message, notes, fixes}]}
    pub fn check(self: *const Analysis, a: mem.Allocator) Error![]u8 {
        return self.cc.take_json(a, self.cc.check_fn(self.h));
    }

    // 光标上的名字的声明：{path, line, column, detail, source, doc}；不是认出来的名字是 null
    pub fn declaration(self: *const Analysis, a: mem.Allocator, path: []const u8, line: i32, character: i32) Error![]u8 {
        return self.at(a, self.cc.declaration_fn, path, line, character);
    }

    // 声明和用到它的地方：{declaration: {path, line, column, source}, uses: [...]}；不是认出来的名字是 null
    pub fn uses(self: *const Analysis, a: mem.Allocator, path: []const u8, line: i32, character: i32) Error![]u8 {
        return self.at(a, self.cc.uses_fn, path, line, character);
    }

    // 第 first～last 行（1 起）推出来的类型和名字：{hints: [{line, text}], refs: [{line, detail}]}
    pub fn line_names(self: *const Analysis, a: mem.Allocator, path: []const u8, first: i32, last: i32) Error![]u8 {
        const zp = c.dupe_z(a, path) catch return error.out_of_memory;
        defer c.free_z(a, zp);
        return self.cc.take_json(a, self.cc.line_names_fn(self.h, zp.ptr, first, last));
    }

    // 改名要改的地方：{edits: [{path, line, column, source, begin, end, text}]}（字节偏移）；改不了是 {"error": "为什么"}
    pub fn rename_edits(self: *const Analysis, a: mem.Allocator, path: []const u8, line: i32, character: i32, new_name: []const u8) Error![]u8 {
        const zp = c.dupe_z(a, path) catch return error.out_of_memory;
        defer c.free_z(a, zp);
        const zn = c.dupe_z(a, new_name) catch return error.out_of_memory;
        defer c.free_z(a, zn);
        return self.cc.take_json(a, self.cc.rename_edits_fn(self.h, zp.ptr, line, character, zn.ptr));
    }

    // 光标上的名字能不能改：{"range", "placeholder"}；不能是 {"error": "为什么"}
    pub fn prepare_rename(self: *const Analysis, a: mem.Allocator, path: []const u8, line: i32, character: i32) Error![]u8 {
        return self.at(a, self.cc.prepare_rename_fn, path, line, character);
    }

    // 整个文件的语义着色（SemanticTokens 的 JSON）
    pub fn semantic_tokens(self: *const Analysis, a: mem.Allocator, path: []const u8) Error![]u8 {
        const zp = c.dupe_z(a, path) catch return error.out_of_memory;
        defer c.free_z(a, zp);
        return self.cc.take_json(a, self.cc.semantic_tokens_fn(self.h, zp.ptr));
    }

    // 参数提示（SignatureHelp 的 JSON，不在调用里是 null）：text 是文档现在的文字（按它找调用），null 用分析时的
    pub fn signature_help(self: *const Analysis, a: mem.Allocator, path: []const u8, text: ?[]const u8, line: i32, character: i32) Error![]u8 {
        const zp = c.dupe_z(a, path) catch return error.out_of_memory;
        defer c.free_z(a, zp);
        const zt: ?[:0]u8 = if (text) |t| (c.dupe_z(a, t) catch return error.out_of_memory) else null;
        defer if (zt) |z| c.free_z(a, z);
        return self.cc.take_json(a, self.cc.signature_help_fn(self.h, zp.ptr, if (zt) |z| z.ptr else null, line, character));
    }

    // 范围里能做的代码动作（CodeAction[] 的 JSON）
    pub fn code_actions(self: *const Analysis, a: mem.Allocator, path: []const u8, start_line: i32, start_character: i32, end_line: i32, end_character: i32) Error![]u8 {
        const zp = c.dupe_z(a, path) catch return error.out_of_memory;
        defer c.free_z(a, zp);
        return self.cc.take_json(a, self.cc.code_actions_fn(self.h, zp.ptr, start_line, start_character, end_line, end_character));
    }

    fn at(self: *const Analysis, a: mem.Allocator, f: PosFn, path: []const u8, line: i32, character: i32) Error![]u8 {
        const zp = c.dupe_z(a, path) catch return error.out_of_memory;
        defer c.free_z(a, zp);
        return self.cc.take_json(a, f(self.h, zp.ptr, line, character));
    }
};

import builtin;
