//*
用 basalt 写的 basalt 语言服务器：std.lsp 管生命周期和文档表，编译器的 C 接口（capi.bsl）管分析和查询。
- 打开、改了文档：把文字交给会话（没存盘的那份），把它当入口重新查一遍，发诊断（有诊断的文件发；没有的只在以前发过时发一次空的清掉，
  分析里有整个 std，不能每个都发）；存盘、磁盘上的 .bsl / package.jsonc 变了（客户端支持就在 initialized 时注册监视）：
  开着的文档都重查（没开的文件、别的工具改的照磁盘上的）
- 悬停、跳转、引用、大纲、语义着色、类型提示、代码动作、改名：查这个文档最近一次的分析（C 接口给的就是 LSP 的 JSON，原样回；
  改不了名回 RequestFailed 带上为什么）；参数提示按文档现在的文字找调用、拿最近一次的分析找函数；补全当场再查；格式化整篇换
- 打开文档时在读的循环里（通知按顺序处理）当场查；改动先记下，后台的一个线程等安静了 debounce_ms（默认 150 ms）再查最新的那份
  （连着打字时不每个键都整个重查；debounce_ms 是 0 时照旧当场查）；请求在别的任务里并发查：会话一把锁（分析、补全），分析表一把锁（只管换和拿），
  分析的时候请求照样查旧的那份；旧的按引用计数放（换下来时还有请求在查的，最后一个查完的放）
*//

