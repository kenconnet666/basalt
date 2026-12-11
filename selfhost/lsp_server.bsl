//*
用 basalt 写的 basalt 语言服务器：std.lsp 管生命周期和文档表，编译器的 C 接口（capi.bsl）管分析和查询。
- 打开、改了文档：把文字交给会话（没存盘的那份），把它当入口重新查一遍，发诊断（查到的每个文件都发，没有诊断的发空的清掉旧的）
- 悬停、跳转、引用、大纲：查这个文档最近一次的分析（C 接口给的就是 LSP 的 JSON，原样回）；补全当场再查；格式化整篇换
- 分析在读的循环里（通知按顺序处理）做；请求在别的任务里并发查：会话一把锁（分析、补全），分析表一把锁（只管换和拿），
  分析的时候请求照样查旧的那份；旧的按引用计数放（换下来时还有请求在查的，最后一个查完的放）
*//

import std.core.io;
import std.core.log;
import std.core.mem;
import std.core.json;
import std.core.collections.{HashMap, List};
import std.jsonrpc;
import std.lsp;
import .capi;

pub const Server = struct {
    a: mem.Allocator,
    fs: io.Io,
    cc: *capi.Compiler,
    session: capi.Session,
    session_lock: io.Mutex = .{}, // session（C 接口的会话不能几个线程同时用）
    table_lock: io.Mutex = .{}, // analyses
    analyses: HashMap([]const u8, *Entry) = .{}, // 文档的路径 → 最近一次分析（Entry 单独分配：表长了也不挪，查着的请求拿得住）

    const Entry = struct {
        path: []u8,
        an: capi.Analysis,
        refs: u32 = 1, // 表里算一个、正在查的请求各算一个：减到 0 才放
    };

    pub fn init(fs: io.Io, a: mem.Allocator, cc: *capi.Compiler) capi.Error!Server {
        return .{ .a = a, .fs = fs, .cc = cc, .session = try cc.session() };
    }

    pub fn deinit(self: *Server) void {
        var it = self.analyses.iter();
        while (it.next()) |e| self.free_entry(e.value);
        self.analyses.deinit(self.a);
        self.session.deinit();
    }

    // ------------------------------------------------------------ lsp.Handler

    pub fn capabilities(self: *Server, p: *const lsp.protocol.InitializeParams) lsp.protocol.ServerCapabilities {
        _ = self;
        _ = p;
        return .{
            .hover_provider = .{ .boolean = true },
            .definition_provider = .{ .boolean = true },
            .references_provider = .{ .boolean = true },
            .document_symbol_provider = .{ .boolean = true },
            .document_formatting_provider = .{ .boolean = true },
            .completion_provider = .{},
        };
    }

    pub fn notification(self: *Server, srv: *lsp.Server, msg: *const jsonrpc.Message) void {
        const m = msg.method;
        if (m == "textDocument/didOpen" or m == "textDocument/didChange") {
            const id = msg.params(UriOnly) catch return;
            self.reanalyze(srv, msg.a, id.text_document.uri) catch |e| log.warn($"analyzing {id.text_document.uri} failed: {#error_name(e)}");
        } else if (m == "textDocument/didClose") {
            const id = msg.params(UriOnly) catch return;
            const path = uri_to_path(msg.a, id.text_document.uri) catch return;
            {
                var g = self.session_lock.lock(self.fs);
                defer g.deinit();
                self.session.set_file(msg.a, path, null) catch {};
            }
            self.replace(path, null) catch {}; // 拿掉不分配
        }
    }

    pub fn request(self: *Server, srv: *lsp.Server, req: *jsonrpc.Request) void {
        const m = req.method();
        const a = req.arena.allocator();
        if (m == "textDocument/completion") {
            const p = req.params_or_fail(lsp.protocol.TextDocumentPositionParams) orelse return;
            const path = uri_to_path(a, p.text_document.uri) catch return;
            var g = self.session_lock.lock(self.fs);
            const out = self.session.completion(a, path, p.position.line as i32, p.position.character as i32);
            g.deinit();
            reply_raw(req, out);
            return;
        }
        if (m == "textDocument/formatting") {
            const p = req.params_or_fail(lsp.protocol.DocumentFormattingParams) orelse return;
            self.format(srv, req, p.text_document.uri);
            return;
        }
        const id = req.params_or_fail(UriOnly) orelse return;
        const path = uri_to_path(a, id.text_document.uri) catch return;
        const e = self.acquire(path) orelse {
            req.reply(json.Raw{ .text = "null" }) catch {};
            return;
        };
        defer self.release(e);
        if (m == "textDocument/hover" or m == "textDocument/definition") {
            const p = req.params_or_fail(lsp.protocol.TextDocumentPositionParams) orelse return;
            const line = p.position.line as i32;
            const ch = p.position.character as i32;
            reply_raw(req, if (m == "textDocument/hover") e.an.hover(a, path, line, ch) else e.an.definition(a, path, line, ch));
        } else if (m == "textDocument/references") {
            const p = req.params_or_fail(lsp.protocol.ReferenceParams) orelse return;
            reply_raw(req, e.an.references(a, path, p.position.line as i32, p.position.character as i32, p.context.include_declaration));
        } else if (m == "textDocument/documentSymbol") {
            reply_raw(req, e.an.document_symbols(a, path));
        } else {
            req.fail(jsonrpc.method_not_found, "method not found") catch {};
        }
    }

    // ------------------------------------------------------------ 分析

    // 文档的最新文字交给会话、重新查、换上新的分析、发诊断
    fn reanalyze(self: *Server, srv: *lsp.Server, a: mem.Allocator, uri: []const u8) !void {
        const path = try uri_to_path(a, uri);
        const doc = (try srv.docs.get(a, uri)) orelse return;
        var an = an: {
            var g = self.session_lock.lock(self.fs);
            defer g.deinit();
            try self.session.set_file(a, path, doc.text.bytes);
            break :an try self.session.analyze(a, path);
        };
        const diags = an.diagnostics(a) catch |err| {
            an.deinit();
            return err;
        };
        try self.install(path, an);
        try publish(srv, a, diags);
    }

    // an 放进表里、换掉 path 原来的（an 交给表：失败时这里放掉）
    fn install(self: *Server, path: []const u8, an: capi.Analysis) mem.Error!void {
        var owned = an;
        errdefer owned.deinit();
        const e = try mem.create(self.a, Entry);
        errdefer mem.destroy(self.a, e);
        e.* = .{ .path = try mem.dupe(self.a, u8, path), .an = owned };
        errdefer mem.free(self.a, e.path);
        try self.replace(path, e);
    }

    // 拿最近一次分析来查（引用加一；用完 release）
    fn acquire(self: *Server, path: []const u8) ?*Entry {
        var g = self.table_lock.lock(self.fs);
        defer g.deinit();
        const e = self.analyses.get(path) orelse return null;
        _ = #atomic_rmw(&e.refs, .add, 1, .acq_rel);
        return e;
    }

    fn release(self: *Server, e: *Entry) void {
        if (#atomic_rmw(&e.refs, .sub, 1, .acq_rel) == 1) self.free_entry(e); // 表里已经换掉了：最后一个查完的放
    }

    // 表里 path 的分析换成 e（null 是拿掉）；换下来的那份还有请求在查的由最后一个查完的放
    fn replace(self: *Server, path: []const u8, e: ?*Entry) mem.Error!void {
        var g = self.table_lock.lock(self.fs);
        defer g.deinit();
        const old = self.analyses.remove(path);
        if (e) |n| try self.analyses.put(self.a, n.path, n);
        if (old) |o| {
            if (#atomic_rmw(&o.refs, .sub, 1, .acq_rel) == 1) self.free_entry(o);
        }
    }

    fn free_entry(self: *Server, e: *Entry) void {
        e.an.deinit();
        mem.free(self.a, e.path);
        mem.destroy(self.a, e);
    }

    // 整篇格式化：有改动回一个换掉全文的 TextEdit，没改动、有语法错回空的
    fn format(self: *Server, srv: *lsp.Server, req: *jsonrpc.Request, uri: []const u8) void {
        const a = req.arena.allocator();
        const doc = (srv.docs.get(a, uri) catch null) orelse {
            req.reply(json.Raw{ .text = "[]" }) catch {};
            return;
        };
        const out = (self.cc.format(a, doc.text.bytes) catch null) orelse {
            req.reply(json.Raw{ .text = "[]" }) catch {};
            return;
        };
        if (mem.eql(out, doc.text.bytes)) {
            req.reply(json.Raw{ .text = "[]" }) catch {};
            return;
        }
        const end = doc.text.position_of(doc.text.bytes.len, srv.docs.encoding);
        const edits = [_]lsp.protocol.TextEdit{.{ .range = .{ .start = .{ .line = 0, .character = 0 }, .end = end }, .new_text = out }};
        req.reply(edits[0..]) catch {};
    }
};

// 读通知 / 请求的参数时只要 textDocument.uri
const UriOnly = struct {
    text_document: lsp.protocol.TextDocumentIdentifier,
};

// C 接口给的 JSON 原样回（出错时回 internal_error）
fn reply_raw(req: *jsonrpc.Request, r: capi.Error![]u8) void {
    if (r) |text| {
        req.reply(json.Raw{ .text = text }) catch {};
    } else |e| {
        req.fail(jsonrpc.internal_error, #error_name(e)) catch {};
    }
}

// {"路径": [Diagnostic…], …} → 每个文件发一条 textDocument/publishDiagnostics
fn publish(srv: *lsp.Server, a: mem.Allocator, diags: []const u8) !void {
    const v = try json.parse(json.Value, a, diags, .{});
    if (v != .object) return;
    for (v.object) |m| {
        var items: List(u8) = .{};
        defer items.deinit(a);
        var w = io.ListWriter{ .list = &items, .a = a };
        try json.write(w.writer(), m.value);
        const uri = try path_to_uri(a, m.key);
        try srv.notify("textDocument/publishDiagnostics", Publish{ .uri = uri, .diagnostics = json.Raw{ .text = items.items } });
    }
}

const Publish = struct {
    uri: []const u8,
    diagnostics: json.Raw,
};

// ---------------------------------------------------------------- URI 和路径

// file:///C:/x/y.bsl → C:/x/y.bsl（%xx 解开）；Linux 的 file:///home/x → /home/x
pub fn uri_to_path(a: mem.Allocator, uri: []const u8) mem.Error![]u8 {
    var rest = uri;
    if (rest.len >= 7 and mem.eql(rest[0..7], "file://")) rest = rest[7..];
    // Windows 的 /C:/… 去掉打头的 /（VS Code 写成 /c%3A/…）
    if (builtin.os == .windows and rest.len >= 3 and rest[0] == '/' and (rest[2] == ':' or (rest.len >= 5 and mem.eql(rest[2..5], "%3A")))) rest = rest[1..];
    var out: List(u8) = .{};
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const c = rest[i];
        if (c == '%' and i + 2 < rest.len) {
            if (hex(rest[i + 1])) |hi| {
                if (hex(rest[i + 2])) |lo| {
                    try out.push(a, (hi * 16 + lo) as u8);
                    i += 2;
                    continue;
                }
            }
        }
        try out.push(a, c);
    }
    return out.to_owned_slice(a);
}

// 路径 → file:// URI（不是字母数字和 /._-~: 的按 %xx 写）
pub fn path_to_uri(a: mem.Allocator, path: []const u8) mem.Error![]u8 {
    var out: List(u8) = .{};
    errdefer out.deinit(a);
    try out.append_slice(a, if (path.len > 0 and path[0] == '/') "file://" else "file:///");
    const digits = "0123456789ABCDEF";
    for (path) |c0| {
        const c = if (c0 == '\\') '/' else c0;
        const plain = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '/' or c == '.' or c == '_' or c == '-' or c == '~' or c == ':';
        if (plain) {
            try out.push(a, c);
        } else {
            try out.push(a, '%');
            try out.push(a, digits[c >> 4]);
            try out.push(a, digits[c & 15]);
        }
    }
    return out.to_owned_slice(a);
}

fn hex(c: u8) ?u32 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

import builtin;

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.core.io.process;
import std.jsonrpc.framing;

const Seen = struct {
    id: ?i64 = null,
    method: ?[]const u8 = null,
    result: ?json.Raw = null,
    params: ?json.Raw = null,
};

test "selfhost 的语言服务器：打开带错的文档发诊断，悬停、跳转、大纲、格式化经编译器的 C 接口" {
    const a = testing.allocator();
    const lib = try process.env_var(a, "BASALT_LIB");
    if (lib == null) return; // 不是 basalt test 起的（找不到编译器的库）：跳过
    mem.free(a, lib.?);
    var cc = try capi.Compiler.load(a);
    defer cc.deinit();
    var server = try Server.init(io.blocking(), a, &cc);
    defer server.deinit();

    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    // 分析要入口在磁盘上（内容用编辑器给的那份）：临时目录里放一个旧的 main.bsl
    const tmp = (try process.env_var(al, if (builtin.os == .windows) "TEMP" else "TMPDIR")) orelse try mem.dupe(al, u8, "/tmp");
    const dir = try fmt.alloc_print(al, $"{tmp}/basalt-selfhost-test");
    var blk = io.blocking();
    blk.make_dir(dir) catch {}; // 已经有了也行
    const path = try fmt.alloc_print(al, $"{dir}/main.bsl");
    try io.write_file(io.blocking(), path, "pub fn main() void {}\n");
    const uri = try path_to_uri(al, path);
    const text = "const answer: u32 = 42;\\n\\npub fn  main() void {\\n    const x = answer + nope;\\n    _ = x;\\n}\\n"; // 放进 JSON 的字符串里：\n 写成转义
    const msgs = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"processId\":null,\"rootUri\":null,\"capabilities\":{}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}",
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\",\"languageId\":\"basalt\",\"version\":1,\"text\":\"{text}\"}}}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/hover\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"position\":{{\"line\":3,\"character\":15}}}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/definition\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"position\":{{\"line\":3,\"character\":15}}}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"textDocument/documentSymbol\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}}}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"textDocument/formatting\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"options\":{{\"tabSize\":4,\"insertSpaces\":true}}}}}}"),
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"shutdown\"}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}",
    };
    var input: List(u8) = .{};
    defer input.deinit(a);
    var iw = io.ListWriter{ .list = &input, .a = a };
    for (msgs) |m| try framing.write(iw.writer(), .content_length, m);
    var src = io.BytesReader.init(input.items);
    var out: List(u8) = .{};
    defer out.deinit(a);
    var ow = io.ListWriter{ .list = &out, .a = a };
    var srv = lsp.Server.init(io.blocking(), a, src.reader(), ow.writer());
    defer srv.deinit();
    try #expect(try srv.run(&server as lsp.Handler) == 0);

    var diag_seen = false;
    var results: [8]?[]const u8 = undefined;
    for (&results) |*r| r.* = null;
    var back = io.BytesReader.init(out.items);
    var r = framing.Reader{ .r = back.reader() };
    defer r.deinit(a);
    while (try r.next(a, .content_length)) |body| {
        const s = try json.parse(Seen, al, body, .{});
        if (s.method) |m| {
            if (m == "textDocument/publishDiagnostics" and text_has(s.params.?.text, "nope")) diag_seen = true;
        } else if (s.id) |id| {
            results[id as usize] = if (s.result) |res| res.text else "null";
        }
    }
    try #expect(diag_seen);
    try #expect(text_has(results[2].?, "u32")); // 悬停在 answer 上
    try #expect(text_has(results[3].?, "\"line\":0")); // 跳到第 0 行的声明
    try #expect(text_has(results[4].?, "answer") and text_has(results[4].?, "main"));
    try #expect(text_has(results[5].?, "pub fn main()")); // 格式化：两个空格并成一个
}

fn text_has(s: []const u8, part: []const u8) bool {
    if (part.len > s.len) return false;
    for (0..s.len - part.len + 1) |i| {
        if (mem.eql(s[i .. i + part.len], part)) return true;
    }
    return false;
}

import std.core.fmt;
