//*
网页的表单和 cookie（server.bsl 的 Request.read_form、read_query、cookie、set_cookie 用它）。

    const f = try req.read_form(struct { name: []const u8, age: ?u8, mail: bool, tags: []const []const u8, photo: ?http.Upload });

两种表单都认：平常的（application/x-www-form-urlencoded）和带文件的（multipart/form-data）。字段照名字对：文字、整数、小数、
枚举的名字、有 parse 的类型（Date、Decimal……）；?T 没填、填了空的是 null；bool 是勾选框，没勾的浏览器根本不发，算 false；
[]const T 收同名的几个。缺了又没有默认值、读不成的，说是哪一个、为什么。
*//

import std.core.collections.{List, RawList};
import std.core.fmt;
import std.core.json;
import std.core.mem;
import std.core.text.ascii;
import std.core.time;
import std.io.{Io, Reader, Writer};

/// 表单里传上来的一个文件（<input type=file>）；东西都在这个请求的内存里。name 是对面说的文件名：只给人看，别拿来当路径。
/// 客户端发文件也用它（Client.send_form）：content_type 不写照扩展名
pub const Upload = struct { name: []const u8, content_type: []const u8 = "", data: []const u8 };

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

/// 带文件的表单（multipart/form-data，RFC 7578）一段一段地读，不用整个放进内存。Request.read_parts 给的
pub const Parts = struct {
    @arena a: mem.Allocator,
    from: Reader,
    edge: []const u8, // "\r\n--分界线"
    buf: []u8, // 里面 [at..end) 是收到了、还没给出去的
    at: usize = 0,
    end: usize = 0,
    limit: u64, // 一共最多收多少，再多是 body_too_large
    got: u64 = 0,
    count: usize = 0,
    here: Part = undefined,
    inside: bool = false, // here 还没读完
    done: bool = false,

    /// content_type 是整个 Content-Type 头；没有分界线是 no_boundary
    pub fn init(@arena a: mem.Allocator, from: Reader, content_type: []const u8, limit: u64) !Parts {
        const edge = param_of(content_type, "boundary") ?? return error.no_boundary;
        if (edge.len == 0 or edge.len > 70) return error.no_boundary;
        var self = Parts{
            .a,
            .from,
            .edge = fmt.alloc_print(a, $"\r\n--{edge}"),
            .buf = mem.alloc(a, u8, 32 * 1024),
            .limit
        };
        self.end = 2; // 第一条线前面没有换行：当有
        self.buf[0] = '\r';
        self.buf[1] = '\n';
        return self;
    }

    /// 下一段；没有了是 null。上一段没读完的跳过去
    pub fn next(self: *Parts) !?*Part {
        if (self.count == 0) {
            try self.need(self.edge.len);
            if (!self.buf[0..self.end].starts_with(self.edge)) return error.bad_multipart;
            self.at = self.edge.len;
        } else {
            var skip: [4096]u8 = undefined;
            while (self.inside) { if (try self.take(&skip) == 0) break; }
        }
        if (self.done) return null;
        if (self.count == most_fields) return error.too_many_fields;
        self.count += 1;
        try self.need(2);
        if (self.buf[self.at..self.end].starts_with("--")) { // 最后一条线
            self.done = true;
            return null;
        }
        // 线后面可以有空格；头到空行为止，放得进缓冲
        while (self.buf[self.at..self.end].index_of("\r\n\r\n") == null) {
            if (self.end - self.at > 8192) return error.bad_multipart;
            if (!try self.more()) return error.bad_multipart;
        }
        const n = self.buf[self.at..self.end].index_of("\r\n\r\n").!;
        const head = mem.dupe(self.a, u8, self.buf[self.at .. self.at + n]);
        self.at += n + 2; // 留着后一个换行：空的一段，它就是分界线的开头
        var name: ?[]const u8 = null;
        self.here = .{ .name = "", .file_name = null, .content_type = "application/octet-stream", .all = self };
        var lines = head.split("\r\n");
        while (lines.next()) |line| {
            const h = line.split_once(":") ?? continue;
            const v = h.tail.trim();
            if (ascii.eql_ignore_case(h.head, "content-disposition")) {
                name = param_of(v, "name");
                if (param_of(v, "filename")) |f| self.here.file_name = unescape(self.a, f, false);
            } else if (ascii.eql_ignore_case(h.head, "content-type")) self.here.content_type = v;
        }
        self.here.name = unescape(self.a, name ?? return error.bad_multipart, false); // 浏览器把 " 和换行写成 %22、%0A
        self.inside = true;
        // 里面是空的：换行直接接着分界线
        try self.need(self.edge.len);
        if (self.buf[self.at..self.end].starts_with(self.edge)) {
            self.at += self.edge.len;
            self.inside = false;
        } else self.at += 2;
        return &self.here;
    }

    // 这一段的一截；到头了是 0
    fn take(self: *Parts, out: []u8) !usize {
        if (!self.inside or out.len == 0) return 0;
        while (true) {
            const have = self.buf[self.at..self.end];
            if (have.index_of(self.edge)) |n| {
                const some = #min(n, out.len);
                mem.copy(out[0..some], have[0..some]);
                self.at += some;
                if (some != 0) return some;
                self.at += self.edge.len;
                self.inside = false;
                return 0;
            }
            const sure = have.len -| (self.edge.len - 1); // 后面这几个字节也许是分界线的开头
            if (sure != 0) {
                const some = #min(sure, out.len);
                mem.copy(out[0..some], have[0..some]);
                self.at += some;
                return some;
            }
            if (!try self.more()) return error.bad_multipart; // 没到分界线就断了
        }
    }

    // 至少还有 n 个字节没给出去
    fn need(self: *Parts, n: usize) !void {
        while (self.end - self.at < n) { if (!try self.more()) return error.bad_multipart; }
    }

    // 再收一些；对面说完了是 false
    fn more(self: *Parts) !bool {
        if (self.at != 0) {
            mem.copy_forwards(self.buf[0 .. self.end - self.at], self.buf[self.at..self.end]);
            self.end -= self.at;
            self.at = 0;
        }
        const n = try self.from.read(self.buf[self.end..]);
        self.got += n as u64;
        if (self.got > self.limit) return error.body_too_large;
        self.end += n;
        return n != 0;
    }
};