import std.core.io;
import std.core.log;
import std.core.sync;
import std.core.thread;
import std.core.time;
import std.core.mem;
import std.core.json;
import std.core.collections.{HashMap, List, Set};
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
    debounce_ms: u64 = 150,
    // 改了还没查的文档（URI）：didChange 记下、后台的线程等安静了再查
    dirty_lock: io.Mutex = .{},
    dirty: List([]u8) = .{},
    last_change: u64 = 0, // 最后一次改动的时刻（单调时钟的纳秒）
    wake: sync.Event = .{ .auto_reset = true },
    stopping: bool = false,
    busy: u32 = 0, // 后台的线程正在查（拿走 dirty 时在同一把锁里设上）
    worker: ?thread.Thread(void) = null,
    srv: ?*lsp.Server = null,
    legend_arena: mem.Arena, // 语义着色的图例（initialize 时从 C 接口读）
    watch: bool = false, // 客户端能动态注册 workspace/didChangeWatchedFiles
    published_lock: io.Mutex = .{},
    published: Set([]const u8) = .{}, // 发过非空诊断的文件（路径是自己的一份）

    const Entry = struct {
        path: []u8,
        an: capi.Analysis,
        refs: u32 = 1, // 表里算一个、正在查的请求各算一个：减到 0 才放
    };

    pub fn init(fs: io.Io, a: mem.Allocator, cc: *capi.Compiler) capi.Error!Server {
        return .{ .a = a, .fs = fs, .cc = cc, .session = try cc.session(), .legend_arena = mem.Arena.init(a) };
    }

    pub fn deinit(self: *Server) void {
        if (self.worker) |*w| {
            #atomic_store(&self.stopping, true, .release);
            self.wake.set();
            w.join();
        }
        for (self.dirty.items) |u| mem.free(self.a, u);
        self.dirty.deinit(self.a);
        var pit = self.published.iter();
        while (pit.next()) |k| mem.free(self.a, k);
        self.published.deinit(self.a);
        var it = self.analyses.iter();
        while (it.next()) |e| self.free_entry(e.value);
        self.analyses.deinit(self.a);
        self.session.deinit();
        self.legend_arena.deinit();
    }

    // ------------------------------------------------------------ lsp.Handler

    pub fn capabilities(self: *Server, p: *const lsp.protocol.InitializeParams) lsp.protocol.ServerCapabilities {
        if (p.capabilities.workspace) |w| {
            if (w.did_change_watched_files) |f| self.watch = f.dynamic_registration orelse false;
        }
        const la = self.legend_arena.allocator();
        var legend = lsp.protocol.SemanticTokensLegend{ .token_types = &.{}, .token_modifiers = &.{} };
        if (self.cc.semantic_legend(la)) |text| {
            legend = json.parse(lsp.protocol.SemanticTokensLegend, la, text, lsp.json_options) catch legend;
        } else |_| {}
        return .{
            .semantic_tokens_provider = .{ .semantic_tokens_options = .{ .legend = legend, .full = .{ .boolean = true } } },
            .signature_help_provider = .{ .trigger_characters = &.{ "(", "," }, .retrigger_characters = &.{","} },
            .code_action_provider = .{ .code_action_options = .{ .code_action_kinds = &.{ "quickfix", "refactor.extract", "refactor.rewrite" } } },
            .rename_provider = .{ .rename_options = .{ .prepare_provider = true } },
            .inlay_hint_provider = .{ .boolean = true },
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
        if (m == "initialized") {
            if (self.watch) srv.call_detached("client/registerCapability", watch_registration) catch {};
        } else if (m == "textDocument/didOpen") {
            const id = msg.params(UriOnly) catch return;
            self.reanalyze(srv, msg.a, id.text_document.uri) catch |e| log.warn($"analyzing {id.text_document.uri} failed: {#error_name(e)}");
        } else if (m == "textDocument/didChange" or m == "textDocument/didSave") {
            const id = msg.params(UriOnly) catch return;
            self.changed(srv, msg.a, id.text_document.uri);
        } else if (m == "workspace/didChangeWatchedFiles") { // 磁盘上的变了：开着的都重查（编辑器里改的照旧用没存盘的那份）
            const uris = srv.docs.uris(msg.a) catch return;
            for (uris) |u| self.changed(srv, msg.a, u);
        } else if (m == "textDocument/didClose") {
            const id = msg.params(UriOnly) catch return;
            const path = lsp.uri_to_path(msg.a, id.text_document.uri) catch return;
            {
                var g = self.session_lock.lock(self.fs);
                defer g.deinit();
                self.session.set_file(msg.a, path, null) catch {};
            }
            self.replace(path, null) catch {}; // 拿掉不分配
            if (self.unpublish(path)) srv.notify("textDocument/publishDiagnostics", Publish{ .uri = id.text_document.uri, .diagnostics = .{ .text = "[]" } }) catch {};
        }
    }

    // 文档改了：防抖时记下、等安静了后台查；debounce_ms 是 0 时当场查
    fn changed(self: *Server, srv: *lsp.Server, a: mem.Allocator, uri: []const u8) void {
        if (self.debounce_ms == 0) {
            self.reanalyze(srv, a, uri) catch |e| log.warn($"analyzing {uri} failed: {#error_name(e)}");
        } else {
            self.mark_dirty(srv, uri);
        }
    }

    pub fn request(self: *Server, srv: *lsp.Server, req: *jsonrpc.Request) void {
        const m = req.method();
        const a = req.arena.allocator();
        if (m == "textDocument/completion") {
            const p = req.params_or_fail(lsp.protocol.TextDocumentPositionParams) orelse return;
            const path = lsp.uri_to_path(a, p.text_document.uri) catch return;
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
        const path = lsp.uri_to_path(a, id.text_document.uri) catch return;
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
        } else if (m == "textDocument/semanticTokens/full") {
            reply_raw(req, e.an.semantic_tokens(a, path));
        } else if (m == "textDocument/inlayHint") {
            const p = req.params_or_fail(lsp.protocol.InlayHintParams) orelse return;
            reply_raw(req, e.an.inlay_hints(a, path, p.range.start.line as i32, p.range.end.line as i32));
        } else if (m == "textDocument/codeAction") {
            const p = req.params_or_fail(lsp.protocol.CodeActionParams) orelse return;
            const r = p.range;
            reply_raw(req, e.an.code_actions(a, path, r.start.line as i32, r.start.character as i32, r.end.line as i32, r.end.character as i32));
        } else if (m == "textDocument/signatureHelp") { // 按文档现在的文字找调用（可能比分析新）
            const p = req.params_or_fail(lsp.protocol.TextDocumentPositionParams) orelse return;
            const doc = srv.docs.get(a, id.text_document.uri) catch null;
            const text: ?[]const u8 = if (doc) |d| d.text.bytes else null;
            reply_raw(req, e.an.signature_help(a, path, text, p.position.line as i32, p.position.character as i32));
        } else if (m == "textDocument/prepareRename") {
            const p = req.params_or_fail(lsp.protocol.TextDocumentPositionParams) orelse return;
            reply_or_why(req, e.an.prepare_rename(a, path, p.position.line as i32, p.position.character as i32));
        } else if (m == "textDocument/rename") {
            const p = req.params_or_fail(lsp.protocol.RenameParams) orelse return;
            reply_or_why(req, e.an.rename(a, path, p.position.line as i32, p.position.character as i32, p.new_name));
        } else {
            req.fail(jsonrpc.method_not_found, "method not found") catch {};
        }
    }

    // ------------------------------------------------------------ 防抖：改动记下，后台的线程等安静了再查

    fn mark_dirty(self: *Server, srv: *lsp.Server, uri: []const u8) void {
        {
            var g = self.dirty_lock.lock(self.fs);
            defer g.deinit();
            var have = false;
            for (self.dirty.items) |u| {
                if (u == uri) have = true;
            }
            if (!have) {
                const copy = mem.dupe(self.a, u8, uri) catch return;
                self.dirty.push(self.a, copy) catch {
                    mem.free(self.a, copy);
                    return;
                };
            }
            #atomic_store(&self.last_change, time.Instant.now().ns, .release);
        }
        if (self.worker == null) { // 第一次改动时才起线程（读的循环里调，只有这一个线程碰 worker）
            self.srv = srv;
            self.worker = thread.spawn(self.a, .{ .name = "lsp-analyze" }, Server.debounced, .{self}) catch {
                self.debounce_ms = 0; // 起不了线程：以后当场查
                return;
            };
        }
        self.wake.set();
    }

    fn debounced(self: *Server) void {
        while (true) {
            self.wake.wait();
            if (#atomic_load(&self.stopping, .acquire)) return;
            while (true) { // 等到最后一次改动以后 debounce_ms 都没有新的
                const quiet = self.debounce_ms * 1000000;
                const since = time.Instant.now().ns -| #atomic_load(&self.last_change, .acquire);
                if (since >= quiet) break;
                thread.sleep(time.Duration.from_ns(quiet - since));
                if (#atomic_load(&self.stopping, .acquire)) return;
            }
            var todo: List([]u8) = .{};
            {
                var g = self.dirty_lock.lock(self.fs);
                defer g.deinit();
                todo = self.dirty;
                self.dirty = .{};
                #atomic_store(&self.busy, 1, .release);
            }
            defer #atomic_store(&self.busy, 0, .release);
            defer todo.deinit(self.a);
            for (todo.items) |uri| {
                var arena = mem.Arena.init(self.a);
                defer arena.deinit();
                self.reanalyze(self.srv.?, arena.allocator(), uri) catch |e| log.warn($"analyzing {uri} failed: {#error_name(e)}");
                mem.free(self.a, uri);
            }
        }
    }

    // 等记下的改动都查完（测试、关之前用）
    pub fn settle(self: *Server) void {
        while (true) {
            {
                var g = self.dirty_lock.lock(self.fs);
                defer g.deinit();
                if (self.dirty.items.len == 0 and #atomic_load(&self.busy, .acquire) == 0) return;
            }
            thread.sleep(time.Duration.from_ms(2));
        }
    }

    // ------------------------------------------------------------ 分析

    // 文档的最新文字交给会话、重新查、换上新的分析、发诊断
    fn reanalyze(self: *Server, srv: *lsp.Server, a: mem.Allocator, uri: []const u8) !void {
        const path = try lsp.uri_to_path(a, uri);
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
        try self.publish(srv, a, diags);
    }

    // 发诊断（bs_diagnostics 给的：路径 → Diagnostic[]，分析里的每个文件都有）：有诊断的发；
    // 没有的只在以前发过非空的时发一次空的（清掉旧的），别的不发
    fn publish(self: *Server, srv: *lsp.Server, a: mem.Allocator, diags: []const u8) !void {
        const v = try json.parse(json.Value, a, diags, .{});
        if (v != .object) return;
        for (v.object) |m| {
            const has = m.value == .array and m.value.array.len > 0;
            if (has) {
                try self.remember(m.key);
            } else if (!self.unpublish(m.key)) {
                continue;
            }
            var items: List(u8) = .{};
            defer items.deinit(a);
            var w = io.ListWriter{ .list = &items, .a = a };
            try json.write(w.writer(), m.value);
            const uri = try lsp.path_to_uri(a, m.key);
            try srv.notify("textDocument/publishDiagnostics", Publish{ .uri = uri, .diagnostics = json.Raw{ .text = items.items } });
        }
    }

    // 记下 path 发过非空的诊断
    fn remember(self: *Server, path: []const u8) mem.Error!void {
        var g = self.published_lock.lock(self.fs);
        defer g.deinit();
        if (self.published.contains(path)) return;
        const k = try mem.dupe(self.a, u8, path);
        errdefer mem.free(self.a, k);
        _ = try self.published.put(self.a, k);
    }

    // 拿掉 path 的记录；返回以前有没有发过非空的（有就要发一次空的清掉）
    fn unpublish(self: *Server, path: []const u8) bool {
        var g = self.published_lock.lock(self.fs);
        defer g.deinit();
        const k = self.published.take(path) orelse return false;
        mem.free(self.a, k);
        return true;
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

// 改名这类：C 接口给 {"error": "为什么"} 时回 RequestFailed（编辑器把为什么显示给人看），不然原样回
fn reply_or_why(req: *jsonrpc.Request, r: capi.Error![]u8) void {
    const text = r catch {
        reply_raw(req, r);
        return;
    };
    if (json.parse(Why, req.arena.allocator(), text, .{ .ignore_unknown = true })) |w| {
        if (w.error_) |why| {
            req.fail(lsp.protocol.LspErrorCodes.request_failed, why) catch {};
            return;
        }
    } else |_| {}
    reply_raw(req, r);
}

const Why = struct {
    error_: ?[]const u8 = null,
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
// 注册监视磁盘上的 .bsl 和包的清单（client/registerCapability 的参数；JSON 的形状同 lsp.protocol.RegistrationParams）
const watch_registration = Registrations{ .registrations = &.{.{ .id = "basalt-watch", .method = "workspace/didChangeWatchedFiles", .register_options = .{ .watchers = &.{ .{ .glob_pattern = "**/*.bsl" }, .{ .glob_pattern = "**/package.jsonc" } } } }} };

const Registrations = struct {
    registrations: []const Registration,
};

const Registration = struct {
    id: []const u8,
    method: []const u8,
    register_options: WatchOptions,
};

const WatchOptions = struct {
    watchers: []const Watcher,
};

const Watcher = struct {
    glob_pattern: []const u8,
};

const Publish = struct {
    uri: []const u8,
    diagnostics: json.Raw,
};

// ---------------------------------------------------------------- 测试

import builtin;

import std.core.testing;
import std.core.io.process;
import std.jsonrpc.framing;

const Seen = struct {
    id: ?i64 = null,
    method: ?[]const u8 = null,
    result: ?json.Raw = null,
    params: ?json.Raw = null,
    error_: ?json.Raw = null,
};

test "selfhost 的语言服务器：打开带错的文档发诊断，悬停、跳转、大纲、格式化、着色、参数提示、改名、代码动作经编译器的 C 接口" {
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
    const uri = try lsp.path_to_uri(al, path);
    const text = "const answer: u32 = 42;\\n\\npub fn  main() void {\\n    const x = answer + nope;\\n    _ = add(x, 2);\\n}\\n\\nfn add(p: u32, q: u32) u32 {\\n    return p + q;\\n}\\n"; // 放进 JSON 的字符串里：\n 写成转义
    const msgs = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"processId\":null,\"rootUri\":null,\"capabilities\":{}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}",
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\",\"languageId\":\"basalt\",\"version\":1,\"text\":\"{text}\"}}}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/hover\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"position\":{{\"line\":3,\"character\":15}}}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/definition\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"position\":{{\"line\":3,\"character\":15}}}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"textDocument/documentSymbol\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}}}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"textDocument/formatting\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"options\":{{\"tabSize\":4,\"insertSpaces\":true}}}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"textDocument/semanticTokens/full\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}}}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"textDocument/inlayHint\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":9,\"character\":0}}}}}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"textDocument/signatureHelp\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"position\":{{\"line\":4,\"character\":15}}}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"textDocument/prepareRename\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"position\":{{\"line\":0,\"character\":7}}}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"textDocument/rename\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"position\":{{\"line\":0,\"character\":7}},\"newName\":\"reply\"}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"textDocument/rename\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"position\":{{\"line\":0,\"character\":7}},\"newName\":\"has space\"}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"textDocument/codeAction\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"range\":{{\"start\":{{\"line\":3,\"character\":14}},\"end\":{{\"line\":3,\"character\":27}}}},\"context\":{{\"diagnostics\":[]}}}}}}"),
        "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"shutdown\"}",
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
    var results: [16]?[]const u8 = undefined;
    for (&results) |*r| r.* = null;
    var failures: [16]?[]const u8 = undefined;
    for (&failures) |*f| f.* = null;
    var back = io.BytesReader.init(out.items);
    var r = framing.Reader{ .r = back.reader() };
    defer r.deinit(a);
    while (try r.next(a, .content_length)) |body| {
        const s = try json.parse(Seen, al, body, .{});
        if (s.method) |m| {
            if (m == "textDocument/publishDiagnostics" and text_has(s.params.?.text, "nope")) diag_seen = true;
        } else if (s.id) |id| {
            results[id as usize] = if (s.result) |res| res.text else "null";
            if (s.error_) |e| failures[id as usize] = e.text;
        }
    }
    try #expect(diag_seen);
    try #expect(text_has(results[1].?, "semanticTokensProvider") and text_has(results[1].?, "tokenTypes") and text_has(results[1].?, "prepareProvider"));
    try #expect(text_has(results[6].?, "\"data\":[")); // 着色
    try #expect(text_has(results[7].?, "[")); // 类型提示（x 的类型推不出来：可以是空的）
    try #expect(text_has(results[8].?, "p: u32") and text_has(results[8].?, "\"activeParameter\":1")); // add(x, 2) 的第二个参数
    try #expect(text_has(results[9].?, "\"placeholder\":\"answer\""));
    try #expect(text_has(results[10].?, "\"changes\"") and text_has(results[10].?, "reply"));
    try #expect(failures[11] != null and text_has(failures[11].?, "-32803")); // 名字不合法：RequestFailed
    try #expect(text_has(results[12].?, "["));
    try #expect(text_has(results[2].?, "u32")); // 悬停在 answer 上
    try #expect(text_has(results[3].?, "\"line\":0")); // 跳到第 0 行的声明
    try #expect(text_has(results[4].?, "answer") and text_has(results[4].?, "main"));
    try #expect(text_has(results[5].?, "pub fn main()")); // 格式化：两个空格并成一个
}

