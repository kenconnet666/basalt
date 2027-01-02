// 语言服务器的两头：自己起自己当服务器，另一头用 lsp.Client 问它；改字只发变了的一段、诊断送到、错误说得清，服务器没了不会一直等
// #not: wasm32, runner（没有子进程；模拟器里自己起不了自己）
// #output: confls 0.1, hover true, 3 kinds
// #output: 1 problem: line 1 missing '='
// #output: 0 problems
// #output: 汉=1
// #output: request_failed: textDocument/rename: a name can't have spaces
// #output: null
// #output: disconnected
// #output: stopped
import std.core.mem;
import std.core.collections.{List};
import std.diag;
import std.io;
import std.io.process;
import std.lsp;
import std.lsp.protocol;

const Conf = struct {
    pub fn diagnostics(self: *Conf, @arena a: mem.Allocator, doc: lsp.Snapshot) []const protocol.Diagnostic {
        _ = self;
        var out = List(protocol.Diagnostic).init(a);
        var at: usize = 0;
        for line in doc.bytes().split("\n") {
            if (line.len != 0 and !line.contains("=")) out.push(doc.problem(.error_, at, at + line.len, "missing '='"));
            at += line.len + 1;
        }
        return out.items;
    }

    pub fn hover(self: *Conf, doc: lsp.Snapshot, at: usize) ?[]const u8 {
        _ = self;
        if (doc.bytes()[at..].starts_with("quit")) process.exit_now(3); // 服务器崩了
        return if (doc.bytes()[at..].starts_with("none")) null else doc.bytes()[at..].before("\n");
    }

    pub fn rename(self: *Conf, doc: lsp.Snapshot, p: protocol.RenameParams) ![]const protocol.TextEdit {
        _ = self;
        _ = doc;
        if (p.new_name.contains(" ")) return diag.fail(error.bad_name, $"a name can't have spaces");
        return &.{};
    }

    pub fn semantic_tokens(self: *Conf) []const lsp.Token(enum { a, b, c }) { _ = self; return &.{}; }
};

// 诊断来了记下，叫醒等的人
const Heard = struct {
    fs: io.Io,
    came: io.Event = .{},
    many: usize = 0,
    line: u32 = 0,
    first: [32]u8 = undefined,
    len: usize = 0,

    pub fn diagnostics(self: *Heard, p: *const protocol.PublishDiagnosticsParams) void {
        self.many = p.diagnostics.len;
        if (self.many != 0) {
            const said = p.diagnostics[0].message.string;
            self.line = p.diagnostics[0].range.start.line;
            self.len = #min(said.len, self.first.len);
            mem.copy(self.first[0..self.len], said[0..self.len]);
        }
        self.came.set(self.fs);
    }

    fn wait(self: *Heard) !void {
        if (!try self.came.wait_timeout(self.fs, .from_secs(20))) return error.no_diagnostics;
        self.came.reset();
    }
};

pub fn main() !void {
    const fs = io.blocking();
    const a = mem.c_allocator();
    var args = try process.args(a);
    defer args.deinit(a);
    if (args.list.len > 1) {
        var conf = Conf{};
        process.exit(try lsp.serve_stdio(&conf, .{ .name = "confls", .version = "0.1" }));
    }

    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const exe = (try process.exe_path(al)).!;
    var heard = Heard{ .fs };
    const c = try lsp.Client.start(fs, a, .{ .argv = &.{ exe, "serve" }, .listener = &heard as lsp.Listener });
    const kinds = c.capabilities.semantic_tokens_provider.!.semantic_tokens_options.legend.token_types;
    io.println($"{c.about.!.name} {c.about.!.version.!}, hover {c.capabilities.hover_provider.!.boolean}, {kinds.len} kinds");
    const uri = "file:///a.conf";
    const doc = protocol.TextDocumentIdentifier{ .uri };
    try c.open(uri, "conf", "汉=1\nno\nnone=1\nquit=1\n");
    try heard.wait();
    io.println($"{heard.many} problem: line {heard.line} {heard.first[0..heard.len]}");
    try c.change(uri, "汉=1\nno=2\nnone=1\nquit=1\n");
    try heard.wait();
    io.println($"{heard.many} problems");
    const spot: Fn([]const u8) protocol.Position = |s| => {
        const d = c.doc(al, uri).!;
        return d.position_of(d.bytes().index_of(s).!);
    };
    const h = try c.ask(al, protocol.HoverRequest, .{ .text_document = doc, .position = spot("汉") });
    io.println($"{h.!.contents.markup_content.value}");
    if (c.ask(al, protocol.RenameRequest, .{ .text_document = doc, .position = spot("no"), .new_name = "a b" })) |_| {}
    else |e| {
        var buf: [128]u8 = undefined;
        io.println($"{#error_name(e)}: {diag.error_said(&buf)}");
    }
    const none = try c.ask(al, protocol.HoverRequest, .{ .text_document = doc, .position = spot("none") });
    io.println(if (none == null) "null" else "?");
    _ = c.ask(al, protocol.HoverRequest, .{ .text_document = doc, .position = spot("quit") }) catch |e|
        io.println(#error_name(e));
    c.stop();
    io.println("stopped");
}