/// 表单里的一段：一个字段，或者一个文件。只到下一次 parts.next() 为止
pub const Part = struct {
    name: []const u8,
    file_name: ?[]const u8, // 是文件才有；没选文件的是空的
    content_type: []const u8,
    all: *Parts,

    pub fn read(self: *Part, out: []u8) !usize { return self.all.take(out); }

    pub fn reader(self: *Part) Reader { return self as Reader; }

    /// 剩下的全读进来，超过 limit 是 body_too_large
    pub fn read_all(self: *Part, a: mem.Allocator, limit: usize = 1 << 20) ![]u8 {
        var out = List(u8).init(a);
        errdefer out.deinit();
        var some: [4096]u8 = undefined;
        while (true) {
            const n = try self.read(&some);
            if (n == 0) return out.to_owned_slice();
            if (out.items.len + n > limit) return error.body_too_large;
            out.append_slice(some[0..n]);
        }
    }

    /// 存成 path 这个文件，给出多大。写到一半断了的删掉。path 自己定：file_name 是对面随便写的
    @also_called("save_as", "write_to", "store", "save_file")
    pub fn save(self: *Part, fs: Io, path: []const u8) !u64 {
        const f = try fs.create(path);
        errdefer fs.delete(path) catch {};
        defer f.close(fs);
        const buf = mem.alloc(self.all.a, u8, 64 * 1024);
        var size: u64 = 0;
        while (true) {
            const n = try self.read(buf);
            if (n == 0) return size;
            try f.write_all(fs, buf[0..n]);
            size += n as u64;
        }
    }
};

