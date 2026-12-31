//*
发请求时的正文：JSON、表单、带文件的表单（2026-12-31，自己定的：同 Python requests 的 json=、data=、files=）。
Client.send_json、send_form 用它：

    const res = try c.send_json("https://api.example/notes", .{ .text = "hi", .tags = tags });
    const res = try c.send_form(url, .{ .name = "小林", .age = 7 });
    const res = try c.send_form(url, .{ .title = "猫", .photo = http.DiskFile{ .path = "cat.png" } });   // 边读边发，几个 GB 也行
    const res = try c.send_form(url, .{ .photo = http.Upload{ .name = "a.png", .data = bytes } });

表单的字段照结构体的名字：文字、数、bool（true / false）、枚举的名字、有 format 的（Date、Decimal）；null 的不发；一串文字、一串文件是同一个名字发几遍。
有文件的发 multipart/form-data（RFC 7578），没有的发 application/x-www-form-urlencoded。
*//

import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.core.text.url;
import std.crypto;
import std.io;
import std.io.path;
import .files.{mime_type};
import .forms.{Upload};

/// 表单里从硬盘上传的一个文件：发的时候才边读边发。name 不写是路径的最后一段，content_type 不写照扩展名
@also_called("FileField", "FilePart", "FileUpload", "InputFile")
pub const DiskFile = struct { path: []const u8, name: []const u8 = "", content_type: []const u8 = "" };

