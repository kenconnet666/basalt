//*
网页的表单和 cookie（server.bsl 的 Request.read_form、read_query、cookie、set_cookie 用它）。

    const f = try req.read_form(struct { name: []const u8, age: ?u8, mail: bool, tags: []const []const u8, photo: ?http.Upload });

两种表单都认：平常的（application/x-www-form-urlencoded）和带文件的（multipart/form-data）。字段照名字对：文字、整数、小数、
枚举的名字、有 parse 的类型（Date、Decimal……）；?T 没填、填了空的是 null；bool 是勾选框，没勾的浏览器根本不发，算 false；
[]const T 收同名的几个。缺了又没有默认值、读不成的，说是哪一个、为什么。
*//

import std.core.collections.{List, RawList};
import std.core.fmt;
import std.core.mem;
import std.core.text.ascii;
import std.core.time;
import std.io.{Writer};

/// 表单里传上来的一个文件（<input type=file>）；东西都在这个请求的内存里。name 是对面说的文件名：只给人看，别拿来当路径
pub const Upload = struct { name: []const u8, content_type: []const u8, data: []const u8 };

/// 浏览器只在什么时候带上这个 cookie：lax 从别的网站点链接过来也带、别的网站替你提交表单不带；strict 都不带；none 都带
pub const SameSite = enum { lax, strict, none };

/// 要浏览器记住的一样东西（Request.set_cookie）。默认是稳妥的那一套：页面里的脚本读不到、别的网站替你提交时不带
pub const Cookie = struct {
    name: []const u8,
    value: []const u8, // 什么字都行：写不进去的换成 %xx，req.cookie 读的时候换回来
    max_age: ?time.Duration = null, // 记多久；null 是关了浏览器就忘
    path: []const u8 = "/", // 网站的哪一块带上它
    domain: []const u8 = "", // 空的是只给这个主机名；写了连它的子域名
    http_only: bool = true, // 页面里的脚本读不到（会话一定要它）
    secure: bool = false, // 只走 https；上线的网站写 true
    same_site: SameSite = .lax,

    /// Set-Cookie 头的值
    pub fn format(self: *const Cookie, w: Writer) !void {
        try w.write(self.name);
        try w.write("=");
        for x in self.value {
            if (fits_cookie(x)) try w.write_byte(x) else try w.print($"%{x:02X}");
        }
        if (self.max_age) |d| try w.print($"; Max-Age={d.ns / 1_000_000_000}");
        if (self.path.len != 0) try w.print($"; Path={self.path}");
        if (self.domain.len != 0) try w.print($"; Domain={self.domain}");
        if (self.http_only) try w.write("; HttpOnly");
        if (self.secure or self.same_site == .none) try w.write("; Secure"); // SameSite=None 不带 Secure 的浏览器不要
        try w.write(switch (self.same_site) {
            .lax => "; SameSite=Lax",
            .strict => "; SameSite=Strict",
            .none => "; SameSite=None"
        });
    }
};

// RFC 6265 的 cookie-octet，去掉 %（它是我们换字用的）
fn fits_cookie(x: u8) bool {
    return x > 0x20 and x < 0x7f and x not in .{ '"', ',', ';', '\\', '%' };
}

/// Cookie 头里叫 name 的那个；没有是 null
pub fn cookie_in(@arena a: mem.Allocator, header: []const u8, name: []const u8) ?[]const u8 {
    var it = header.split(";");
    while (it.next()) |pair| {
        const x = pair.trim().split_once("=") ?? continue;
        if (x.head != name) continue;
        const v = if (x.tail.len >= 2 and x.tail[0] == '"' and x.tail[^1] == '"') x.tail[1 .. x.tail.len - 1]
            else x.tail;
        return unescape(a, v, false);
    }
    return null;
}

/// 查询、表单里的一段：%xx 换回那个字节，+ 是空格；写坏的 % 照原样
pub fn form_decode(@arena a: mem.Allocator, s: []const u8) []const u8 {
    return unescape(a, s, true);
}

