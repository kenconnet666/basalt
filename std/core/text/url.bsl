//*
URL 解析（RFC 3986；参照 Go 的 net/url、Rust 的 url 库）：scheme://[用户[:密码]@]主机[:端口][/路径][?查询][#片段]。
各段都是指着输入的切片（不分配）；用户名、密码、路径、查询里的 %XX 要解码时用 decode / Url.query（这两个才分配）。

    const u = try url.parse("postgres://ann:p%40ss@[::1]:5433/mydb?sslmode=require&connect_timeout=5");
    u.scheme            // "postgres"
    u.host              // "::1"（IPv6 不带方括号）
    u.port              // 5433（没写是 null）
    const pw = try url.decode(a, u.password);        // "p@ss"
    const ssl = u.query_value("sslmode");            // "require"（原样，没解码）
    const t = try u.query_decoded(a, "connect_timeout");

数据库驱动（postgres:// mysql:// sqlite:）的连接串和 http 客户端都用它。
*//

import std.core.mem;
import std.core.collections.{List};
import std.core.fmt;
import std.core.types;
import .ascii;
import std.core.testing;

pub const Url = struct {
    scheme: []const u8,
    user: []const u8 = "", // 没写是空
    password: []const u8 = "",
    has_password: bool = false, // user: 后面是空密码（“ann:@host”）和没写密码（“ann@host”）不一样
    host: []const u8 = "",
    ipv6: bool = false,
    port: ?u16 = null,
    path: []const u8 = "", // 不含开头的 /？含：就是 URL 里 host 后面到 ? 之前的那段，原样（带开头的 /）
    query: []const u8 = "", // 不含 ?
    fragment: []const u8 = "", // 不含 #

    /// 查询参数 key 的值（原样，没解码；重复的取第一个）。没有这个参数是 null；“key”没有等号的值是空串
    pub fn query_value(self: *const Url, key: []const u8) ?[]const u8 {
        var it = params(self.query);
        while (it.next()) |p| {
            if (p.key == key) return p.value;
        }
        return null;
    }

    /// 同 query_value，值里的 %XX、+ 解开（拷进 a）
    pub fn query_decoded(self: *const Url, a: mem.Allocator, key: []const u8) !?[]u8 {
        const raw = self.query_value(key) ?? return null;
        return try decode_query(a, raw);
    }
};

/// 查询串里的一个参数（原样，没解码：值要解开用 decode_query）
pub const Param = struct { key: []const u8, value: []const u8 };

/// 按顺序走查询串（不含 ?）的参数：“a=1&b&&c=”给 a=1、b=（空）、c=（空），空的段跳过。连接串要拒绝不认识的参数时用它挨个看
pub fn params(text: []const u8) Params {
    return .{ .rest = text };
}

pub const Params = struct {
    rest: []const u8,

    pub fn next(self: *Params) ?Param {
        while (self.rest.len > 0) {
            var pair = self.rest;
            if (self.rest.index_of_byte('&')) |amp| {
                pair = self.rest[0..amp];
                self.rest = self.rest[amp + 1 ..];
            } else {
                self.rest = "";
            }
            if (pair.len == 0) continue;
            if (pair.index_of_byte('=')) |eq| return .{ .key = pair[0..eq], .value = pair[eq + 1 ..] };
            return .{ .key = pair, .value = "" };
        }
        return null;
    }
};

