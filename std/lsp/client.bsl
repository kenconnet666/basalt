//*
语言服务器的另一头：起一个服务器进程，当它的编辑器（2027-01-01 自己定的）。编辑器接别的语言（clangd、rust-analyzer、pyright……）、
写脚本拿现成的服务器查代码、给自己写的服务器做端到端的测试，都是它。

    var mine = Mine{};                                                   // 实现 lsp.Listener：诊断来了叫它
    const c = try lsp.Client.start(fs, a, .{ .argv = &.{"clangd"}, .root = "C:/code/app", .listener = &mine as lsp.Listener });
    defer c.stop();
    try c.open(uri, "cpp", text);                                        // 改了 c.change(uri, text)，关了 c.close(uri)
    const d = c.doc(al, uri).!;                                          // 换行列用：d.position_of(第几个字节)
    const h = try c.ask(al, protocol.HoverRequest, .{ .text_document = .{ .uri }, .position = d.position_of(at) });

- start 等握手完才回来；没有这个程序是 error.not_found。服务器说的能力在 c.capabilities，没说会的别问（多半回“没有这个方法”）。
- ask 等答复：服务器回了错误的是 error.request_failed（那句话 diag.error_said 拿），进程没了是 error.disconnected，
  过了 patience（默认 10 秒）是 error.timed_out。几个线程可以一起问。
- 改动只发不一样的那一段（服务器说会增量的话），全文自己比。
- 诊断、别的通知在读的那个线程上叫 listener：里面别再 ask（会等自己），记下来叫醒别人去做。
- 改法（CodeActionRequest）给的是对象：没有 edit、有 data 的，挑中了再 ask(CodeActionResolveRequest)；带 command 的再
  ask(ExecuteCommandRequest)，它多半反过来请你改几处（workspace/applyEdit，在 listener.request 里应一声）。
- 服务器反过来问的：要设置（workspace/configuration）给 options.settings 里那一项，登记能力、建进度条这些应一声，别的交给 listener。
*//

import std.core.json;
import std.core.mem;
import std.core.time;
import std.diag;
import std.io;
import std.io.process;
import std.jsonrpc;
import .documents.{Documents, Encoding, Snapshot, path_to_uri};
import .protocol;
import .server.{json_options};

/// 服务器主动说的话。都在读的线程上叫；参数里的字叫完就没了，要留的自己抄
pub const Listener = interface {
    /// 一个文件的诊断整个换成这些（空的是没有问题了）
    fn diagnostics(self: *Self, p: *const protocol.PublishDiagnosticsParams) void;

    /// 别的通知：进度（$/progress）、日志，和请重新要一遍的（workspace/semanticTokens/refresh、workspace/inlayHint/refresh……）
    fn notification(self: *Self, msg: *const jsonrpc.Message) void { _ = self; _ = msg; }

    /// 这边没应的请求（workspace/applyEdit……）：自己 req.reply。不管的回“没有这个方法”
    fn request(self: *Self, req: *jsonrpc.Request) void { _ = self; _ = req; }
};

pub const ClientOptions = struct {
    argv: []const []const u8,
    root: []const u8 = "", // 打开的文件夹；空的是不在哪个文件夹里
    name: []const u8 = "basalt", // 自己叫什么，服务器记日志用
    listener: ?Listener = null,
    settings: ?json.Value = null, // 给服务器的设置，要活到 stop；一项照名字里的点往里找（"python.analysis"）
    initialization: ?json.Value = null, // initialize 带的 initializationOptions，各家自己定
    patience: time.Duration = comptime .from_secs(10) // 一次最多等多久；握手也算
};