fn unescape(@arena a: mem.Allocator, s: []const u8, plus: bool) []const u8 {
    if (s.index_of_byte('%') == null and (!plus or s.index_of_byte('+') == null)) return s; // 大多没有要解的
    var out: RawList(u8) = .{};
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (plus and s[i] == '+') { out.push(a, ' '); continue; }
        const code = if (s[i] == '%' and i + 2 < s.len) s[i + 1 .. i + 3] else "";
        const byte = if (code.len == 2
            and ascii.is_hex(code[0])
            and ascii.is_hex(code[1])) fmt.parse_int(u8, code, 16) catch null
            else null;
        out.push(a, byte ?? s[i]);
        if (byte != null) i += 2;
    }
    return out.items;
}

// ---------------------------------------------------------------- 拆开

/// 表单里的一项；是文件的 file 有值
pub const Field = struct { name: []const u8, value: []const u8, file: ?Upload = null };

const most_fields = 1000; // 一个请求几万项的多半是来捣乱的

/// a=1&b=2（查询、平常的表单）
pub fn split_pairs(@arena a: mem.Allocator, s: []const u8) ![]const Field {
    var out = List(Field).init(a);
    var it = s.split("&");
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        if (out.items.len == most_fields) return error.too_many_fields;
        const eq = pair.index_of_byte('=') ?? pair.len;
        out.push(.{ .name = form_decode(a, pair[0..eq]), .value = form_decode(a, pair[#min(eq + 1, pair.len)..]) });
    }
    return out.items;
}

/// 带文件的（multipart/form-data，RFC 7578）：content_type 是整个 Content-Type 头。东西指着 body
pub fn split_parts(@arena a: mem.Allocator, content_type: []const u8, body: []const u8) ![]const Field {
    const edge = param_of(content_type, "boundary") ?? return error.no_boundary;
    if (edge.len == 0 or edge.len > 70) return error.no_boundary;
    const mark = fmt.alloc_print(a, $"--{edge}");
    const next = fmt.alloc_print(a, $"\r\n--{edge}");
    var out = List(Field).init(a);
    if (!body.starts_with(mark)) return error.bad_multipart;
    var rest = body[mark.len..];
    while (!rest.starts_with("--")) { // "--" 是最后一条线
        if (out.items.len == most_fields) return error.too_many_fields;
        const from = rest.index_of("\r\n") ?? return error.bad_multipart; // 线后面可以有空格
        const head_end = rest[from..].index_of("\r\n\r\n") ?? return error.bad_multipart;
        const head = rest[from + 2 .. #max(from + 2, from + head_end)];
        const data = rest[from + head_end + 4 ..];
        const len = data.index_of(next) ?? return error.bad_multipart;
        var name: ?[]const u8 = null;
        var file: ?[]const u8 = null;
        var kind: []const u8 = "application/octet-stream";
        var lines = head.split("\r\n");
        while (lines.next()) |line| {
            const h = line.split_once(":") ?? continue;
            const v = h.tail.trim();
            if (ascii.eql_ignore_case(h.head, "content-disposition")) {
                name = param_of(v, "name");
                file = param_of(v, "filename");
            } else if (ascii.eql_ignore_case(h.head, "content-type")) kind = v;
        }
        const named = unescape(a, name ?? return error.bad_multipart, false); // 浏览器把 " 和换行写成 %22、%0A
        if (file) |f| {
            // 没选文件的那一格也发过来：名字是空的、没有内容
            if (f.len != 0 or len != 0) out.push(.{
                .name = named, .value = "",
                .file = .{ .name = unescape(a, f, false), .content_type = kind, .data = data[0..len] }
            });
        } else out.push(.{ .name = named, .value = data[0..len] });
        rest = data[len + next.len ..];
    }
    return out.items;
}

// 'form-data; name="a"; filename="b.txt"' 里叫 key 的那一段，去掉引号
fn param_of(s: []const u8, key: []const u8) ?[]const u8 {
    var at = s.index_of_byte(';') ?? return null;
    while (at < s.len) {
        at += 1;
        while (at < s.len and s[at] == ' ') at += 1;
        const eq = at + (s[at..].index_of_byte('=') ?? return null);
        const here = s[at..eq].trim();
        var from = eq + 1;
        var to: usize = 0;
        if (from < s.len and s[from] == '"') { // 引号里的 ; 不算隔开
            from += 1;
            to = from + (s[from..].index_of_byte('"') ?? return null);
            at = to + 1;
            while (at < s.len and s[at] != ';') at += 1;
        } else {
            to = from + (s[from..].index_of_byte(';') ?? s.len - from);
            at = to;
        }
        if (ascii.eql_ignore_case(here, key)) return s[from..to];
    }
    return null;
}

// ---------------------------------------------------------------- 填进结构体

/// 照名字填进一个 T；填不成时 why 里是给人看的一句（"'age' isn't a whole number: 'abc'"）
pub fn fill(T: type, @arena a: mem.Allocator, fields: []const Field, why: *[]const u8) !T {
    var out: T = undefined;
    for f in #fields(T) {
        const F = f.type;
        if (comptime #type_kind(F) == .slice and F != []const u8) {
            var some = List(#elem(F)).init(a);
            for *x in fields { if (x.name == f.name) some.push(try one(#elem(F), a, x, why)); }
            #field(out, f.name) = some.items;
            continue;
        }
        if (find(fields, f.name)) |x| {
            #field(out, f.name) = try one(F, a, x, why);
        } else if (comptime #has_default(T, f.name)) {
            #field(out, f.name) = f.default;
        } else if (comptime #type_kind(F) == .optional) {
            #field(out, f.name) = null;
        } else if (comptime F == bool) {
            #field(out, f.name) = false;
        } else {
            why.* = fmt.alloc_print(a, $"'{f.name}' is missing");
            return error.bad_form;
        }
    }
    return out;
}

fn find(fields: []const Field, name: []const u8) ?*const Field {
    for *x in fields { if (x.name == name) return x; }
    return null;
}

fn one(F: type, @arena a: mem.Allocator, x: *const Field, why: *[]const u8) !F {
    if (comptime F == Upload or F == ?Upload) {
        if (x.file) |f| return f;
        if (comptime F == ?Upload) return null;
        why.* = fmt.alloc_print(a, $"'{x.name}' isn't a file");
        return error.bad_form;
    } else {
        if (comptime F == bool) if (x.value.len == 0) return true; // <input type=checkbox value="">，勾上了
        return fmt.parse_value(F, x.value) catch {
            const shown = x.value[0..#min(x.value.len, 40)];
            why.* = fmt.alloc_print(a, $"'{x.name}' can't be read: '{shown}'{wanted(F)}");
            return error.bad_form;
        };
    }
}

// ", a whole number is wanted"：不认识的类型不说
fn wanted(F: type) []const u8 {
    if (comptime #type_kind(F) == .optional) return wanted(#elem(F))
    else return switch (comptime #type_kind(F)) {
        .int => " (a whole number that fits is wanted)",
        .float => " (a number is wanted)",
        .bool => " (true or false is wanted)",
        else => "",
    };
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.core.time.{Date};

test const Sort = enum { new, old };
test const Reply = struct {
    name: []const u8, age: ?u8, mail: bool, tags: []const []const u8, sort: Sort = .new, born: ?Date, page: u32 = 1
};

test "表单：照名字填；没勾的、没填的、同名几个的；读不成的说是哪一个" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const text = "name=%E5%B0%8F%E6%BB%A1+a%26b&age=&tags=x&tags=y%2Bz&sort=old&born=2026-12-30&mail=on&other=1";
    const r = try fill(Reply, a, try split_pairs(a, text), &why);
    try #expect(r.name == "小满 a&b" and r.age == null and r.mail and r.sort == .old and r.page == 1);
    try #expect(r.tags.len == 2 and r.tags[1] == "y+z" and r.born.!.day == 30);
    const bare = try fill(Reply, a, try split_pairs(a, "name=x"), &why);
    try #expect(!bare.mail and bare.tags.len == 0 and bare.born == null);
    for bad in [_][2][]const u8{
        .{ "age=3", "'name' is missing" },
        .{ "name=x&age=300", "'age' can't be read: '300' (a whole number that fits is wanted)" },
        .{ "name=x&sort=up", "'sort' can't be read: 'up'" },
        .{ "name=x&born=2026-13-01", "'born' can't be read: '2026-13-01'" }
    } {
        try #expect_error(error.bad_form, fill(Reply, a, try split_pairs(a, bad[0]), &why));
        try #expect(why == bad[1]);
    }
}

test "带文件的表单：文字和文件、同名几个文件、没选文件的；文件里有像分界线的也不切错；写坏的报错" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const Up = struct { title: []const u8, cover: ?Upload, pages: []const Upload, extra: ?Upload };
    const body = "--X;y\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\n第一行\r\n第二行\r\n"
        ++ "--X;y\r\ncontent-disposition: form-data; name=\"cover\"; filename=\"a%22;b.png\"\r\nContent-Type: image/png\r\n\r\n\x00\r\n--X\r\n\xff\r\n"
        ++ "--X;y  \r\nContent-Disposition: form-data; name=\"pages\"; filename=\"1.txt\"\r\n\r\none\r\n"
        ++ "--X;y\r\nContent-Disposition: form-data; name=\"pages\"; filename=\"2.txt\"\r\n\r\n\r\n"
        ++ "--X;y\r\nContent-Disposition: form-data; name=\"extra\"; filename=\"\"\r\nContent-Type: application/octet-stream\r\n\r\n\r\n--X;y--\r\n";
    const kind = "multipart/form-data; charset=utf-8; boundary=\"X;y\"";
    var why: []const u8 = "";
    const r = try fill(Up, a, try split_parts(a, kind, body), &why);
    try #expect(r.title == "第一行\r\n第二行"
        and r.extra == null
        and r.pages.len == 2
        and r.pages[0].data == "one"
        and r.pages[1].data == "");
    try #expect(r.cover.!.name == "a\";b.png"
        and r.cover.!.content_type == "image/png"
        and r.cover.!.data == "\x00\r\n--X\r\n\xff");
    for n in [0 .. body.len - 5) { // 断在哪都不崩
        if (split_parts(a, kind, body[0..n])) |_| return error.accepted_half else |_| {}
    }
    try #expect_error(error.no_boundary, split_parts(a, "multipart/form-data", body));
}

test "cookie：默认稳妥的那一套；特别的字换成 %xx、读的时候换回来" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    try #expect(fmt.alloc_print(a, $"{&Cookie{ .name = "s", .value = "abc", .max_age = .from_days(1) }}")
        == "s=abc; Max-Age=86400; Path=/; HttpOnly; SameSite=Lax");
    const odd = fmt.alloc_print(
        a, $"{&Cookie{ .name = "t", .value = "a b;小%", .http_only = false, .same_site = .none, .path = "" }}"
    );
    try #expect(odd == "t=a%20b%3B%E5%B0%8F%25; Secure; SameSite=None");
    try #expect(cookie_in(a, "s=abc; t=a%20b%3B%E5%B0%8F%25;u=\"q\"", "t").! == "a b;小%");
    try #expect(cookie_in(a, "s=abc; u=\"q\"", "u").! == "q"
        and cookie_in(a, "s=a+b", "s").! == "a+b"
        and cookie_in(a, "xs=1", "s") == null);
}
