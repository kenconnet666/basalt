//*
写一门小语言的语言服务，只写它会什么：一个结构体，会的各是一个方法，名字照协议（textDocument/hover 是 hover、documentSymbol 是
document_symbol）。报能力、读参数、取文档、算行列、回复都不用管（2027-01-01 自己定的，和 std.mcp 的工具一个路子）。

    const Conf = struct {
        /// 打开、改了以后查一遍，编辑器里画波浪线
        pub fn diagnostics(self: *Conf, @arena a: mem.Allocator, doc: lsp.Snapshot) []const lsp.protocol.Diagnostic { … }

        /// 鼠标停在上面：给 Markdown；没什么可说的给 null
        pub fn hover(self: *Conf, @arena a: mem.Allocator, doc: lsp.Snapshot, at: usize) ?[]const u8 { … }

        pub fn completion(self: *Conf, doc: lsp.Snapshot, at: usize) []const lsp.protocol.CompletionItem { … }
        pub const completion_triggers = ".$"; // 敲了这些字就弹补全
    };

    pub fn main() !u8 {
        var conf = Conf{};
        return lsp.serve_stdio(&conf, .{ .name = "conf", .version = "0.1" });
    }

- 参数（self 以后，先后随便）：lsp.Snapshot 是问的那个文档（拷好的一份）；usize 是光标在第几个字节；mem.Allocator 是这次请求的 arena（回完一起放）；
  io.Io 是跑在上面的；*lsp.Server 用来发别的通知、反过来问编辑器；协议里那个请求的参数照原样的要哪个写哪个（改名的新名字在 protocol.RenameParams 里）。
- 返回协议里的结果，或者更省事的：hover 给文字；completion 给一串名字；definition 这几样给一个或一串 Location（doc.location(b, e)）；
  rename 给这个文档里的改动（doc.edit(b, e, 新的)）；formatting 给排好的全文；semantic_tokens 给 []const lsp.Token(你的枚举)，
  枚举的成员照协议里的名字（keyword、string、enum_member……），图例由它生成。
- 返回的错误变成请求失败：编辑器弹出来的是 diag.fail 写的那句话，没写的是错误的名字（改名时新名字不行，就这么说）。
- 一次只跑一个（编辑器会几个一起问，结构体里的东西不用自己加锁）；自己管得好并发的写 pub const parallel = true。
- 还可以写：capabilities(self, *protocol.ServerCapabilities) 改报出去的能力；request(self, *lsp.Server, *jsonrpc.Request)、
  notification(self, *lsp.Server, *const jsonrpc.Message) 收上面没有的。
- 测试用 lsp.TestClient：不开进程，像编辑器那样打开、改、问。
*//

import std.core.collections.{List};
import std.core.mem;
import std.core.types;
import std.diag;
import std.io;
import std.jsonrpc;
import .documents.{Snapshot};
import .protocol;
import .server.{Handler, Server};

/// 一段要上色的字：从第几个字节到第几个字节，是什么。跨行的会自己拆开；先后随便
pub const Token(Kind: type) = struct { begin: usize, end: usize, kind: Kind };

/// 标准输入输出上的语言服务；返回进程的退出码
pub fn serve_stdio(app: *$T, info: protocol.ServerInfo) !u8 {
    var srv = Server.init(io.blocking(), mem.c_allocator(), io.stdin(), io.stdout());
    defer srv.deinit();
    srv.info = info;
    var box = Service(T){ .of = app };
    return srv.run(&box as Handler);
}

