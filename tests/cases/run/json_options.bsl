// json 的选项（第十三批，LSP 要的）：camelCase 的键、枚举写成值、跳过 null 的字段、联合只写载荷、类型自己的 json_parse
// #output: {"textDocument":{"uri":"file:///a.bsl"},"position":{"line":3,"character":7},"kind":2}
// #output: uri file:///a.bsl line 3 character 7 kind function
// #output: kind by name: variable
// #output: {"label":"x"}
// #output: {"label":"x","detail":"u32"}
// #output: "plain" {"kind":"markdown","value":"**x**"} null
// #output: text plain
// #output: markup markdown **x**
// #output: none
// #output: {"_meta":7,"requestId":2}
// #output: meta 7 request 2
import std.core.io;
import std.core.json;
import std.core.mem;
import std.core.collections.{List};

const SymbolKind = enum(u8) {
    file = 1,
    function = 2,
    variable = 3,
};

const TextDocumentIdentifier = struct {
    uri: []const u8,
};

const Position = struct {
    line: u32,
    character: u32,
};

const Params = struct {
    text_document: TextDocumentIdentifier,
    position: Position,
    kind: SymbolKind,
};

const Item = struct {
    label: []const u8,
    detail: ?[]const u8 = null,
};

// 开头的 _ 照原样（MCP 的 _meta），中间的照 camel
const Cancel = struct {
    _meta: ?u32 = null,
    request_id: u32,
};

const MarkupContent = struct {
    kind: []const u8,
    value: []const u8,
};

// 字符串或者 MarkupContent（LSP 的 string | MarkupContent）：写只写载荷，读按顺序试
const Contents = union(enum) {
    text: []const u8,
    markup: MarkupContent,
    none,

    pub fn json_parse(p: *json.Parser) json.Error!Contents {
        if (p.peek() == 'n') {
            _ = try p.read(?u8);
            return Contents.none;
        }
        const m = p.mark();
        if (p.read([]const u8)) |s| return Contents{ .text = s } else |_| p.reset(m);
        return Contents{ .markup = try p.read(MarkupContent) };
    }
};

const opts = json.Options{ .case = .camel, .enums = .numbers, .omit_null = true };

pub fn main() void {
    run() catch |e| io.print($"error {#error_name(e)}\n");
}

fn run() !void {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var out: List(u8) = .{};
    defer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a = a };

    const p = Params{ .text_document = .{ .uri = "file:///a.bsl" }, .position = .{ .line = 3, .character = 7 }, .kind = .function };
    try json.write_with(w.writer(), p, opts);
    io.print($"{out.items}\n");
    const back = try json.parse(Params, a, out.items, opts);
    io.print($"uri {back.text_document.uri} line {back.position.line} character {back.position.character} kind {#tag_name(back.kind)}\n");
    const by_name = try json.parse(Params, a, "{\"textDocument\":{\"uri\":\"u\"},\"position\":{\"line\":0,\"character\":0},\"kind\":\"variable\"}", opts);
    io.print($"kind by name: {#tag_name(by_name.kind)}\n");

    out.clear();
    try json.write_with(w.writer(), Item{ .label = "x" }, opts);
    io.print($"{out.items}\n");
    out.clear();
    try json.write_with(w.writer(), Item{ .label = "x", .detail = "u32" }, opts);
    io.print($"{out.items}\n");

    out.clear();
    try json.write(w.writer(), Contents{ .text = "plain" });
    try w.writer().write(" ");
    try json.write(w.writer(), Contents{ .markup = .{ .kind = "markdown", .value = "**x**" } });
    try w.writer().write(" ");
    try json.write(w.writer(), Contents.none);
    io.print($"{out.items}\n");
    for ([_][]const u8{ "\"plain\"", "{\"kind\":\"markdown\",\"value\":\"**x**\"}", "null" }) |text| {
        switch (try json.parse(Contents, a, text, .{})) {
            .text => |s| io.print($"text {s}\n"),
            .markup => |m| io.print($"markup {m.kind} {m.value}\n"),
            .none => io.print("none\n"),
        }
    }

    out.clear();
    try json.write_with(w.writer(), Cancel{ ._meta = 7, .request_id = 2 }, opts);
    io.print($"{out.items}\n");
    const c = try json.parse(Cancel, a, out.items, opts);
    io.print($"meta {c._meta.?} request {c.request_id}\n");
}