pub const Client = struct {
    fs: io.Io,
    a: mem.Allocator,
    child: process.Child,
    ep: jsonrpc.Endpoint,
    docs: Documents,
    group: io.Group,
    o: ClientOptions,
    arena: mem.Arena, // 能力里的字
    capabilities: protocol.ServerCapabilities = .{},
    about: ?protocol.ServerInfo = null, // 服务器叫什么、第几版
    input: Pipe = undefined,
    output: Pipe = undefined,

    /// 起服务器、握手。o 里的东西要活到 stop
    pub fn start(fs: io.Io, a: mem.Allocator, o: ClientOptions) !*Client {
        var child = try process.spawn(fs, .{
            .argv = o.argv, .cwd = if (o.root.len == 0) null else o.root, .stdin = .pipe, .stdout = .pipe,
            .stderr = .ignore
        });
        const self = mem.create(a, Client);
        self.* = .{
            .fs, .a, .child, .o, .docs = .init(fs, a), .group = .init(fs, a), .arena = .init(a),
            .input = .{ .fs, .f = child.stdin.! }, .output = .{ .fs, .f = child.stdout.! }, .ep = undefined
        };
        self.ep = .init(fs, a, &self.output as io.Reader, &self.input as io.Writer, .content_length);
        self.ep.json = json_options;
        self.ep.patience = o.patience;
        errdefer self.stop();
        try self.group.spawn(listen, .{self});
        try self.greet();
        return self;
    }

    fn greet(self: *Client) !void {
        const al = self.arena.allocator();
        const root: ?[]const u8 = if (self.o.root.len == 0) null else try path_to_uri(al, self.o.root);
        const folder = [_]protocol.WorkspaceFolder{.{ .uri = root ?? "", .name = io.path.file_name(self.o.root) }};
        const r = try self.ask(al, protocol.InitializeRequest, .{
            .process_id = process.id() as i32, .client_info = .{ .name = self.o.name }, .root_uri = root,
            .capabilities = comptime able(), .initialization_options = self.o.initialization,
            .workspace_folders = if (root == null) null else &folder
        });
        self.capabilities = r.capabilities;
        self.about = r.server_info;
        if (r.capabilities.position_encoding) |x| self.docs.encoding = Encoding.from_name(x) ?? .utf16;
        try self.ep.notify("initialized", protocol.InitializedParams{});
        if (self.o.settings) |s| (try self.ep.notify("workspace/didChangeConfiguration", .{ .settings = s }));
    }

    /// 请它退出，不听的结束它；放掉自己
    pub fn stop(self: *Client) void {
        self.ep.patience = .from_secs(2);
        if (self.ep.call(self.arena.allocator(), "shutdown", null as ?bool, json.Raw)) |_| {
            self.ep.notify("exit", null as ?bool) catch {};
        } else |_| {}
        if (self.child.stdin) |f| f.close(self.fs); // 有的服务器只认标准输入关了
        self.child.stdin = null;
        const began = time.Instant.now();
        while (self.child.try_wait() == null) {
            if (began.elapsed().ms() > 2000) { self.child.kill(self.fs); _ = self.child.wait(self.fs); break; }
            self.fs.sleep(.from_ms(5)) catch {};
        }
        self.group.wait(); // 读的线程：它的标准输出断了就完
        if (self.child.stdout) |f| f.close(self.fs);
        self.ep.deinit();
        self.docs.deinit();
        self.arena.deinit();
        mem.destroy(self.a, self);
    }

    /// 当场结束服务器，不等它：正等着答复的都放掉（error.disconnected），别的线程上也能叫。之后照样要 stop
    pub fn hang_up(self: *Client) void { self.child.kill(self.fs); }

    /// 服务器还在不在
    pub fn alive(self: *const Client) bool { return !self.ep.closed; }

    /// 问一句、等答复：c.ask(al, protocol.HoverRequest, .{ … })。答案从 a 分配
    pub fn ask(self: *Client, @arena a: mem.Allocator, R: type, p: R.Params) !R.Result {
        return switch (try self.ep.call(a, R.method, p, R.Result)) {
            .ok => |x| x,
            .err => |e| diag.fail(error.request_failed, $"{R.method}: {e.message}"),
        };
    }

    /// 打开一个文件；language 照协议的叫法（"cpp"、"rust"、"python"、"typescript"……）
    pub fn open(self: *Client, uri: []const u8, language: []const u8, text: []const u8) !void {
        const item = protocol.TextDocumentItem{ .uri, .language_id = language, .version = 1, .text };
        try self.docs.open(item);
        return self.ep.notify("textDocument/didOpen", protocol.DidOpenTextDocumentParams{ .text_document = item });
    }

    /// 全文变成了 text；没变的不发
    pub fn change(self: *Client, uri: []const u8, text: []const u8) !void {
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        const was = self.docs.get(arena.allocator(), uri) ?? return error.not_open;
        const part = was.edit_to(text) ?? return;
        const one = [_]protocol.TextDocumentContentChangeEvent{
            if (self.incremental())
                .{ .text_document_content_change_partial = .{ .range = part.range, .text = part.new_text } }
                else .{ .text_document_content_change_whole_document = .{ .text } }
        };
        const p = protocol.DidChangeTextDocumentParams{
            .text_document = .{ .uri, .version = was.version + 1 }, .content_changes = &one
        };
        self.docs.change(p);
        return self.ep.notify("textDocument/didChange", p);
    }

    pub fn saved(self: *Client, uri: []const u8) !void {
        return self.ep.notify("textDocument/didSave", protocol.DidSaveTextDocumentParams{ .text_document = .{ .uri } });
    }

    pub fn close(self: *Client, uri: []const u8) !void {
        self.docs.close(uri);
        return self.ep.notify(
            "textDocument/didClose",
            protocol.DidCloseTextDocumentParams{ .text_document = .{ .uri } }
        );
    }

    /// 开着的文件现在的样子（从 a 拷一份）：字节和行列互换用它；没开着是 null
    pub fn doc(self: *Client, a: mem.Allocator, uri: []const u8) ?Snapshot { return self.docs.get(a, uri); }

    fn incremental(self: *const Client) bool {
        return switch (self.capabilities.text_document_sync ?? return false) {
            .text_document_sync_options => |x| x.change == .incremental,
            .text_document_sync_kind => |x| x == .incremental,
        };
    }

    // ------------------------------------------------------------ jsonrpc.Handler：服务器说的

    pub fn notification(self: *Client, msg: *const jsonrpc.Message) void {
        const to = self.o.listener ?? return;
        if (msg.method != "textDocument/publishDiagnostics") return to.notification(msg);
        const p = msg.params(protocol.PublishDiagnosticsParams) catch return;
        to.diagnostics(&p);
    }

    pub fn request(self: *Client, req: *jsonrpc.Request) void {
        switch (req.method()) {
            "workspace/configuration" => {
                const p = req.params_or_fail(protocol.ConfigurationParams) ?? return;
                const out = mem.alloc(req.arena.allocator(), ?json.Value, p.items.len);
                for *x, item in out, p.items { x.* = self.setting(item.section ?? ""); }
                req.reply(out) catch {};
            },
            "client/registerCapability", "client/unregisterCapability", "window/workDoneProgress/create",
            "window/showMessageRequest" => req.reply(null as ?bool) catch {},
            // 情况变了，请再要一遍：应一声，再当通知告诉 listener
            "workspace/inlayHint/refresh", "workspace/semanticTokens/refresh", "workspace/diagnostic/refresh",
            "workspace/codeLens/refresh" => {
                req.reply(null as ?bool) catch {};
                if (self.o.listener) |to| to.notification(&req.msg);
            },
            else => {
                if (self.o.listener) |to| to.request(req);
                if (!req.replied) req.fail(jsonrpc.method_not_found, "method not found") catch {};
            },
        }
    }

    // settings 里的一项："a.b" 是 settings["a"]["b"]；没有是 null
    fn setting(self: *const Client, path: []const u8) ?json.Value {
        var at = self.o.settings ?? return null;
        if (path.len == 0) return at;
        for k in path.split(".") { at = at.get(k) ?? return null; }
        return at;
    }
};