// 方法名、请求、报在哪一项能力上
const ways = .{
    .{ "hover", protocol.HoverRequest, "hover_provider" },
    .{ "completion", protocol.CompletionRequest, "" },
    .{ "signature_help", protocol.SignatureHelpRequest, "" },
    .{ "declaration", protocol.DeclarationRequest, "declaration_provider" },
    .{ "definition", protocol.DefinitionRequest, "definition_provider" },
    .{ "type_definition", protocol.TypeDefinitionRequest, "type_definition_provider" },
    .{ "implementation", protocol.ImplementationRequest, "implementation_provider" },
    .{ "references", protocol.ReferencesRequest, "references_provider" },
    .{ "document_highlight", protocol.DocumentHighlightRequest, "document_highlight_provider" },
    .{ "document_symbol", protocol.DocumentSymbolRequest, "document_symbol_provider" },
    .{ "workspace_symbol", protocol.WorkspaceSymbolRequest, "workspace_symbol_provider" },
    .{ "code_action", protocol.CodeActionRequest, "code_action_provider" },
    .{ "code_lens", protocol.CodeLensRequest, "" },
    .{ "document_link", protocol.DocumentLinkRequest, "" },
    .{ "document_color", protocol.DocumentColorRequest, "color_provider" },
    .{ "color_presentation", protocol.ColorPresentationRequest, "color_provider" },
    .{ "formatting", protocol.DocumentFormattingRequest, "document_formatting_provider" },
    .{ "range_formatting", protocol.DocumentRangeFormattingRequest, "document_range_formatting_provider" },
    .{ "rename", protocol.RenameRequest, "" },
    .{ "prepare_rename", protocol.PrepareRenameRequest, "" },
    .{ "folding_range", protocol.FoldingRangeRequest, "folding_range_provider" },
    .{ "selection_range", protocol.SelectionRangeRequest, "selection_range_provider" },
    .{ "linked_editing_range", protocol.LinkedEditingRangeRequest, "linked_editing_range_provider" },
    .{ "inlay_hint", protocol.InlayHintRequest, "inlay_hint_provider" },
    .{ "semantic_tokens", protocol.SemanticTokensRequest, "" }
};