test "selfhost 的语言服务器：改动记下、等安静了在后台查，查到改好的就发空的诊断" {
    const a = testing.allocator();
    const lib = try process.env_var(a, "BASALT_LIB");
    if (lib == null) return;
    mem.free(a, lib.?);
    var cc = try capi.Compiler.load(a);
    defer cc.deinit();
    var server = try Server.init(io.blocking(), a, &cc);
    defer server.deinit();
    server.debounce_ms = 20;

    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const tmp = (try process.env_var(al, if (builtin.os == .windows) "TEMP" else "TMPDIR")) orelse try mem.dupe(al, u8, "/tmp");
    const dir = try fmt.alloc_print(al, $"{tmp}/basalt-selfhost-test2");
    var blk = io.blocking();
    blk.make_dir(dir) catch {};
    const path = try fmt.alloc_print(al, $"{dir}/main.bsl");
    try io.write_file(io.blocking(), path, "pub fn main() void {}\n");
    const uri = try lsp.path_to_uri(al, path);
    const msgs = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"processId\":null,\"rootUri\":null,\"capabilities\":{}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}",
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\",\"languageId\":\"basalt\",\"version\":1,\"text\":\"pub fn main() void {{ _ = nope; }}\"}}}}}}"),
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\",\"version\":2}},\"contentChanges\":[{{\"text\":\"pub fn main() void {{}}\"}}]}}}}"),
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\"}",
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
    server.settle(); // 后台的那次查完（它也往 out 里发诊断）

    var first_has_error = false;
    var last_for_file: []const u8 = "";
    var seen: u32 = 0;
    var back = io.BytesReader.init(out.items);
    var r = framing.Reader{ .r = back.reader() };
    defer r.deinit(a);
    while (try r.next(a, .content_length)) |body| {
        const s = try json.parse(Seen, al, body, .{});
        if (s.method) |m| {
            if (m != "textDocument/publishDiagnostics" or !text_has(s.params.?.text, "main.bsl")) continue;
            if (seen == 0) first_has_error = text_has(s.params.?.text, "nope");
            last_for_file = s.params.?.text;
            seen += 1;
        }
    }
    try #expect(first_has_error);
    try #expect(seen >= 2 and text_has(last_for_file, "\"diagnostics\":[]"));
}