/// 解析。scheme 必须有（字母开头，后面字母 / 数字 / + - .），“sqlite:file.db” 这种没有 // 的也认：authority 为空、path 是冒号后面的
pub fn parse(s: []const u8) !Url {
    const colon = s.index_of_byte(':') ?? return error.bad_url;
    const scheme = s[0..colon];
    if (scheme.len == 0 or !ascii.is_alpha(scheme[0])) return error.bad_url;
    for ch in scheme {
        if (!(ascii.is_alpha(ch) or ascii.is_digit(ch) or ch == '+' or ch == '-' or ch == '.')) return error.bad_url;
    }
    var u = Url{ .scheme = scheme };
    var rest = s[colon + 1 ..];
    if (rest.index_of_byte('#')) |h| {
        u.fragment = rest[h + 1 ..];
        rest = rest[0..h];
    }
    if (rest.index_of_byte('?')) |q| {
        u.query = rest[q + 1 ..];
        rest = rest[0..q];
    }
    if (rest.len < 2 or rest[0] != '/' or rest[1] != '/') { // 没有 //：没有 authority，剩下的整个是路径（sqlite:file.db、mailto:x@y）
        u.path = rest;
        return u;
    }
    rest = rest[2..];
    var authority = rest;
    if (rest.index_of_byte('/')) |slash| {
        authority = rest[0..slash];
        u.path = rest[slash..];
    }
    // 用户信息：最后一个 @ 前面（密码里的 @ 要写成 %40，但容错取最后一个）
    var at: ?usize = null;
    for ch, i in authority, [0..) {
        if (ch == '@') at = i;
    }
    if (at) |a| {
        const info = authority[0..a];
        authority = authority[a + 1 ..];
        if (info.index_of_byte(':')) |c| {
            u.user = info[0..c];
            u.password = info[c + 1 ..];
            u.has_password = true;
        } else {
            u.user = info;
        }
    }
    // 主机和端口：[::1]:5432 / host:5432 / host
    var port_text: []const u8 = "";
    if (authority.len > 0 and authority[0] == '[') {
        const close = authority.index_of_byte(']') ?? return error.bad_url;
        u.host = authority[1..close];
        u.ipv6 = true;
        if (close + 1 < authority.len) {
            if (authority[close + 1] != ':') return error.bad_url;
            port_text = authority[close + 2 ..];
        }
    } else if (authority.index_of_byte(':')) |c| {
        u.host = authority[0..c];
        port_text = authority[c + 1 ..];
    } else {
        u.host = authority;
    }
    if (port_text.len > 0) {
        var p: u32 = 0;
        for ch in port_text {
            if (!ascii.is_digit(ch)) return error.bad_url;
            p = p * 10 + (ch - '0') as u32;
            if (p > 65535) return error.bad_url;
        }
        u.port = p as u16;
    }
    return u;
}

/// %XX 解开（拷进 a）；%后面不是两个十六进制数是 error.bad_escape
pub fn decode(a: mem.Allocator, s: []const u8) ![]u8 {
    return decode_with(a, s, false);
}

/// 查询里的：同 decode，再把 + 当空格
pub fn decode_query(a: mem.Allocator, s: []const u8) ![]u8 {
    return decode_with(a, s, true);
}

fn decode_with(a: mem.Allocator, s: []const u8, plus_is_space: bool) ![]u8 {
    var out = List(u8).init(a);
    errdefer out.deinit();
    var i: usize = 0;
    while (i < s.len) {
        const ch = s[i];
        if (ch == '%') {
            if (i + 2 >= s.len) return error.bad_escape; // % 后面要有两个字符
            const hi = ascii.hex_value(s[i + 1]) ?? return error.bad_escape;
            const lo = ascii.hex_value(s[i + 2]) ?? return error.bad_escape;
            out.push(hi * 16 + lo);
            i += 3;
        } else if (plus_is_space and ch == '+') {
            out.push(' ');
            i += 1;
        } else {
            out.push(ch);
            i += 1;
        }
    }
    return out.to_owned_slice();
}

/// 编码（用户名、密码、查询值放进 URL 之前）：字母数字和 - . _ ~ 原样，别的 %XX
pub fn encode(a: mem.Allocator, s: []const u8) []u8 {
    var out = List(u8).init(a);
    encode_to(&out, s);
    return out.to_owned_slice();
}

fn encode_to(out: *List(u8), s: []const u8) void {
    const digits = "0123456789ABCDEF";
    for ch in s {
        if (ascii.is_alpha(ch) or ascii.is_digit(ch) or ch == '-' or ch == '.' or ch == '_' or ch == '~') {
            out.push(ch);
        } else {
            out.push('%');
            out.push(digits[ch >> 4]);
            out.push(digits[ch & 15]);
        }
    }
}

/// 查询串（前面没有 ?），照字段拼好、编码好：
///     url.query(a, .{ .q = "猫 狗", .page = 2, .tag = &.{ "a", "b" }, .after = cursor })   // q=%E7%8C%AB…&page=2&tag=a&tag=b
/// 是 null 的不写，一串的一项写一遍；值是文字、数、bool、枚举（写名字）、有 format 的（Date）。里面又是结构体的写成 created[gte]=1
/// （Rails、PHP、OpenAPI 的 deepObject）。名字现算的给一张表（ArrayHashMap）
@also_called("urlencode", "query_string", "build_query", "encode_query", "to_query", "form_encode", "URLSearchParams")
pub fn query(a: mem.Allocator, fields: $T) []u8 {
    var out = List(u8).init(a);
    if (comptime #has_method(T, "get_or_put")) {
        for k, v in fields { value(&out, k, v); }
    } else if (comptime #type_kind(T) == .struct_) {
        for f in #fields(T) { value(&out, f.name, #field(fields, f.name)); }
    } else #compile_error("a query is made from a struct or a map: url.query(a, .{ .page = 2, .q = text })");
    return out.to_owned_slice();
}