/// 把 T 的方法接成 Handler：自己管传输时用（srv.run(&box as lsp.Handler)）
pub const Service(T: type) = struct {
    of: *T,
    turn: io.Mutex = .{},

    pub fn capabilities(self: *Self, p: *const protocol.InitializeParams) protocol.ServerCapabilities {
        _ = p;
        comptime any_way(T);
        var caps = protocol.ServerCapabilities{};
        for w in comptime ways {
            if (comptime w.2.len != 0 and #has_method(T, w.0)) #field(caps, w.2) = .{ .boolean = true };
        }
        if (comptime #has_method(T, "completion"))
            caps.completion_provider = .{ .trigger_characters = letters(T, "completion_triggers") };
        if (comptime #has_method(T, "signature_help"))
            caps.signature_help_provider = .{ .trigger_characters = letters(T, "signature_triggers") };
        if (comptime #has_method(T, "code_lens")) caps.code_lens_provider = .{};
        if (comptime #has_method(T, "document_link")) caps.document_link_provider = .{};
        if (comptime #has_method(T, "rename"))
            caps.rename_provider = .{ .rename_options = .{ .prepare_provider = #has_method(T, "prepare_rename") } };
        if (comptime #has_method(T, "semantic_tokens")) caps.semantic_tokens_provider = .{ .semantic_tokens_options = .{
            .legend = .{
                .token_types = comptime legend(KindOf(#return_type(#TypeOf(T.semantic_tokens)))),
                .token_modifiers = &.{}
            },
            .full = .{ .boolean = true }
        } };
        if (comptime #has_method(T, "capabilities")) self.of.capabilities(&caps);
        return caps;
    }

    pub fn request(self: *Self, srv: *Server, req: *jsonrpc.Request) void {
        for w in comptime ways {
            if (comptime !#has_method(T, w.0)) continue;
            if (req.method() == w.1.method) return self.answer(w.1, #field(T, w.0), w.0, srv, req);
        }
        if (comptime #has_method(T, "request")) return self.of.request(srv, req);
        req.fail(jsonrpc.method_not_found, "method not found") catch {};
    }

    pub fn notification(self: *Self, srv: *Server, msg: *const jsonrpc.Message) void {
        if (comptime #has_method(T, "notification")) self.of.notification(srv, msg);
        if (comptime !#has_method(T, "diagnostics")) return;
        const closed = msg.method == "textDocument/didClose";
        if (!closed and msg.method != "textDocument/didOpen" and msg.method != "textDocument/didChange") return;
        const p = msg.params(Where) catch return;
        const uri = (p.text_document ?? return).uri;
        const doc = if (closed) null else srv.docs.get(msg.a, uri); // 关了的把留着的波浪线去掉
        const found: []const protocol.Diagnostic = if (doc) |d| self.check(srv, d, msg.a) else &.{};
        srv.publish_diagnostics(.{
            .uri, .version = if (doc) |d| d.version else null, .diagnostics = found
        }) catch {};
    }

    fn check(self: *Self, srv: *Server, doc: Snapshot, @arena a: mem.Allocator) []const protocol.Diagnostic {
        const F = #TypeOf(T.diagnostics);
        var args: types.ArgsOf(F) = undefined;
        for p, i in #params(F), #fields(#TypeOf(args)) {
            #field(args, i.name) = if (comptime p.type == Snapshot) doc else self.given(p.type, srv, a);
        }
        var turn = self.hold(srv);
        defer { if (turn) |*g| g.deinit(); }
        if (comptime #type_kind(#return_type(F)) == .error_union) {
            return #call(T.diagnostics, args) catch |e| {
                var buf: [512]u8 = undefined;
                srv.log(.error_, reason(a, e, &buf)) catch {};
                return &.{};
            };
        }
        return #call(T.diagnostics, args);
    }

    fn answer(self: *Self, R: type, f: $F, comptime name: []const u8, srv: *Server, req: *jsonrpc.Request) void {
        const p = req.params_or_fail(R.Params) ?? return;
        const a = req.arena.allocator();
        const doc = if (comptime !#has_field(R.Params, "text_document")) Snapshot{}
            else srv.docs.get(a, p.text_document.uri) ?? return empty(req); // 没开着的：没什么可说
        var args: types.ArgsOf(F) = undefined;
        for q, i in #params(F), #fields(#TypeOf(args)) {
            #field(args, i.name) = if (comptime q.type == Snapshot) doc
                else if (comptime q.type == R.Params) p
                else if (comptime q.type == usize and #has_field(R.Params, "position")) doc.offset_of(p.position)
                else self.given(q.type, srv, a);
        }
        var turn = self.hold(srv);
        defer { if (turn) |*g| g.deinit(); }
        if (comptime #type_kind(#return_type(F)) == .error_union) {
            const out = #call(f, args) catch |e| {
                var buf: [512]u8 = undefined;
                return req.fail(protocol.LspErrorCodes.request_failed, reason(a, e, &buf)) catch {};
            };
            self.give(R, name, out, doc, req);
        } else self.give(R, name, #call(f, args), doc, req);
    }

    fn give(self: *Self, R: type, comptime name: []const u8, v: $V, doc: Snapshot, req: *jsonrpc.Request) void {
        const a = req.arena.allocator();
        if (comptime #type_kind(V) == .optional) {
            if (v) |x| self.give(R, name, x, doc, req) else empty(req);
        } else if (comptime is_text(V) and name == "hover") {
            req.reply(protocol.Hover{ .contents = .{
                .markup_content = .{ .kind = protocol.MarkupKind.markdown, .value = v }
            } }) catch {};
        } else if (comptime is_text(V) and name == "formatting") {
            req.reply(reformed(a, doc, v)) catch {};
        } else if (comptime #type_kind(V) == .slice and is_text(#elem(V)) and name == "completion") {
            const out = mem.alloc(a, protocol.CompletionItem, v.len);
            for *x, s in out, v { x.* = .{ .label = s }; }
            req.reply(out) catch {};
        } else if (comptime name == "rename" and #type_kind(V) == .slice and #elem(V) == protocol.TextEdit) {
            req.reply(doc.edits(a, v)) catch {};
        } else if (comptime name == "semantic_tokens" and #type_kind(V) == .slice) {
            req.reply(protocol.SemanticTokens{ .data = packed_tokens(a, doc, v) }) catch {};
        } else {
            if (comptime !fits(V, R.Result))
                #compile_error($"lsp: '{name}' gives {#type_name(V)}; the protocol's answer to {R.method} is {#type_name(R.Result)}");
            req.reply(v) catch {};
        }
    }

    // 参数照类型给
    fn given(self: *Self, P: type, srv: *Server, @arena a: mem.Allocator) P {
        return if (comptime P == *T or P == *const T) self.of
            else if (comptime P == mem.Allocator) a
            else if (comptime P == io.Io) srv.ep.fs
            else if (comptime P == *Server) srv
            else #compile_error($"lsp: a handler can't take {#type_name(P)} here: the document (lsp.Snapshot), the cursor (usize, when the request has a position), the request's own params, mem.Allocator, io.Io and *lsp.Server are what there is");
    }

    fn hold(self: *Self, srv: *Server) ?io.Mutex.Guard {
        return if (comptime #has_decl(T, "parallel")) null else self.turn.lock(srv.ep.fs);
    }
};

const Where = struct { text_document: ?protocol.TextDocumentIdentifier = null };

fn empty(req: *jsonrpc.Request) void { req.reply(null as ?bool) catch {}; }

fn is_text(V: type) bool { return #type_kind(V) == .slice and #elem(V) == u8; }

// 一样也没写、名字写错的，编的时候就说：不然编辑器里只是没反应
fn any_way(T: type) void {
    comptime var n: usize = if (#has_method(T, "diagnostics")) 1 else 0;
    for w in comptime ways { if (#has_method(T, w.0)) n += 1; }
    if (n == 0)
        #compile_error($"lsp: {#type_name(T)} handles nothing: write the requests it answers as pub methods, 'diagnostics', 'hover', 'completion', …");
    for d in #decls(T) {
        if (comptime d.kind != .function or !d.is_pub or is_way(d.name)) continue;
        for p in #params(#field(T, d.name)) {
            if (comptime p.type == Snapshot)
                #compile_error($"lsp: no request is called '{d.name}', so nothing calls it: name it like the protocol does ('textDocument/documentSymbol' is 'document_symbol'), or drop the 'pub' when it's for your own use");
        }
    }
}

fn is_way(comptime name: []const u8) bool {
    for w in comptime ways { if (w.0 == name) return true; }
    return name == "diagnostics" or name == "capabilities" or name == "request" or name == "notification";
}

// V 放得进 R：一样的、去掉可空的、联合里有一个变体放得下
fn fits(V: type, R: type) bool {
    if (V == R) return true;
    return switch (#type_kind(R)) {
        .optional => fits(V, #elem(R)),
        .union_ => {
            for v in #fields(R) { if (fits(V, v.type)) return true; }
            return false;
        },
        .slice => #type_kind(V) == .slice and #elem(V) == #elem(R),
        else => false
    };
}

// pub const completion_triggers = ".$"：一个字一项
fn letters(T: type, comptime name: []const u8) ?[]const []const u8 {
    if (comptime !#has_decl(T, name)) return null;
    return comptime split(#field(T, name));
}

fn split(comptime s: []const u8) []const []const u8 {
    comptime var out: [s.len][]const u8 = undefined;
    for i in comptime [0 as usize .. s.len) { out[i] = s[i .. i + 1]; }
    const all = out;
    return all[0..];
}

fn reason(@arena a: mem.Allocator, e: anyerror, buf: []u8) []const u8 {
    const said = diag.error_said(buf);
    if (said.len != 0) return said;
    const out = mem.dupe(a, u8, #error_name(e));
    for *c in out { if (c.* == '_') c.* = ' '; }
    return out;
}

// 排好的全文 → 只换不一样的那一段，光标、折叠不乱跳；一样的是空的
fn reformed(@arena a: mem.Allocator, doc: Snapshot, new: []const u8) []const protocol.TextEdit {
    const old = doc.bytes();
    if (old == new) return &.{};
    const most = #min(old.len, new.len);
    var b: usize = 0;
    while (b < most and old[b] == new[b]) b += 1;
    while (b > 0 and !starts_char(old, b)) b -= 1;
    while (b > 0 and !starts_char(new, b)) b -= 1;
    var n: usize = 0;
    while (n < most - b and old[old.len - 1 - n] == new[new.len - 1 - n]) n += 1;
    while (n > 0 and !starts_char(old, old.len - n)) n -= 1;
    const out = mem.alloc(a, protocol.TextEdit, 1);
    out[0] = doc.edit(b, old.len - n, new[b .. new.len - n]);
    return out;
}

fn starts_char(s: []const u8, i: usize) bool { return i >= s.len or s[i] & 0xc0 != 0x80; }

// ---------------------------------------------------------------- 上色

// semantic_tokens 给的 []const lsp.Token(Kind) 里的 Kind
fn KindOf(R: type) type {
    return switch (#type_kind(R)) {
        .optional, .error_union => KindOf(#elem(R)),
        .slice => #TypeOf((#zero(#elem(R))).kind),
        else => #compile_error("lsp: semantic_tokens gives '[]const lsp.Token(Kind)', Kind an enum of yours ('keyword', 'string', 'enum_member', …)")
    };
}

// 枚举的成员名 → 协议里的名字（enum_member → enumMember）
fn legend(Kind: type) []const []const u8 {
    comptime var out: [#fields(Kind).len][]const u8 = undefined;
    for f, i in #fields(Kind), [0..) {
        comptime var s: []const u8 = "";
        comptime var up = false;
        for k in comptime [0 as usize .. f.name.len) {
            const c = f.name[k];
            if (c != '_') s = s ++ &[_]u8{if (up) c - 32 else c};
            up = c == '_';
        }
        out[i] = s;
    }
    const all = out;
    return all[0..];
}

// 协议的写法：一个五个数（和上一个差几行、差几列、多长、第几种、修饰），照位置排好
fn packed_tokens(@arena a: mem.Allocator, doc: Snapshot, tokens: []const $K) []const u32 {
    const sorted = mem.dupe(a, K, tokens);
    sorted.sort_stable(a, |x, y| => x.begin < y.begin);
    var out = List(u32).init(a);
    var last = protocol.Position{ .line = 0, .character = 0 };
    const all = doc.bytes();
    for t in sorted {
        var b = #min(t.begin, all.len);
        const end = #min(t.end, all.len);
        while (b < end) { // 一行一段
            const stop = if (all[b..end].index_of("\n")) |n| b + n else end;
            const size = doc.encoding.count(all[b..stop].trim_end("\r"));
            if (size != 0) {
                const at = doc.position_of(b);
                out.append_slice(&.{
                    at.line - last.line, if (at.line == last.line) at.character - last.character else at.character,
                    size, t.kind as u32, 0
                });
                last = at;
            }
            b = stop + 1;
        }
    }
    return out.items;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import .test_client.{TestClient};

test const Kind = enum { variable, enum_member };

// 测试用的小语言：一行一个 name = value，值里用 $name 引用前面的
test const Notes = struct {
    asked: u32 = 0,

    pub const completion_triggers = "$.";

    pub fn diagnostics(self: *Notes, @arena a: mem.Allocator, doc: Snapshot) []const protocol.Diagnostic {
        _ = self;
        var out = List(protocol.Diagnostic).init(a);
        var at: usize = 0;
        for line in doc.bytes().split("\n") {
            if (line.len != 0 and !line.contains("=")) out.push(doc.problem(.error_, at, at + line.len, "missing '='"));
            at += line.len + 1;
        }
        return out.items;
    }

    pub fn hover(self: *Notes, doc: Snapshot, at: usize) ?[]const u8 {
        self.asked += 1;
        return if (doc.bytes()[at] == '#') null else doc.bytes()[at..].before("\n");
    }

    pub fn completion(self: *Notes, @arena a: mem.Allocator, doc: Snapshot) []const []const u8 {
        _ = self;
        var out = List([]const u8).init(a);
        for line in doc.bytes().split("\n") { if (line.split_once("=")) |kv| out.push(kv.head.trim()); }
        return out.items;
    }

    pub fn definition(self: *const Notes, doc: Snapshot, at: usize) ?protocol.Location {
        _ = self;
        const i = doc.bytes().index_of(doc.bytes()[at..].before("\n")) ?? return null;
        return doc.location(i, i + 1);
    }

    pub fn rename(
        self: *Notes, @arena a: mem.Allocator, doc: Snapshot, at: usize, p: protocol.RenameParams
    ) ![]const protocol.TextEdit {
        _ = self;
        if (p.new_name.contains(" ")) return diag.fail(error.bad_name, $"a name can't have spaces: '{p.new_name}'");
        if (p.new_name.len == 0) return error.empty_name;
        const out = mem.alloc(a, protocol.TextEdit, 1);
        out[0] = doc.edit(at, at + 1, p.new_name);
        return out;
    }

    pub fn formatting(self: *Notes, @arena a: mem.Allocator, doc: Snapshot) []const u8 {
        _ = self;
        return doc.bytes().replace(a, "=", " = ");
    }

    pub fn semantic_tokens(self: *Notes, doc: Snapshot) []const Token(Kind) {
        _ = self;
        _ = doc;
        return &.{
            .{ .begin = 6, .end = 12, .kind = .enum_member }, .{ .begin = 0, .end = 3, .kind = .variable }
        };
    }
};

test "只写会什么：能力、诊断、悬停、补全、跳转、改名、排版、上色都从方法来；错误说得清" {
    var notes = Notes{};
    var t = TestClient(Notes).init(testing.allocator(), &notes);
    defer t.deinit();
    const uri = "file:///a.notes";
    const bad = try t.open(uri, "汉=1\nno\nb=2");
    try #expect(bad.len == 1 and bad[0].message.string == "missing '='" and bad[0].range.start.line == 1);
    try #expect(bad[0].range.end.character == 2);
    const caps = t.capabilities;
    try #expect(caps.hover_provider.!.boolean and caps.references_provider == null);
    try #expect(caps.completion_provider.!.trigger_characters.!.len == 2
        and caps.completion_provider.!.trigger_characters.![1] == ".");
    const kinds = caps.semantic_tokens_provider.!.semantic_tokens_options.legend.token_types;
    try #expect(kinds.len == 2 and kinds[1] == "enumMember");

    const doc = protocol.TextDocumentIdentifier{ .uri };
    const h = try t.ask(protocol.HoverRequest, .{ .text_document = doc, .position = t.at(uri, "=1") });
    try #expect(h.!.contents.markup_content.value == "=1" and notes.asked == 1);
    const names = try t.ask(protocol.CompletionRequest, .{ .text_document = doc, .position = t.at(uri, "b") });
    try #expect(names.!.completion_item_array.len == 2 and names.!.completion_item_array[0].label == "汉");
    const to = try t.ask(protocol.DefinitionRequest, .{ .text_document = doc, .position = t.at(uri, "b") });
    try #expect(to.!.definition.location.range.start.line == 2);

    const b = t.at(uri, "b");
    const e = try t.ask(protocol.RenameRequest, .{ .text_document = doc, .position = b, .new_name = "c" });
    try #expect(e.!.changes.!.get(uri).![0].new_text == "c");
    try #expect_error(error.request_failed, t.ask(
        protocol.RenameRequest, .{ .text_document = doc, .position = b, .new_name = "c d" }
    ));
    var buf: [128]u8 = undefined;
    try #expect(diag.error_said(&buf) == "textDocument/rename: a name can't have spaces: 'c d'");

    // 排版只换不一样的那一段；上色照位置排好，跨行的拆开：汉=1\nn|o\nb=2
    const moved = try t.ask(protocol.DocumentFormattingRequest, .{
        .text_document = doc,
        .options = .{ .tab_size = 4, .insert_spaces = true }
    });
    try #expect(moved.!.len == 1 and moved.![0].range.start.character == 1 and moved.![0].range.end.line == 2);
    const colors = try t.ask(protocol.SemanticTokensRequest, .{ .text_document = doc });
    try #expect(colors.!.data.eql(&.{ 0, 0, 1, 0, 0, 1, 0, 2, 1, 0, 1, 0, 3, 1, 0 }));

    try #expect((try t.change(uri, "a=1")).len == 0);
    try #expect((try t.close(uri)).len == 0);
    try #expect((try t.ask(protocol.HoverRequest, .{
        .text_document = doc,
        .position = .{ .line = 0, .character = 0 }
    })) == null);
}
