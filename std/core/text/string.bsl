//*
拥有的字符串（对照 Rust 的 String；docs/std.md 第 5 节）：带着自己的分配器、能长，用完 deinit（或者 to_owned 交出去）。
借用的字符串照旧是 []const u8：s.str() 给出现在的内容，str 的方法（trim、split、contains……）都在它上面用。

    var s = text.String.from(a, "用户 ");
    defer s.deinit();
    s.append(name);
    s.print($"，{age} 岁");
    s.push_char('！');
    io.println(s.str());
    const owned = s.to_owned();   // []u8：交给调用的人（s 变回空的，deinit 还能照常写）

内容是 UTF-8 的字节；len 是字节数（码点数用 text.count(s.str())）。
*//

import std.core.mem;
import std.core.io;
import std.core.fmt.{Interp};
import std.core.collections.list.{RawList};

pub const String = struct {
    a: mem.Allocator,
    buf: RawList(u8) = .{},

    pub fn init(a: mem.Allocator) String {
        return .{ .a };
    }

    /// 拷一份 s 当开头
    pub fn from(a: mem.Allocator, s: []const u8) String {
        var out = String{ .a };
        out.buf.append_slice(a, s);
        return out;
    }

    /// 先留好 n 个字节的地方
    pub fn with_capacity(a: mem.Allocator, n: usize) String {
        return .{ .a, .buf = RawList(u8).init_capacity(a, n) };
    }

    pub fn deinit(self: *String) void {
        self.buf.deinit(self.a);
    }

    /// 现在的内容（借用：下一次改它以前有效）
    pub fn str(self: *const String) []const u8 {
        return self.buf.items;
    }

    /// 字节数
    pub fn len(self: *const String) usize {
        return self.buf.items.len;
    }

    pub fn is_empty(self: *const String) bool {
        return self.buf.items.len == 0;
    }

    pub fn append(self: *String, s: []const u8) void {
        self.buf.append_slice(self.a, s);
    }

    /// 加一个字节
    pub fn push(self: *String, c: u8) void {
        self.buf.push(self.a, c);
    }

    /// 加一个码点（写成 UTF-8；不是合法码点的写 U+FFFD）
    pub fn push_char(self: *String, cp: u32) void {
        var b: [4]u8 = undefined;
        const n = utf8_encode(cp, &b);
        self.append(b[0..n]);
    }

    /// 接着写一个插值字符串：s.print($"{n} 个")
    pub fn print(self: *String, s: Interp) void {
        var w = io.ListWriter{ .list = &self.buf, .a = self.a };
        #write(&w, s) catch mem.out_of_memory();
    }

    /// 当 io.Writer 用（fmt、json 往里写）
    pub fn writer(self: *String) io.ListWriter {
        return .{ .list = &self.buf, .a = self.a };
    }

    /// 清空（留着分配的地方）
    pub fn clear(self: *String) void {
        self.buf.clear();
    }

    /// 交出内容（[]u8，调用的人 mem.free）；自己变回空的
    pub fn to_owned(self: *String) []u8 {
        return self.buf.to_owned_slice(self.a);
    }

    /// 内容和 s 一样吗
    pub fn eql(self: *const String, s: []const u8) bool {
        return self.buf.items == s;
    }
};

// 码点 → UTF-8（1 到 4 个字节）；代理区、超过 U+10FFFF 的写 U+FFFD
fn utf8_encode(cp_in: u32, b: *[4]u8) usize {
    var cp = cp_in;
    if ((cp >= 0xD800 and cp <= 0xDFFF) or cp > 0x10FFFF) cp = 0xFFFD;
    if (cp < 0x80) {
        b[0] = cp as u8;
        return 1;
    }
    if (cp < 0x800) {
        b[0] = (0xC0 | (cp >> 6)) as u8;
        b[1] = (0x80 | (cp & 0x3F)) as u8;
        return 2;
    }
    if (cp < 0x10000) {
        b[0] = (0xE0 | (cp >> 12)) as u8;
        b[1] = (0x80 | ((cp >> 6) & 0x3F)) as u8;
        b[2] = (0x80 | (cp & 0x3F)) as u8;
        return 3;
    }
    b[0] = (0xF0 | (cp >> 18)) as u8;
    b[1] = (0x80 | ((cp >> 12) & 0x3F)) as u8;
    b[2] = (0x80 | ((cp >> 6) & 0x3F)) as u8;
    b[3] = (0x80 | (cp & 0x3F)) as u8;
    return 4;
}

import std.core.testing;

test "String：拼、写插值、加码点、交出" {
    var s = String.from(testing.allocator(), "用户 ");
    defer s.deinit();
    s.append("ada");
    s.print($"，{30 as i32} 岁");
    s.push_char('！');
    s.push(' ');
    try #expect(s.str() == "用户 ada，30 岁！ ");
    try #expect(s.eql("用户 ada，30 岁！ ") and !s.is_empty() and s.len() == 23);
    const owned = s.to_owned();
    defer mem.free(testing.allocator(), owned);
    try #expect(owned == "用户 ada，30 岁！ " and s.is_empty());
    s.append("again");
    s.clear();
    try #expect(s.len() == 0);
}

test "String：码点写成 UTF-8；不合法的写 U+FFFD" {
    var s = String.init(testing.allocator());
    defer s.deinit();
    s.push_char('a');
    s.push_char(0xE9);
    s.push_char('中');
    s.push_char(0x1F600);
    s.push_char(0xD800);
    try #expect(s.str() == "aé中😀\u{FFFD}");
}
