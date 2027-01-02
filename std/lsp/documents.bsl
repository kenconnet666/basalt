//*
文档表：客户端打开着的文档（didOpen / didChange / didClose 维护），增量同步；位置（行、列）和字节偏移按协商的编码互换。

    var docs = lsp.Documents.init(fs, a);
    // 用完后调用 docs.deinit()，提前返回也要释放。
    try docs.open(p.text_document);                  // didOpen
    docs.change(p);                                  // didChange：按顺序套上每一处改动
    if (docs.get(arena, uri)) |d| {              // 请求里：拷一份到这个请求的 arena
        const at = d.text.offset_of(pos, docs.encoding);
    }

- 列的单位是协商的位置编码（LSP 3.17 的 positionEncoding）：UTF-16 的码元（默认，规格要求必须支持）、UTF-8 的字节、UTF-32 的码点；
  列超过行尾的落在行尾（不含换行），行超过末尾的落在文档末尾（规格这样要求）。
- 通知在读的循环里按顺序改表，请求在别的任务里并发读：表有锁，get 拷一份给请求（从请求的 arena 分配，用完不用放），
  改动不会改到正在用的那份（自己定的：比引用计数、不可变的绳子简单，文档一般几十 KB，拷一份很快）。
*//

import std.io;
import std.core.mem;
import std.core.text;
import std.core.collections.{List, HashMap, RawList};
import .protocol;

// 位置的列按什么数（LSP 的 PositionEncodingKind）
pub const Encoding = enum {
    utf8,
    utf16,
    utf32,

    // 协议里的名字（"utf-8" 这样）
    pub fn name(self: Encoding) []const u8 {
        return switch (self) {
            .utf8 => protocol.PositionEncodingKind.utf8,
            .utf16 => protocol.PositionEncodingKind.utf16,
            .utf32 => protocol.PositionEncodingKind.utf32,
        };
    }

    // 协议里的名字 → 编码；不认识的是 null
    pub fn from_name(s: []const u8) ?Encoding {
        if (s == protocol.PositionEncodingKind.utf8) return .utf8;
        if (s == protocol.PositionEncodingKind.utf16) return .utf16;
        if (s == protocol.PositionEncodingKind.utf32) return .utf32;
        return null;
    }

    // 一段 UTF-8 文字是几个位置单位（列按协商的编码数）
    pub fn count(self: Encoding, s: []const u8) u32 {
        if (self == .utf8) return s.len as u32;
        var n: u32 = 0;
        var it = text.chars(s);
        while (it.next()) |cp| n += self.units(cp, 0);
        return n;
    }

    // 一个码点占几个单位
    fn units(self: Encoding, cp: u32, bytes: usize) u32 {
        return switch (self) {
            .utf8 => bytes as u32,
            .utf16 => if (cp >= 0x10000) 2 else 1,
            .utf32 => 1,
        };
    }
};