test "selfhost 的语言服务器：注册监视，磁盘上的依赖改好了重查、清掉它的诊断；没诊断的文件（std 的）不发" {
    const a = testing.allocator();
    const lib = try process.env_var(a, "BASALT_LIB");
    if (lib == null) return;
    mem.free(a, lib.?);
    var cc = try capi.Compiler.load(a);
    defer cc.deinit();
    var server = try Server.init(io.blocking(), a, &cc);
    defer server.deinit();
    server.debounce_ms = 0; // 在读的循环里当场查：读到第二段以前第一段的都查完了

    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const tmp = (try process.env_var(al, if (builtin.os == .windows) "TEMP" else "TMPDIR")) orelse try mem.dupe(al, u8, "/tmp");
    const dir = try fmt.alloc_print(al, $"{tmp}/basalt-selfhost-test3");
    var blk = io.blocking();
    blk.make_dir(dir) catch {};
    const main_path = try fmt.alloc_print(al, $"{dir}/main.bsl");
    const dep_path = try fmt.alloc_print(al, $"{dir}/dep.bsl");
    try io.write_file(io.blocking(), main_path, "import .dep;\n\npub fn main() void {\n    _ = dep.f();\n}\n");
    try io.write_file(io.blocking(), dep_path, "pub fn f() u32 {\n    return nope;\n}\n");
    const main_uri = try lsp.path_to_uri(al, main_path);
    const dep_uri = try lsp.path_to_uri(al, dep_path);
    const first = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"processId\":null,\"rootUri\":null,\"capabilities\":{\"workspace\":{\"didChangeWatchedFiles\":{\"dynamicRegistration\":true}}}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}",
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{main_uri}\",\"languageId\":\"basalt\",\"version\":1,\"text\":\"import .dep;\\n\\npub fn main() void {{\\n    _ = dep.f();\\n}}\\n\"}}}}}}"),
    };
    const second = [_][]const u8{
        try fmt.alloc_print(al, $"{{\"jsonrpc\":\"2.0\",\"method\":\"workspace/didChangeWatchedFiles\",\"params\":{{\"changes\":[{{\"uri\":\"{dep_uri}\",\"type\":2}}]}}}}"),
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\"}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}",
    };
    var in1: List(u8) = .{};
    defer in1.deinit(a);
    var w1 = io.ListWriter{ .list = &in1, .a = a };
    for (first) |m| try framing.write(w1.writer(), .content_length, m);
    var in2: List(u8) = .{};
    defer in2.deinit(a);
    var w2 = io.ListWriter{ .list = &in2, .a = a };
    for (second) |m| try framing.write(w2.writer(), .content_length, m);
    // 第一段读完（都处理完了才会再读）时把 dep.bsl 改好，再给第二段
    var src = Staged{ .first = io.BytesReader.init(in1.items), .second = io.BytesReader.init(in2.items), .path = dep_path, .fixed = "pub fn f() u32 {\n    return 1;\n}\n" };
    var out: List(u8) = .{};
    defer out.deinit(a);
    var ow = io.ListWriter{ .list = &out, .a = a };
    var srv = lsp.Server.init(io.blocking(), a, &src as io.Reader, ow.writer());
    defer srv.deinit();
    try #expect(try srv.run(&server as lsp.Handler) == 0);

    var registered = false;
    var dep_seen: List([]const u8) = .{};
    defer dep_seen.deinit(al);
    var others: u32 = 0;
    var back = io.BytesReader.init(out.items);
    var r = framing.Reader{ .r = back.reader() };
    defer r.deinit(a);
    while (try r.next(a, .content_length)) |body| {
        const m = try json.parse(Seen, al, body, .{});
        const method = m.method orelse continue;
        if (method == "client/registerCapability") {
            registered = text_has(m.params.?.text, "workspace/didChangeWatchedFiles") and text_has(m.params.?.text, "**/*.bsl");
        } else if (method == "textDocument/publishDiagnostics") {
            if (text_has(m.params.?.text, "dep.bsl")) try dep_seen.push(al, m.params.?.text) else others += 1;
        }
    }
    try #expect(registered);
    try #expect(others == 0); // main.bsl 和 std 的文件没诊断、以前也没发过：不发
    try #expect(dep_seen.items.len == 2 and text_has(dep_seen.items[0], "nope") and text_has(dep_seen.items[1], "\"diagnostics\":[]"));
}

// 先读完 first，再把 path 写成 fixed，接着读 second
const Staged = struct {
    first: io.BytesReader,
    second: io.BytesReader,
    path: []const u8,
    fixed: []const u8,
    switched: bool = false,

    pub fn read(self: *Staged, buf: []u8) io.Error!usize {
        if (!self.switched) {
            const n = try self.first.read(buf);
            if (n > 0) return n;
            self.switched = true;
            io.write_file(io.blocking(), self.path, self.fixed) catch return error.read_failed;
        }
        return self.second.read(buf);
    }
};

fn text_has(s: []const u8, part: []const u8) bool {
    if (part.len > s.len) return false;
    for (0..s.len - part.len + 1) |i| {
        if (mem.eql(s[i .. i + part.len], part)) return true;
    }
    return false;
}

import std.core.fmt;