/// 编好的一份表单：content_type 放进请求头，reader() 是正文，length 是它有多长
pub const Form = struct {
    fs: io.Io,
    content_type: []const u8 = "",
    length: u64 = 0,
    pieces: List(Piece),
    at: usize = 0, // 发到第几截
    done: u64 = 0, // 这一截发了多少
    open: ?io.File = null,

    const Piece = union(enum) { bytes: []const u8, file: struct { path: []const u8, size: u64 } };

    /// 从 a（区）分配；硬盘上的文件这时只问多大，不在的是 not_found
    pub fn init(fs: io.Io, @arena a: mem.Allocator, fields: $T) !Form {
        var self = Form{ .fs, .pieces = .init(a) };
        if (comptime #type_kind(T) != .struct_)
            #compile_error("a form is made from a struct: .{ .name = \"x\", .age = 7 }");
        const edge = if (comptime has_file(T)) fmt.alloc_print(a, $"basalt-{crypto.random_token(a, 18)}") else "";
        var words = List(u8).init(a);
        for f in #fields(T) { try self.field(a, &words, edge, f.name, #field(fields, f.name)); }
        if (edge.len != 0) words.print($"--{edge}--\r\n");
        self.piece(&words);
        self.content_type = if (edge.len == 0) "application/x-www-form-urlencoded"
            else fmt.alloc_print(a, $"multipart/form-data; boundary={edge}");
        for p in self.pieces.items { self.length += switch (p) { .bytes => |s| s.len as u64, .file => |x| x.size }; }
        return self;
    }

    pub fn deinit(self: *Form) void {
        if (self.open) |f| f.close(self.fs);
        self.open = null;
    }

    // 攒着的字成一截
    fn piece(self: *Form, words: *List(u8)) void {
        if (words.items.len != 0) self.pieces.push(.{ .bytes = words.to_owned_slice() });
    }

    fn field(self: *Form, @arena a: mem.Allocator, words: *List(u8), edge: []const u8, name: []const u8, v: $V) !void {
        if (comptime #type_kind(V) == .optional) {
            if (v) |x| try self.field(a, words, edge, name, x);
            return;
        } else if (comptime V == Upload) {
            self.file_head(words, edge, name, v.name, v.content_type);
            words.append_slice(v.data);
            words.append_slice("\r\n");
            return;
        } else if (comptime V == DiskFile) {
            const st = try self.fs.stat(v.path);
            self.file_head(words, edge, name, if (v.name.len != 0) v.name else path.file_name(v.path), v.content_type);
            self.piece(words);
            self.pieces.push(.{ .file = .{ .path = v.path, .size = st.size } });
            words.append_slice("\r\n");
            return;
        } else if (comptime is_text(V)) {
            return self.word(a, words, edge, name, v as []const u8);
        } else if (comptime #type_kind(V) == .pointer) { // &tags：指着数组的
            return self.field(a, words, edge, name, v.*);
        } else if (comptime #type_kind(V) in .{ .slice, .array }) {
            for x in v { try self.field(a, words, edge, name, x); }
            return;
        } else if (comptime #type_kind(V) == .enum_) {
            return self.word(a, words, edge, name, #tag_name(v));
        } else if (comptime #type_kind(V) in .{ .struct_, .union_ } and !#has_method(V, "format")) {
            #compile_error($"a form's field is text, a number, an Upload or a DiskFile, not {V}: nested data goes in JSON, 'c.send_json(url, value)'");
        } else return self.word(a, words, edge, name, fmt.alloc_print(a, $"{v}"));
    }

    fn word(
        self: *Form, @arena a: mem.Allocator, words: *List(u8), edge: []const u8, name: []const u8, value: []const u8
    ) void {
        _ = self;
        if (edge.len == 0)
            return words.print($"{if (words.items.len == 0) "" else "&"}{url.encode(a, name)}={url.encode(a, value)}");
        words.print($"--{edge}\r\nContent-Disposition: form-data; name=\"{Quoted{ .s = name }}\"\r\n\r\n{value}\r\n");
    }

    fn file_head(
        self: *Form, words: *List(u8), edge: []const u8, name: []const u8, file: []const u8, kind: []const u8
    ) void {
        _ = self;
        const said = if (kind.len != 0 and kind.index_of_any("\r\n") == null) kind else mime_type(file);
        words.print($"--{edge}\r\nContent-Disposition: form-data; name=\"{Quoted{ .s = name }}\"; filename=\"{Quoted{ .s = file }}\"\r\nContent-Type: {said}\r\n\r\n");
    }

    pub fn reader(self: *Form) io.Reader { return self as io.Reader; }

    pub fn read(self: *Form, out: []u8) !usize {
        while (self.at < self.pieces.items.len and out.len != 0) {
            const n = try self.some(&self.pieces.items[self.at], out);
            if (n != 0) return n;
            self.at += 1;
            self.done = 0;
        }
        return 0;
    }

    // 这一截再给一些；给完了是 0。文件发到一半变短了的，外面数着长度会报 truncated；变长了的只要说好的那么多
    fn some(self: *Form, p: *const Piece, out: []u8) !usize {
        switch (p.*) {
            .bytes => |s| {
                const rest = s[self.done as usize ..];
                const n = #min(rest.len, out.len);
                mem.copy(out[0..n], rest[0..n]);
                self.done += n as u64;
                return n;
            },
            .file => |x| {
                const f = self.open ?? try self.fs.open(x.path);
                self.open = f;
                const n = try f.read(self.fs, out[0 .. #min(out.len as u64, x.size - self.done) as usize]);
                self.done += n as u64;
                if (n == 0) self.deinit();
                return n;
            },
        }
    }
};

fn is_text(V: type) bool {
    return comptime (#type_kind(V) == .slice and #elem(V) == u8);
}

fn has_file(T: type) bool {
    for f in #fields(T) { if (is_file(f.type)) return true; }
    return false;
}

fn is_file(V: type) bool {
    if (comptime #type_kind(V) in .{ .optional, .slice, .array, .pointer }) return is_file(#elem(V));
    return comptime (V == Upload or V == DiskFile);
}

// 引号里的名字：同浏览器，引号和换行写成 %22 %0D %0A，中文照原样
const Quoted = struct {
    s: []const u8,

    pub fn format(self: Quoted, w: io.Writer) !void {
        for c in self.s {
            switch (c) {
                '"' => try w.write("%22"),
                '\r' => try w.write("%0D"),
                '\n' => try w.write("%0A"),
                else => try w.write_byte(c)
            }
        }
    }
};

import std.core.testing;
import std.core.time.{Date};
import .head.{Header};
import .local.{with_server};
import .server.{Request};

test const Asked = struct {
    name: []const u8, age: ?u8, ok: bool, day: Date, kind: enum { cat, dog }, tags: []const []const u8, photo: ?Upload,
    more: []const Upload
};

// 读回来的说一遍；/json 的照原样
test fn repeat(req: *Request) !void {
    const kind = req.header("content-type") ?? "";
    if (req.path() == "/json")
        return req.respond_text(200, req.text($"{req.method()} {kind} {try req.read_all(req.arena)}"));
    const f = try req.read_form(Asked);
    const file = if (f.photo) |x| req.text($"{x.name} {x.content_type} {x.data}") else "-";
    return req.respond_text(
        200,
        req.text($"{kind.before(";")}|{f.name}|{f.age:?}|{f.ok}|{f.day}|{f.kind}|{f.tags.len}:{f.tags[1]}|{file}|{f.more.len}")
    );
}

test "send_form：没有文件的、带文件的，服务器照名字读回来；null 不发、一串发几遍" {
    var tmp = try io.TempDir.create(testing.allocator(), "basalt-send-form");
    defer tmp.deinit();
    try with_server(testing.allocator(), repeat, |s| => {
        const cat = tmp.file(s.a, "猫 '1'.png");
        try io.write_file(s.fs, cat, "PNG\r\n--bytes");
        const c = s.client();
        const day = try Date.parse("2026-12-31");
        const tags = [_][]const u8{ "a&b", "x y=小" };
        const plain = try c.send_form(s.url("/"), .{
            .name = "小林 & 1",
            .age = null as ?u8,
            .ok = true,
            .day,
            .kind = "dog",
            .tags = &tags
        });
        defer plain.deinit();
        const got = try plain.read_all(s.a);
        try #expect(got == "application/x-www-form-urlencoded|小林 & 1|null|true|2026-12-31|dog|2:x y=小|-|0");
        const two = [_]Upload{
            .{ .name = "a\"\n.txt", .data = "1" },
            .{ .name = "b", .content_type = "x/y", .data = "" }
        };
        const filed = try c.send_form(s.url("/"), .{
            .name = "line\r\n1",
            .age = 7 as u8,
            .ok = false,
            .day,
            .kind = "cat",
            .tags = &tags,
            .photo = DiskFile{ .path = cat },
            .more = two[0..]
        });
        defer filed.deinit();
        const back = try filed.read_all(s.a);
        try #expect(back == "multipart/form-data|line\r\n1|7|false|2026-12-31|cat|2:x y=小|猫 '1'.png image/png PNG\r\n--bytes|2");
        try #expect_error(error.not_found, c.send_form(s.url("/"), .{ .photo = DiskFile{ .path = "no such file" } }));
    });
}

test "send_form：几兆的文件边读边发，大小、内容都对" {
    var tmp = try io.TempDir.create(testing.allocator(), "basalt-send-big");
    defer tmp.deinit();
    const big = mem.alloc(testing.allocator(), u8, 3 << 20);
    defer mem.free(testing.allocator(), big);
    for *b, i in big, [0..) { b.* = (i % 251) as u8; }
    const answer: Fn(*Request) !void = |req| => {
        var parts = try req.read_parts();
        const p = (try parts.next()).!;
        const data = try p.read_all(req.arena, 8 << 20);
        return req.respond_text(
            200, req.text($"{p.name} {p.file_name.!} {data.len} {data.len == big.len and data == big}")
        );
    };
    try with_server(testing.allocator(), answer, |s| => {
        const file = tmp.file(s.a, "big.bin");
        try io.write_file(s.fs, file, big);
        const r = try s.client().send_form(s.url("/up"), .{ .film = DiskFile{ .path = file, .name = "片子.mp4" } });
        defer r.deinit();
        try #expect(try r.read_all(s.a) == "film 片子.mp4 3145728 true");
    });
}

test "send_json：头写好、默认 POST；自己写了 Content-Type 的、写了 method 的照自己的" {
    try with_server(testing.allocator(), repeat, |s| => {
        const c = s.client();
        const r = try c.send_json(s.url("/json"), .{ .text = "hi", .n = 2 as u8 });
        defer r.deinit();
        try #expect(try r.read_all(s.a) == "post application/json {\"text\":\"hi\",\"n\":2}");
        const own = [_]Header{.{ .name = "content-type", .value = "application/merge-patch+json" }};
        const p = try c.send_json(s.url("/json"), .{ .n = 1 as u8 }, .{ .method = .patch, .headers = own[0..] });
        defer p.deinit();
        try #expect(try p.read_all(s.a) == "patch application/merge-patch+json {\"n\":1}");
    });
}