// 一份文字和它每行开头的字节偏移：位置和偏移互换
pub const Text = struct {
    bytes: []const u8,
    lines: []const u32, // 每行开头的字节偏移，第一个是 0（text.line_starts）

    // 行表从 a 分配；bytes 不拷
    pub fn init(a: mem.Allocator, bytes: []const u8) Text {
        return .{ .bytes, .lines = text.line_starts(a, bytes) };
    }

    // 位置 → 字节偏移
    pub fn offset_of(self: Text, pos: protocol.Position, enc: Encoding) usize {
        const line = pos.line as usize;
        if (line >= self.lines.len) return self.bytes.len;
        const start = self.lines[line] as usize;
        var end = if (line + 1 < self.lines.len) self.lines[line + 1] as usize else self.bytes.len;
        if (end > start and self.bytes[end - 1] == '\n') end -= 1; // 行尾不含换行（\n、\r\n）
        if (end > start and self.bytes[end - 1] == '\r') end -= 1;
        var i = start;
        var col: u32 = 0;
        while (i < end) {
            const d = text.decode(self.bytes[i..end]);
            const w = enc.units(d.cp, d.len);
            if (col + w > pos.character) break;
            col += w;
            i += d.len;
        }
        return i;
    }

    // 字节偏移 → 位置（超过末尾的当末尾）
    pub fn position_of(self: Text, offset: usize, enc: Encoding) protocol.Position {
        const off = #min(offset, self.bytes.len);
        const lo = (text.LineIndex{ .text = self.bytes, .starts = self.lines }).line_of(off as u32) - 1; // 从 0 数
        var i = self.lines[lo] as usize;
        var col: u32 = 0;
        while (i < off) {
            const d = text.decode(self.bytes[i..off]);
            col += enc.units(d.cp, d.len);
            i += d.len;
        }
        return .{ .line = lo as u32, .character = col };
    }

    // 一段范围 → 字节的 [begin, end)
    pub fn span_of(self: Text, r: protocol.Range, enc: Encoding) [2]usize {
        const b = self.offset_of(r.start, enc);
        return .{ b, #max(b, self.offset_of(r.end, enc)) };
    }
};

// 给请求的一份拷贝（从 get 的分配器分配）。行列照这份文档协商好的编码算
pub const Snapshot = struct {
    uri: []const u8 = "",
    language_id: []const u8 = "",
    version: i32 = 0,
    text: Text = .{ .bytes = "", .lines = &.{0} },
    encoding: Encoding = .utf16,

    pub fn bytes(self: *const Snapshot) []const u8 { return self.text.bytes; }

    // 位置 → 第几个字节
    pub fn offset_of(self: *const Snapshot, pos: protocol.Position) usize {
        return self.text.offset_of(pos, self.encoding);
    }

    pub fn position_of(self: *const Snapshot, offset: usize) protocol.Position {
        return self.text.position_of(offset, self.encoding);
    }

    // [begin, end) 这一段字节在哪
    pub fn range(self: *const Snapshot, begin: usize, end: usize) protocol.Range {
        return .{ .start = self.position_of(begin), .end = self.position_of(end) };
    }

    pub fn location(self: *const Snapshot, begin: usize, end: usize) protocol.Location {
        return .{ .uri = self.uri, .range = self.range(begin, end) };
    }

    // 一条诊断：[begin, end) 底下画波浪线
    pub fn problem(
        self: *const Snapshot, severity: protocol.DiagnosticSeverity, begin: usize, end: usize, message: []const u8
    ) protocol.Diagnostic {
        return .{ .range = self.range(begin, end), .severity, .message = .{ .string = message } };
    }

    // 一处改动：[begin, end) 换成 with
    pub fn edit(self: *const Snapshot, begin: usize, end: usize, with: []const u8) protocol.TextEdit {
        return .{ .range = self.range(begin, end), .new_text = with };
    }

    // 全文换成 new 要改的那一段：两头一样的不算，光标、折叠不乱跳；一样的是 null
    pub fn edit_to(self: *const Snapshot, new: []const u8) ?protocol.TextEdit {
        const old = self.bytes();
        if (old == new) return null;
        const most = #min(old.len, new.len);
        var b: usize = 0;
        while (b < most and old[b] == new[b]) b += 1;
        while (b > 0 and (inside_char(old, b) or inside_char(new, b))) b -= 1;
        var n: usize = 0;
        while (n < most - b and old[old.len - 1 - n] == new[new.len - 1 - n]) n += 1;
        while (n > 0 and inside_char(old, old.len - n)) n -= 1;
        return self.edit(b, old.len - n, new[b .. new.len - n]);
    }

    // 这个文档里的几处改动，当改名、快速修复的结果
    pub fn edits(
        self: *const Snapshot, @arena a: mem.Allocator, all: []const protocol.TextEdit
    ) protocol.WorkspaceEdit {
        var out = protocol.WorkspaceEdit{ .changes = .{} };
        out.changes.!.put(a, self.uri, all);
        return out;
    }
};

// 第 i 个字节在一个字中间
fn inside_char(s: []const u8, i: usize) bool { return i < s.len and s[i] & 0xc0 == 0x80; }

// 表里的一个文档（自己的内存）
const Doc = struct {
    uri: []u8,
    language_id: []u8,
    version: i32,
    bytes: RawList(u8) = .{},
    lines: []u32 = &.{},

    fn deinit(self: *Doc, a: mem.Allocator) void {
        mem.free(a, self.uri);
        mem.free(a, self.language_id);
        self.bytes.deinit(a);
        mem.free(a, self.lines);
    }

    fn view(self: *const Doc) Text {
        return .{ .bytes = self.bytes.items, .lines = self.lines };
    }

    // 重算每行的开头
    fn reindex(self: *Doc, a: mem.Allocator) void {
        const fresh = text.line_starts(a, self.bytes.items);
        mem.free(a, self.lines);
        self.lines = fresh;
    }

    fn apply(self: *Doc, a: mem.Allocator, c: protocol.TextDocumentContentChangeEvent, enc: Encoding) void {
        switch (c) {
            .text_document_content_change_partial => |p| {
                const s = self.view().span_of(p.range, enc);
                self.bytes.replace_range(a, s[0], s[1] - s[0], p.text);
            },
            .text_document_content_change_whole_document => |w| {
                self.bytes.clear();
                self.bytes.append_slice(a, w.text);
            },
        }
        self.reindex(a);
    }
};

pub const Documents = struct {
    fs: io.Io,
    a: mem.Allocator,
    encoding: Encoding = .utf16, // initialize 协商以后由服务器设
    lock: io.Mutex = .{},
    map: HashMap([]const u8, Doc) = .{}, // 键是 Doc.uri

    pub fn init(fs: io.Io, a: mem.Allocator) Documents {
        return .{ .fs, .a };
    }

    @arena // 只放内存
    pub fn deinit(self: *Documents) void {
        var it = self.map.iter();
        while (it.next()) |e| e.value.deinit(self.a);
        self.map.deinit(self.a);
    }

    // didOpen：已经开着的换成新的（规格说不会发生，照新的来）
    pub fn open(self: *Documents, item: protocol.TextDocumentItem) !void {
        var d = Doc{ .uri = mem.dupe(self.a, u8, item.uri), .language_id = &.{}, .version = item.version };
        d.language_id = mem.dupe(self.a, u8, item.language_id);
        d.bytes.append_slice(self.a, item.text);
        d.reindex(self.a);
        var g = self.lock.lock(self.fs);
        if (self.map.remove(item.uri)) |old| {
            var o = old;
            o.deinit(self.a);
        }
        self.map.put(self.a, d.uri, d);
        g.deinit();
    }

    // didChange：按顺序套上每一处改动（后一处的位置是按套完前一处的文字算的）；没开着的不管
    pub fn change(self: *Documents, p: protocol.DidChangeTextDocumentParams) void {
        var g = self.lock.lock(self.fs);
        defer g.deinit();
        const d = self.map.get_ptr(p.text_document.uri) ?? return;
        for c in p.content_changes { (d.apply(self.a, c, self.encoding)); }
        d.version = p.text_document.version;
    }

    // didClose
    pub fn close(self: *Documents, uri: []const u8) void {
        var g = self.lock.lock(self.fs);
        if (self.map.remove(uri)) |old| {
            var o = old;
            o.deinit(self.a);
        }
        g.deinit();
    }

    // 拷一份（从 a 分配）；没开着是 null
    pub fn get(self: *Documents, a: mem.Allocator, uri: []const u8) ?Snapshot {
        var g = self.lock.lock(self.fs);
        defer g.deinit();
        const d = self.map.get_ptr(uri) ?? return null;
        return Snapshot{
            .uri = mem.dupe(a, u8, d.uri),
            .language_id = mem.dupe(a, u8, d.language_id),
            .version = d.version,
            .text = .{ .bytes = mem.dupe(a, u8, d.bytes.items), .lines = mem.dupe(a, u32, d.lines) },
            .encoding = self.encoding,
        };
    }

    pub fn contains(self: *Documents, uri: []const u8) bool {
        var g = self.lock.lock(self.fs);
        defer g.deinit();
        return self.map.contains(uri);
    }

    // 开着的文档的 URI（各拷一份，从 a 分配）
    pub fn uris(self: *Documents, a: mem.Allocator) [][]u8 {
        var g = self.lock.lock(self.fs);
        const out = mem.alloc(a, []u8, self.map.len());
        var n: usize = 0;
        var it = self.map.iter();
        while (it.next()) |e| {
            out[n] = mem.dupe(a, u8, e.key);
            n += 1;
        }
        g.deinit();
        return out;
    }

    pub fn len(self: *Documents) usize {
        var g = self.lock.lock(self.fs);
        defer g.deinit();
        return self.map.len();
    }
};

// ---------------------------------------------------------------- 文件的 URI 和路径

// file:///C:/x/y.bsl → C:/x/y.bsl（%xx 解开）；Linux 的 file:///home/x → /home/x
pub fn uri_to_path(a: mem.Allocator, uri: []const u8) []u8 {
    var rest = uri;
    if (rest.len >= 7 and rest[0..7] == "file://") rest = rest[7..];
    // Windows 的 /C:/… 去掉打头的 /（VS Code 写成 /c%3A/…）
    if (io.path.drive_letters
            and rest.len >= 3
            and rest[0] == '/'
            and (rest[2] == ':' or (rest.len >= 5 and rest[2..5] == "%3A")))
        rest = rest[1..];
    var out = List(u8).init(a);
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const c = rest[i];
        if (c == '%' and i + 2 < rest.len) {
            if (text.ascii.hex_value(rest[i + 1])) |hi| {
                if (text.ascii.hex_value(rest[i + 2])) |lo| {
                    out.push(hi * 16 + lo);
                    i += 2;
                    continue;
                }
            }
        }
        out.push(c);
    }
    // Windows 的盘符写成大写（file:///c%3A/… 和 file:///C:/… 是同一个文件；同 io.path.normalize）
    if (io.path.drive_letters
            and out.items.len >= 2
            and out.items[1] == ':'
            and out.items[0] >= 'a'
            and out.items[0] <= 'z')
        out.items[0] -= 32;
    return out.to_owned_slice();
}