fn value(out: *List(u8), name: []const u8, v: $V) void {
    if (comptime #type_kind(V) == .optional) {
        if (v) |x| value(out, name, x);
    } else if (comptime #type_kind(V) == .slice and #elem(V) == u8) {
        add_pair(out, name, v as []const u8);
    } else if (comptime types.is_tuple(V)) { // &.{ "a", "b" }
        for f in #fields(V) { value(out, name, #field(v, f.name)); }
    } else if (comptime #type_kind(V) == .pointer) { // &tags：指着数组的
        value(out, name, v.*);
    } else if (comptime #type_kind(V) in .{ .slice, .array }) {
        for x in v { value(out, name, x); }
    } else if (comptime #type_kind(V) == .enum_) {
        add_pair(out, name, #tag_name(v));
    } else if (comptime #type_kind(V) == .struct_ and !#has_method(V, "format")) { // created[gte]=1
        for f in #fields(V) {
            const inner = fmt.alloc_print(out.a, $"{name}[{f.name}]");
            defer mem.free(out.a, inner);
            value(out, inner, #field(v, f.name));
        }
    } else if (comptime #type_kind(V) == .union_ and !#has_method(V, "format")) { // A | B：现在装着的那个
        switch (v) { else => |x| value(out, name, x) }
    } else {
        const said = fmt.alloc_print(out.a, $"{v}");
        defer mem.free(out.a, said);
        add_pair(out, name, said);
    }
}

fn add_pair(out: *List(u8), name: []const u8, text: []const u8) void {
    if (out.items.len != 0) out.push('&');
    encode_to(out, name);
    out.push('=');
    encode_to(out, text);
}

/// 整个网址：base 后面接上路径的几段、查询（写法同 query，不写没有）——
///     try url.build(a, "https://api.example/v1", .{ "pets", id, "photos" }, .{ .limit = 10 })   // …/v1/pets/42/photos?limit=10
/// 每一段都编码，段里的 / ? 也是，外面来的 id 换不了地方；空的、. 和 .. 是 error.bad_segment（空的 id 会让“删一个”变成“删全部”）
@also_called("make_url", "build_url", "url_for", "join_path", "with_query", "add_query")
pub fn build(a: mem.Allocator, base: []const u8, path: $P, fields: $T) ![]u8 {
    var out = List(u8).init(a);
    errdefer out.deinit();
    const cut = base.index_of_any("?#") ?? base.len; // base 自己带着查询的：接在后面
    out.append_slice(base[0..cut].trim_end("/"));
    for f in #fields(P) {
        const x = #field(path, f.name);
        const text = if (comptime #type_kind(#TypeOf(x)) == .slice and #elem(#TypeOf(x)) == u8) mem.dupe(a, u8, x)
            else fmt.alloc_print(a, $"{x}");
        defer mem.free(a, text);
        if (text in .{ "", ".", ".." }) return error.bad_segment;
        out.push('/');
        encode_to(&out, text);
    }
    const had = base[cut..].before("#").trim_start("?");
    const more = query(a, fields);
    defer mem.free(a, more);
    if (had.len + more.len != 0) out.print($"?{had}{if (had.len != 0 and more.len != 0) "&" else ""}{more}");
    return out.to_owned_slice();
}

test "拼查询、拼网址：编码、null 不写、一串写几遍；坏的段是错误" {
    const a = testing.allocator();
    const Sort = enum { asc, desc };
    const gone: ?u32 = null;
    const q = query(a, .{
        .q = "猫 &狗",
        .page = 2 as u32,
        .on = true,
        .sort = Sort.desc,
        .gone,
        .tag = &.{ "a", "b/c" }
    });
    defer mem.free(a, q);
    try #expect(q == "q=%E7%8C%AB%20%26%E7%8B%97&page=2&on=true&sort=desc&tag=a&tag=b%2Fc");
    const Range = struct { gte: ?u32 = null, lt: ?u32 = null };
    const d = query(a, .{ .created = Range{ .gte = 5 }, .either = 7 as (u32 | Range) });
    defer mem.free(a, d);
    try #expect(d == "created%5Bgte%5D=5&either=7");
    const u = try build(a, "https://x.y/v1/", .{ "pets", 42 as u64, "a/../b" }, .{ .limit = 10 as u32 });
    defer mem.free(a, u);
    try #expect(u == "https://x.y/v1/pets/42/a%2F..%2Fb?limit=10");
    const w = try build(a, "https://x.y?key=1#top", .{"a"}, .{});
    defer mem.free(a, w);
    try #expect(w == "https://x.y/a?key=1");
    try #expect_error(error.bad_segment, build(a, "https://x.y", .{ "pets", "" }, .{}));
    try #expect_error(error.bad_segment, build(a, "https://x.y", .{ "..", "b" }, .{}));
}

test "URL：数据库连接串的各段（含百分号编码的密码、IPv6、查询）" {
    const u = try parse("postgres://ann:p%40ss@[::1]:5433/mydb?sslmode=require&connect_timeout=5#frag");
    try #expect(u.scheme == "postgres" and u.user == "ann" and u.password == "p%40ss" and u.has_password);
    try #expect(u.host == "::1" and u.ipv6 and u.port.! == 5433 and u.path == "/mydb" and u.fragment == "frag");
    try #expect(u.query_value("sslmode").! == "require"
        and u.query_value("connect_timeout").! == "5"
        and u.query_value("nope") == null);
    const pw = try decode(testing.allocator(), u.password);
    defer mem.free(testing.allocator(), pw);
    try #expect(pw == "p@ss");
}