// 一段段都收进内存（read_form 用）
fn collect(parts: *Parts) ![]const Field {
    var out = List(Field).init(parts.a);
    while (try parts.next()) |p| {
        const name = p.name;
        const file = p.file_name;
        const kind = p.content_type;
        const data = try p.read_all(parts.a, parts.limit as usize);
        // 没选文件的那一格也发过来：名字是空的、没有内容
        if (file) |f| {
            if (f.len != 0 or data.len != 0)
                out.push(.{ .name, .value = "", .file = .{ .name = f, .content_type = kind, .data } });
        }
        else out.push(.{ .name, .value = data });
    }
    return out.items;
}

/// 带文件的表单整个收进内存：content_type 是整个 Content-Type 头，一共不超过 limit
pub fn split_parts(@arena a: mem.Allocator, content_type: []const u8, from: Reader, limit: u64) ![]const Field {
    var parts = try Parts.init(a, from, content_type, limit);
    return collect(&parts);
}

// 'form-data; name="a"; filename="b.txt"' 里叫 key 的那一段，去掉引号
pub fn param_of(s: []const u8, key: []const u8) ?[]const u8 {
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
            for *x in fields { if (x.name == json.outer_name(f.name)) some.push(try one(#elem(F), a, x, why)); }
            #field(out, f.name) = some.items;
            continue;
        }
        if (find(fields, json.outer_name(f.name))) |x| {
            #field(out, f.name) = try one(F, a, x, why);
        } else if (comptime #has_default(T, f.name)) {
            #field(out, f.name) = f.default;
        } else if (comptime #type_kind(F) == .optional) {
            #field(out, f.name) = null;
        } else if (comptime F == bool) {
            #field(out, f.name) = false;
        } else {
            why.* = fmt.alloc_print(a, $"'{json.outer_name(f.name)}' is missing");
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
    const r = try fill(Up, a, try whole(a, kind, body, 4096), &why);
    try #expect(r.title == "第一行\r\n第二行"
        and r.extra == null
        and r.pages.len == 2
        and r.pages[0].data == "one"
        and r.pages[1].data == "");
    try #expect(r.cover.!.name == "a\";b.png"
        and r.cover.!.content_type == "image/png"
        and r.cover.!.data == "\x00\r\n--X\r\n\xff");
    for n in [0 .. body.len - 5) { // 断在哪都不崩
        if (whole(a, kind, body[0..n], 4096)) |_| return error.accepted_half else |_| {}
    }
    try #expect_error(error.no_boundary, whole(a, "multipart/form-data", body, 4096));
    try #expect_error(error.body_too_large, whole(a, kind, body, 100));
    var one_by_one = Drip{ .rest = body }; // 一次来一个字节也一样
    const again = try fill(Up, a, try split_parts(a, kind, one_by_one.reader(), 4096), &why);
    try #expect(again.cover.!.data == r.cover.!.data and again.pages.len == 2 and again.title == r.title);
}

test fn whole(@arena a: mem.Allocator, kind: []const u8, body: []const u8, limit: u64) ![]const Field {
    var all = Drip{ .rest = body, .most = body.len + 1 };
    return split_parts(a, kind, all.reader(), limit);
}

test const Drip = struct {
    rest: []const u8, most: usize = 1,

    pub fn read(self: *Drip, out: []u8) !usize {
        const n = #min(#min(self.most, out.len), self.rest.len);
        mem.copy(out[0..n], self.rest[0..n]);
        self.rest = self.rest[n..];
        return n;
    }

    fn reader(self: *Drip) Reader { return self as Reader; }
};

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

fuzz "表单：任意字节不崩，一次来多少都一样" |data| {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    _ = split_pairs(a, data) catch &.{};
    _ = cookie_in(a, data, "a");
    const kind = "multipart/form-data; boundary=b";
    const all = whole(a, kind, data, 1 << 20) catch return;
    var drip = Drip{ .rest = data, .most = 3 };
    const bits = try split_parts(a, kind, drip.reader(), 1 << 20);
    try #expect(all.len == bits.len);
    for x, y in all, bits {
        try #expect(x.name == y.name and x.value == y.value and (x.file == null) == (y.file == null));
    }
}