// 路径 → file:// URI（不是字母数字和 /._-~: 的按 %xx 写）
pub fn path_to_uri(a: mem.Allocator, path: []const u8) ![]u8 {
    var out = List(u8).init(a);
    errdefer out.deinit();
    out.append_slice(if (path.len > 0 and path[0] == '/') "file://" else "file:///");
    const digits = "0123456789ABCDEF";
    for c0 in path {
        const c = if (c0 == '\\') '/' else c0;
        const plain = (c >= 'a' and c <= 'z')
            or (c >= 'A' and c <= 'Z')
            or (c >= '0' and c <= '9')
            or c == '/'
            or c == '.'
            or c == '_'
            or c == '-'
            or c == '~'
            or c == ':';
        if (plain) {
            out.push(c);
        } else {
            out.push('%');
            out.push(digits[c >> 4]);
            out.push(digits[c & 15]);
        }
    }
    return out.to_owned_slice();
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

fn at(line: u32, character: u32) protocol.Position {
    return .{ .line, .character };
}

test "位置和偏移：UTF-16 数码元（😀 占 2）、UTF-8 数字节、UTF-32 数码点；超出行尾、末尾的落在边上；\\r\\n" {
    // 第 0 行 "a😀b"（a 1 字节、😀 4 字节）；第 1 行 "中x"（中 3 字节）；\r\n 换行
    const s = "a😀b\r\n中x\n";
    const lines = [_]u32{ 0, 8, 13 };
    const t = Text{ .bytes = s, .lines = &lines };
    try #expect(t.offset_of(at(0, 1), .utf16) == 1);
    try #expect(t.offset_of(at(0, 3), .utf16) == 5); // 😀 后面
    try #expect(t.offset_of(at(0, 2), .utf16) == 1); // 落在 😀 中间：停在它前面
    try #expect(t.offset_of(at(0, 5), .utf8) == 5);
    try #expect(t.offset_of(at(0, 2), .utf32) == 5);
    try #expect(t.offset_of(at(0, 99), .utf16) == 6); // 行尾，不含 \r\n
    try #expect(t.offset_of(at(1, 1), .utf16) == 11); // 中 后面
    try #expect(t.offset_of(at(9, 0), .utf16) == s.len);
    const p = t.position_of(5, .utf16);
    try #expect(p.line == 0 and p.character == 3);
    const q = t.position_of(12, .utf8);
    try #expect(q.line == 1 and q.character == 4);
    const r = t.position_of(13, .utf16);
    try #expect(r.line == 2 and r.character == 0);
}

test "文档表：打开、增量改（跨行、插入、删除、整篇换）、版本、拷贝不受后面的改动影响、关掉" {
    const a = testing.allocator();
    var docs = Documents.init(io.blocking(), a);
    defer docs.deinit();
    try docs.open(.{
        .uri = "file:///a.bsl",
        .language_id = "basalt",
        .version = 1,
        .text = "fn main() {\n    x;\n}\n"
    });
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const before = (docs.get(arena.allocator(), "file:///a.bsl")).!;
    const changes = [_]protocol.TextDocumentContentChangeEvent{
        .{ .text_document_content_change_partial = .{
            .range = .{ .start = at(1, 4), .end = at(1, 5) },
            .text = "y + 中"
        } },
        .{ .text_document_content_change_partial = .{
            .range = .{ .start = at(0, 11), .end = at(1, 4) },
            .text = " "
        } }, // 跨行删
        .{ .text_document_content_change_partial = .{
            .range = .{ .start = at(0, 0), .end = at(0, 0) },
            .text = "pub "
        } },
    };
    docs.change(.{ .text_document = .{ .uri = "file:///a.bsl", .version = 2 }, .content_changes = &changes });
    const after = (docs.get(arena.allocator(), "file:///a.bsl")).!;
    try #expect(after.version == 2);
    try #expect(after.text.bytes == "pub fn main() { y + 中;\n}\n");
    try #expect(after.text.lines.len == 3);
    try #expect(before.text.bytes == "fn main() {\n    x;\n}\n"); // 先拿的那份没变
    const whole = [_]protocol.TextDocumentContentChangeEvent{.{
        .text_document_content_change_whole_document = .{ .text = "x" }
    }};
    docs.change(.{ .text_document = .{ .uri = "file:///a.bsl", .version = 3 }, .content_changes = &whole });
    try #expect((docs.get(arena.allocator(), "file:///a.bsl")).!.text.bytes == "x");
    docs.close("file:///a.bsl");
    try #expect(docs.len() == 0);
    try #expect((docs.get(arena.allocator(), "file:///a.bsl")) == null);
}

test "文件的 URI 和路径互换：%xx 解开、Windows 的盘符去掉打头的 /" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    if (io.path.drive_letters) {
        try #expect((uri_to_path(a, "file:///C:/x/a%20b.bsl")) == "C:/x/a b.bsl");
        try #expect((uri_to_path(a, "file:///c%3A/x/y.bsl")) == "C:/x/y.bsl");
        try #expect((uri_to_path(a, "file:///c:/x/y.bsl")) == "C:/x/y.bsl");
        try #expect((try path_to_uri(a, "C:\\x\\a b.bsl")) == "file:///C:/x/a%20b.bsl");
    } else {
        try #expect((uri_to_path(a, "file:///home/x/a%20b.bsl")) == "/home/x/a b.bsl");
        try #expect((try path_to_uri(a, "/home/x/a b.bsl")) == "file:///home/x/a%20b.bsl");
    }
    try #expect((uri_to_path(a, "file:///%E4%B8%AD.bsl")) != "");
}