test "URL：缺的段是空 / null；没有 // 的（sqlite:file.db）；用户没密码和空密码不一样" {
    const a = try parse("mysql://localhost/db");
    try #expect(a.user == "" and !a.has_password and a.host == "localhost" and a.port == null and a.path == "/db");
    const b = try parse("sqlite:file.db?mode=ro");
    try #expect(b.scheme == "sqlite" and b.host == "" and b.path == "file.db" and b.query_value("mode").! == "ro");
    const c = try parse("mysql://root:@h:3306/");
    try #expect(c.user == "root" and c.has_password and c.password == "" and c.port.! == 3306);
    const d = try parse("mysql://root@h");
    try #expect(d.user == "root" and !d.has_password and d.path == "");
}

test "URL：坏的输入报错（没有 scheme、端口不是数、端口超范围、IPv6 方括号没闭上）" {
    try #expect(is_bad("noscheme"));
    try #expect(is_bad("://x"));
    try #expect(is_bad("pg://h:abc/db"));
    try #expect(is_bad("pg://h:99999/db"));
    try #expect(is_bad("pg://[::1/db"));
}

fn is_bad(s: []const u8) bool {
    _ = parse(s) catch return true;
    return false;
}

test "URL：解码（%XX、查询里的 +）、编码往返、坏的转义" {
    const a = testing.allocator();
    const x = try decode(a, "a%20b%2Fc");
    defer mem.free(a, x);
    try #expect(x == "a b/c");
    const y = try decode_query(a, "a+b%26c");
    defer mem.free(a, y);
    try #expect(y == "a b&c");
    const e = encode(a, "p@ss w/rd");
    defer mem.free(a, e);
    try #expect(e == "p%40ss%20w%2Frd");
    const back = try decode(a, e);
    defer mem.free(a, back);
    try #expect(back == "p@ss w/rd");
    try #expect(bad_escape("100%"));
    try #expect(bad_escape("%zz"));
    try #expect(bad_escape("a%2"));
}

fn bad_escape(s: []const u8) bool {
    const out = decode(testing.allocator(), s) catch return true;
    mem.free(testing.allocator(), out);
    return false;
}

test "查询参数按顺序走：没有等号的值是空串，空段跳过" {
    var it = params("a=1&b&&c=&d=x%20y");
    var keys: [4][]const u8 = undefined;
    var vals: [4][]const u8 = undefined;
    var n: usize = 0;
    while (it.next()) |p| {
        keys[n] = p.key;
        vals[n] = p.value;
        n += 1;
    }
    try #expect(n == 4
        and keys[0] == "a"
        and vals[0] == "1"
        and keys[1] == "b"
        and vals[1] == ""
        and keys[2] == "c"
        and vals[2] == "");
    try #expect(keys[3] == "d" and vals[3] == "x%20y");
}