fn listen(c: *Client) void { c.ep.run(c as jsonrpc.Handler) catch {}; }

// 告诉服务器这边会什么：UTF-8 的列（不用换算）、Markdown 的说明、带层级的大纲……
fn able() protocol.ClientCapabilities {
    const Kind = protocol.CodeActionKind;
    const marks: []const []const u8 = &.{ protocol.MarkupKind.markdown, protocol.MarkupKind.plain_text };
    return .{
        .general = .{ .position_encodings = &.{ "utf-8", "utf-16" } },
        .workspace = .{
            .configuration = true, .workspace_folders = true, .semantic_tokens = .{ .refresh_support = true },
            .inlay_hint = .{ .refresh_support = true }, .diagnostics = .{ .refresh_support = true },
            .apply_edit = true, .workspace_edit = .{ .document_changes = true }, .execute_command = .{}
        },
        .window = .{ .work_done_progress = true }, // 建索引这些要报进度：不说会收，它就不报
        .text_document = .{
            .synchronization = .{ .did_save = true },
            .completion = .{ .completion_item = .{
                .documentation_format = marks, .deprecated_support = true, .insert_replace_support = false
            }, .context_support = true },
            .hover = .{ .content_format = marks },
            .signature_help = .{ .signature_information = .{ .documentation_format = marks } },
            .definition = .{ .link_support = false },
            .references = .{}, .call_hierarchy = .{},
            .document_symbol = .{ .hierarchical_document_symbol_support = true },
            .rename = .{ .prepare_support = false },
            // 不说认得这种，服务器照老规矩只回命令，改哪几处一个字也没有（clangd 就是，2027-01-01 才发现）
            .code_action = .{
                .code_action_literal_support = .{ .code_action_kind = .{ .value_set = &.{
                    Kind.quick_fix, Kind.refactor, Kind.refactor_extract, Kind.refactor_inline, Kind.refactor_move,
                    Kind.refactor_rewrite,
                    Kind.source, Kind.source_organize_imports, Kind.source_fix_all
                } } },
                .is_preferred_support = true, .disabled_support = true, .data_support = true,
                .resolve_support = .{ .properties = &.{"edit"} } // 挑中了才算：几十条改法不用都先算一遍
            },
            .publish_diagnostics = .{ .related_information = true, .version_support = true }
        }
    };
}

// 子进程的一头管道当 Reader、Writer
const Pipe = struct {
    fs: io.Io,
    f: io.File,

    pub fn read(self: *Pipe, buf: []u8) !usize { return self.f.read(self.fs, buf); }
    pub fn write(self: *Pipe, data: []const u8) !void { return self.f.write_all(self.fs, data); }
};

import std.core.testing;

test "握手时说的本事：没说的服务器就不给（改法只回命令、不请你改几处），缺一样编辑器里就少一样" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const text = try json.to_text(arena.allocator(), able(), json_options);
    for want in .{
        "\"applyEdit\":true", "\"codeActionLiteralSupport\":{\"codeActionKind\":{\"valueSet\":[\"quickfix\",",
        "\"resolveSupport\":{\"properties\":[\"edit\"]}", "\"callHierarchy\":{}",
        "\"hierarchicalDocumentSymbolSupport\":true"
    } { try #expect(text.contains(want)); }
}
