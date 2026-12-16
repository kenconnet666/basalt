//*
文档表：客户端打开着的文档（didOpen / didChange / didClose 维护），增量同步；位置（行、列）和字节偏移按协商的编码互换。

    var docs = lsp.Documents.init(fs, a);
    // 用完后调用 docs.deinit()，提前返回也要释放。
    try docs.open(p.text_document);                  // didOpen
    try docs.change(p);                              // didChange：按顺序套上每一处改动
    if (try docs.get(arena, uri)) |d| {              // 请求里：拷一份到这个请求的 arena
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
import std.core.collections.{List, HashMap};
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
    pub fn init(a: mem.Allocator, bytes: []const u8) mem.Error!Text {
        return .{ .bytes, .lines = text.line_starts(a, bytes) catch |err| return err };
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

// 给请求的一份拷贝（从 get 的分配器分配）
pub const Snapshot = struct {
    uri: []const u8,
    language_id: []const u8,
    version: i32,
    text: Text,
};

// 表里的一个文档（自己的内存）
const Doc = struct {
    uri: []u8,
    language_id: []u8,
    version: i32,
    bytes: List(u8) = .{},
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
    fn reindex(self: *Doc, a: mem.Allocator) mem.Error!void {
        const fresh = text.line_starts(a, self.bytes.items) catch |err| return err;
        mem.free(a, self.lines);
        self.lines = fresh;
    }

    fn apply(self: *Doc, a: mem.Allocator, c: protocol.TextDocumentContentChangeEvent, enc: Encoding) mem.Error!void {
        switch (c) {
            .text_document_content_change_partial => |p| {
                const s = self.view().span_of(p.range, enc);
                self.bytes.replace_range(a, s[0], s[1] - s[0], p.text) catch |err| return err;
            },
            .text_document_content_change_whole_document => |w| {
                self.bytes.clear();
                self.bytes.append_slice(a, w.text) catch |err| return err;
            },
        }
        self.reindex(a) catch |err| return err;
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

    pub fn deinit(self: *Documents) void {
        var it = self.map.iter();
        while (it.next()) |e| e.value.deinit(self.a);
        self.map.deinit(self.a);
    }

    // didOpen：已经开着的换成新的（规格说不会发生，照新的来）
    pub fn open(self: *Documents, item: protocol.TextDocumentItem) mem.Error!void {
        var d = Doc{ .uri = mem.dupe(self.a, u8, item.uri) catch |err| return err, .language_id = &.{}, .version = item.version };
        d.language_id = mem.dupe(self.a, u8, item.language_id) catch |err| { d.deinit(self.a); return err; };
        d.bytes.append_slice(self.a, item.text) catch |err| { d.deinit(self.a); return err; };
        d.reindex(self.a) catch |err| { d.deinit(self.a); return err; };
        var g = self.lock.lock(self.fs);
        if (self.map.remove(item.uri)) |old| {
            var o = old;
            o.deinit(self.a);
        }
        self.map.put(self.a, d.uri, d) catch |err| { g.deinit(); d.deinit(self.a); return err; };
        g.deinit();
    }

    // didChange：按顺序套上每一处改动（后一处的位置是按套完前一处的文字算的）；没开着的不管
    pub fn change(self: *Documents, p: protocol.DidChangeTextDocumentParams) mem.Error!void {
        var g = self.lock.lock(self.fs);
        const failed_with: ?mem.Error = finish: {
            const d = self.map.get_ptr(p.text_document.uri) orelse break :finish null;
            for (p.content_changes) |c| (d.apply(self.a, c, self.encoding) catch |err| break :finish err);
            d.version = p.text_document.version;
            break :finish null;
        };
        g.deinit();
        if (failed_with) |failure| return failure;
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
    pub fn get(self: *Documents, a: mem.Allocator, uri: []const u8) mem.Error!?Snapshot {
        var g = self.lock.lock(self.fs);
        const outcome: mem.Error!?Snapshot = finish: {
            const d = self.map.get_ptr(uri) orelse break :finish null;
            break :finish Snapshot{
                .uri = mem.dupe(a, u8, d.uri) catch |err| break :finish err,
                .language_id = mem.dupe(a, u8, d.language_id) catch |err| break :finish err,
                .version = d.version,
                .text = .{ .bytes = mem.dupe(a, u8, d.bytes.items) catch |err| break :finish err, .lines = mem.dupe(a, u32, d.lines) catch |err| break :finish err },
            };
        };
        g.deinit();
        return outcome;
    }

    pub fn contains(self: *Documents, uri: []const u8) bool {
        var g = self.lock.lock(self.fs);
        const exit_value: bool = self.map.contains(uri);
        g.deinit();
        return exit_value;
    }

    // 开着的文档的 URI（各拷一份，从 a 分配）
    pub fn uris(self: *Documents, a: mem.Allocator) mem.Error![][]u8 {
        var g = self.lock.lock(self.fs);
        const out = mem.alloc(a, []u8, self.map.len()) catch |err| { g.deinit(); return err; };
        var n: usize = 0;
        const rollback: Fn() void = || => {
            for (out[0..n]) |u| mem.free(a, u);
            mem.free(a, out);
        };
        const outcome: mem.Error![][]u8 = finish: {
            var it = self.map.iter();
            while (it.next()) |e| {
                out[n] = mem.dupe(a, u8, e.key) catch |err| break :finish err;
                n += 1;
            }
            break :finish out;
        };
        if (outcome) |_| {} else |_| { rollback(); }
        g.deinit();
        return outcome;
    }

    pub fn len(self: *Documents) usize {
        var g = self.lock.lock(self.fs);
        const exit_value: usize = self.map.len();
        g.deinit();
        return exit_value;
    }
};

// ---------------------------------------------------------------- 文件的 URI 和路径

// file:///C:/x/y.bsl → C:/x/y.bsl（%xx 解开）；Linux 的 file:///home/x → /home/x
pub fn uri_to_path(a: mem.Allocator, uri: []const u8) mem.Error![]u8 {
    var rest = uri;
    if (rest.len >= 7 and rest[0..7] == "file://") rest = rest[7..];
    // Windows 的 /C:/… 去掉打头的 /（VS Code 写成 /c%3A/…）
    if (io.path.drive_letters and rest.len >= 3 and rest[0] == '/' and (rest[2] == ':' or (rest.len >= 5 and rest[2..5] == "%3A"))) rest = rest[1..];
    var out: List(u8) = .{};
    const outcome: mem.Error![]u8 = finish: {
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const c = rest[i];
            if (c == '%' and i + 2 < rest.len) {
                if (text.ascii.hex_value(rest[i + 1])) |hi| {
                    if (text.ascii.hex_value(rest[i + 2])) |lo| {
                        out.push(a, hi * 16 + lo) catch |err| break :finish err;
                        i += 2;
                        continue;
                    }
                }
            }
            out.push(a, c) catch |err| break :finish err;
        }
        // Windows 的盘符写成大写（file:///c%3A/… 和 file:///C:/… 是同一个文件；同 io.path.normalize）
        if (io.path.drive_letters and out.items.len >= 2 and out.items[1] == ':' and out.items[0] >= 'a' and out.items[0] <= 'z') out.items[0] -= 32;
        break :finish out.to_owned_slice(a);
    };
    if (outcome) |_| {} else |_| { out.deinit(a); }
    return outcome;
}

// 路径 → file:// URI（不是字母数字和 /._-~: 的按 %xx 写）
pub fn path_to_uri(a: mem.Allocator, path: []const u8) mem.Error![]u8 {
    var out: List(u8) = .{};
    const outcome: mem.Error![]u8 = finish: {
        out.append_slice(a, if (path.len > 0 and path[0] == '/') "file://" else "file:///") catch |err| break :finish err;
        const digits = "0123456789ABCDEF";
        for (path) |c0| {
            const c = if (c0 == '\\') '/' else c0;
            const plain = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '/' or c == '.' or c == '_' or c == '-' or c == '~' or c == ':';
            if (plain) {
                out.push(a, c) catch |err| break :finish err;
            } else {
                out.push(a, '%') catch |err| break :finish err;
                out.push(a, digits[c >> 4]) catch |err| break :finish err;
                out.push(a, digits[c & 15]) catch |err| break :finish err;
            }
        }
        break :finish out.to_owned_slice(a);
    };
    if (outcome) |_| {} else |_| { out.deinit(a); }
    return outcome;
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
    #expect(t.offset_of(at(0, 1), .utf16) == 1) catch |err| return err;
    #expect(t.offset_of(at(0, 3), .utf16) == 5) catch |err| return err; // 😀 后面
    #expect(t.offset_of(at(0, 2), .utf16) == 1) catch |err| return err; // 落在 😀 中间：停在它前面
    #expect(t.offset_of(at(0, 5), .utf8) == 5) catch |err| return err;
    #expect(t.offset_of(at(0, 2), .utf32) == 5) catch |err| return err;
    #expect(t.offset_of(at(0, 99), .utf16) == 6) catch |err| return err; // 行尾，不含 \r\n
    #expect(t.offset_of(at(1, 1), .utf16) == 11) catch |err| return err; // 中 后面
    #expect(t.offset_of(at(9, 0), .utf16) == s.len) catch |err| return err;
    const p = t.position_of(5, .utf16);
    #expect(p.line == 0 and p.character == 3) catch |err| return err;
    const q = t.position_of(12, .utf8);
    #expect(q.line == 1 and q.character == 4) catch |err| return err;
    const r = t.position_of(13, .utf16);
    #expect(r.line == 2 and r.character == 0) catch |err| return err;
}

test "文档表：打开、增量改（跨行、插入、删除、整篇换）、版本、拷贝不受后面的改动影响、关掉" {
    const a = testing.allocator();
    var docs = Documents.init(io.blocking(), a);
    docs.open(.{ .uri = "file:///a.bsl", .language_id = "basalt", .version = 1, .text = "fn main() {\n    x;\n}\n" }) catch |err| { docs.deinit(); return err; };
    var arena = mem.Arena.init(a);
    const failed_with: ?anyerror = finish: {
        const before = (docs.get(arena.allocator(), "file:///a.bsl") catch |err| break :finish err).?;
        const changes = [_]protocol.TextDocumentContentChangeEvent{
            .{ .text_document_content_change_partial = .{ .range = .{ .start = at(1, 4), .end = at(1, 5) }, .text = "y + 中" } },
            .{ .text_document_content_change_partial = .{ .range = .{ .start = at(0, 11), .end = at(1, 4) }, .text = " " } }, // 跨行删
            .{ .text_document_content_change_partial = .{ .range = .{ .start = at(0, 0), .end = at(0, 0) }, .text = "pub " } },
        };
        docs.change(.{ .text_document = .{ .uri = "file:///a.bsl", .version = 2 }, .content_changes = &changes }) catch |err| break :finish err;
        const after = (docs.get(arena.allocator(), "file:///a.bsl") catch |err| break :finish err).?;
        #expect(after.version == 2) catch |err| break :finish err;
        #expect(after.text.bytes == "pub fn main() { y + 中;\n}\n") catch |err| break :finish err;
        #expect(after.text.lines.len == 3) catch |err| break :finish err;
        #expect(before.text.bytes == "fn main() {\n    x;\n}\n") catch |err| break :finish err; // 先拿的那份没变
        const whole = [_]protocol.TextDocumentContentChangeEvent{.{ .text_document_content_change_whole_document = .{ .text = "x" } }};
        docs.change(.{ .text_document = .{ .uri = "file:///a.bsl", .version = 3 }, .content_changes = &whole }) catch |err| break :finish err;
        #expect((docs.get(arena.allocator(), "file:///a.bsl") catch |err| break :finish err).?.text.bytes == "x") catch |err| break :finish err;
        docs.close("file:///a.bsl");
        #expect(docs.len() == 0) catch |err| break :finish err;
        #expect((docs.get(arena.allocator(), "file:///a.bsl") catch |err| break :finish err) == null) catch |err| break :finish err;
        break :finish null;
    };
    arena.deinit();
    docs.deinit();
    if (failed_with) |failure| return failure;
}

test "文件的 URI 和路径互换：%xx 解开、Windows 的盘符去掉打头的 /" {
    var arena = mem.Arena.init(testing.allocator());
    const failed_with: ?anyerror = finish: {
        const a = arena.allocator();
        if (io.path.drive_letters) {
            #expect((uri_to_path(a, "file:///C:/x/a%20b.bsl") catch |err| break :finish err) == "C:/x/a b.bsl") catch |err| break :finish err;
            #expect((uri_to_path(a, "file:///c%3A/x/y.bsl") catch |err| break :finish err) == "C:/x/y.bsl") catch |err| break :finish err;
            #expect((uri_to_path(a, "file:///c:/x/y.bsl") catch |err| break :finish err) == "C:/x/y.bsl") catch |err| break :finish err;
            #expect((path_to_uri(a, "C:\\x\\a b.bsl") catch |err| break :finish err) == "file:///C:/x/a%20b.bsl") catch |err| break :finish err;
        } else {
            #expect((uri_to_path(a, "file:///home/x/a%20b.bsl") catch |err| break :finish err) == "/home/x/a b.bsl") catch |err| break :finish err;
            #expect((path_to_uri(a, "/home/x/a b.bsl") catch |err| break :finish err) == "file:///home/x/a%20b.bsl") catch |err| break :finish err;
        }
        #expect((uri_to_path(a, "file:///%E4%B8%AD.bsl") catch |err| break :finish err) != "") catch |err| break :finish err;
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}
