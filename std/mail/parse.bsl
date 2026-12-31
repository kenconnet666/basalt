// 读信：头、一层套一层的正文（MIME，RFC 2045 / 2046）、附件、mbox
import std.core.collections.{List};
import std.core.mem;
import std.core.text;
import std.core.text.ascii;
import std.core.text.charset;
import std.core.time.{DateTime};
import std.html;
import .address.{Address, addresses, parse_date};
import .words.{decode_words, from_base64, from_quoted, param};

/// 一个头：值是原样的（折成几行的接成了一行，=?…?= 没解开；要解开的用 Part.text_of）
pub const Header = struct { name: []const u8, value: []const u8 };

/// 信的一块：整封信是一块，multipart 的里面又是几块
pub const Part = struct {
    @arena a: mem.Allocator, // 整封信的区域
    headers: []const Header = &.{},
    kind: []const u8 = "text/plain", // 小写的 Content-Type，不带参数
    name: []const u8 = "", // 文件名：Content-Disposition 的 filename，没有就看 Content-Type 的 name
    attached: bool = false, // 写明了是附件（Content-Disposition: attachment）
    id: []const u8 = "", // Content-ID，去了尖括号：网页里的图写 src="cid:…"
    data: []const u8 = "", // 内容，base64、quoted-printable 已经解开；multipart 的是空的
    parts: []const Part = &.{},

    /// 叫 name 的头（不分大小写），原样；没有是 null，有几个的给头一个
    pub fn header(self: *const Part, name: []const u8) ?[]const u8 {
        for h in self.headers { if (ascii.eql_ignore_case(h.name, name)) return h.value; }
        return null;
    }

    /// 叫 name 的头，=?…?= 解开、转成 UTF-8；没有是空的
    pub fn text_of(self: *const Part, name: []const u8) []const u8 {
        return decode_words(self.a, self.header(name) ?? return "");
    }

    /// 内容当文字，转成 UTF-8（照 charset，没写、写错的照内容猜）、换行都是 \n
    pub fn text(self: *const Part) []const u8 {
        const said = param(self.a, self.header("content-type") ?? "", "charset");
        const from = if (said) |x| charset.Charset.from_name(x) else null;
        // 写着 us-ascii、iso-8859-1 实际是别的：老软件的默认值，信不得；字节是合法的 UTF-8 就按它
        const right = text.first_invalid(self.data) == null
            and from != .iso_2022_jp
            and from != .utf_16le
            and from != .utf_16be;
        const s = if (right) self.data else charset.decode(self.a, self.data, from ?? charset.guess(self.data));
        return if (s.contains("\r")) s.replace(self.a, "\r\n", "\n") else s;
    }
};

/// 一封信
pub const Message = struct {
    arena: *mem.Arena, // 解出来的都在它里面
    root: Part,
    subject: []const u8 = "",
    from: Address = .{ .email = "" }, // 没写的话 email 是空的
    to: []const Address = &.{},
    cc: []const Address = &.{},
    reply_to: []const Address = &.{},
    date: ?DateTime = null,
    id: []const u8 = "", // Message-ID，去了尖括号

    @arena
    pub fn deinit(self: *Message) void {
        const a = self.arena.backing;
        self.arena.deinit();
        mem.destroy(a, self.arena);
    }

    /// 给人看的正文：有纯文字的是它，只有网页的取网页里看得到的字（段落分行）；都没有是空的
    @also_called("content", "get_body", "readable", "plain", "message")
    pub fn body(self: *const Message) []const u8 {
        if (self.text()) |s| if (s.trim().len != 0) return s;
        const a = self.root.a;
        return html.parse(a, self.html() ?? return "").inner_text(a);
    }

    /// 纯文字的正文；没有是 null（只有网页的信）
    pub fn text(self: *const Message) ?[]const u8 { return if (find(&self.root, "text/plain")) |p| p.text() else null; }

    /// 网页的正文；没有是 null
    pub fn html(self: *const Message) ?[]const u8 { return if (find(&self.root, "text/html")) |p| p.text() else null; }

    /// 附件：写明了是附件的、有文件名的；网页里嵌着的图（id 不空）也在里面
    pub fn attachments(self: *const Message) []const *const Part {
        var out = List(*const Part).init(self.root.a);
        gather(&self.root, &out);
        return out.to_owned_slice();
    }

    /// 叫 name 的头，解开了的；没有是空的
    pub fn header(self: *const Message, name: []const u8) []const u8 { return self.root.text_of(name); }
};

fn find(p: *const Part, kind: []const u8) ?*const Part {
    if (p.kind == kind and !p.attached) return p;
    if (p.kind == "message/rfc822") return null; // 转发来的那封不是这封的正文
    for *x in p.parts { if (find(x, kind)) |y| return y; }
    return null;
}

fn gather(p: *const Part, out: *List(*const Part)) void {
    if (p.attached or p.kind == "message/rfc822" or (p.name.len != 0 and p.parts.len == 0)) { out.push(p); return; }
    for *x in p.parts { gather(x, out); }
}

/// 读一封信。一个头也没有的是 error.not_mail；别的写得不对的能认多少认多少
pub fn parse(a: mem.Allocator, bytes: []const u8) !Message {
    const arena = mem.create(a, mem.Arena);
    arena.* = mem.Arena.init(a);
    errdefer { arena.deinit(); mem.destroy(a, arena); }
    const in = arena.allocator();
    // mbox 里取出来的，头一行是 "From 谁 什么时候"
    const s = if (bytes.starts_with("From ")) bytes.after("\n") else bytes;
    const root = part(in, s, "text/plain", 0);
    if (root.headers.len == 0) return error.not_mail;
    var m = Message{ .arena, .root };
    m.subject = root.text_of("subject");
    const from = addresses(in, root.header("from") ?? root.header("sender") ?? "");
    if (from.len != 0) m.from = from[0];
    m.to = people(in, &root, "to");
    m.cc = people(in, &root, "cc");
    m.reply_to = people(in, &root, "reply-to");
    m.date = parse_date(root.header("date") ?? "");
    m.id = bare(root.header("message-id") ?? "");
    return m;
}

// 同名的头有几个的接在一起（规矩说只能一个，真有写好几个 To 的）
fn people(a: mem.Allocator, root: *const Part, name: []const u8) []const Address {
    var out = List(Address).init(a);
    for h in root.headers { if (ascii.eql_ignore_case(h.name, name)) out.append_slice(addresses(a, h.value)); }
    return out.to_owned_slice();
}

fn bare(s: []const u8) []const u8 { return s.trim(" \t<>"); }

const deepest = 50; // 套几层：真的信三四层，再多是来捣乱的

fn part(a: mem.Allocator, s: []const u8, usual: []const u8, deep: u32) Part {
    var p = Part{ .a };
    var headers = List(Header).init(a);
    const body = s[read_headers(a, s, &headers)..];
    p.headers = headers.to_owned_slice();
    const said = p.header("content-type") ?? usual;
    const kind = said.before(";").trim();
    p.kind = if (kind.contains("/")) kind.to_lower_ascii(a) else usual;
    const place = p.header("content-disposition") ?? "";
    p.attached = ascii.eql_ignore_case(place.before(";").trim(), "attachment");
    p.name = param(a, place, "filename") ?? param(a, said, "name") ?? "";
    p.id = bare(p.header("content-id") ?? "");
    if (p.kind.starts_with("multipart/") and deep < deepest) if (param(a, said, "boundary")) |edge| {
        // 一份摘要（digest）里的每块不写类型的话是一封信
        const usual_in = if (p.kind == "multipart/digest") "message/rfc822" else "text/plain";
        if (pieces(a, body, edge, usual_in, deep)) |xs| { p.parts = xs; return p; }
        p.kind = "text/plain"; // 一条分界线也没有：当文字看
    }
    p.data = unwrapped(a, body, p.header("content-transfer-encoding") ?? "");
    if (p.kind == "message/rfc822" and deep < deepest) {
        const inner = mem.alloc(a, Part, 1);
        inner[0] = part(a, p.data, "text/plain", deep + 1);
        p.parts = inner;
    }
    return p;
}

fn unwrapped(a: mem.Allocator, body: []const u8, how: []const u8) []const u8 {
    const h = how.before(";").trim();
    if (ascii.eql_ignore_case(h, "base64")) return from_base64(a, body);
    if (ascii.eql_ignore_case(h, "quoted-printable")) return from_quoted(a, body);
    return body;
}

// 头一直到空行；返回正文从哪起
fn read_headers(a: mem.Allocator, s: []const u8, out: *List(Header)) usize {
    var at: usize = 0;
    while (at < s.len) {
        var end = line_end(s, at);
        const line = s[at..end].trim_end("\r\n");
        if (line.len == 0) return end;
        const colon = line.index_of_byte(':') ?? 0;
        const name = line[0..colon];
        if (colon == 0 or name.trim_end().contains(" ")) return if (out.items.len == 0) 0 else at; // 不是头：正文没隔空行就开始了
        // 下一行以空白开头的是接着这一行的
        const from = at + colon + 1;
        var folded = false;
        while (end < s.len and s[end] in .{ ' ', '\t' }) {
            const next = line_end(s, end);
            if (s[end..next].trim().len == 0) break; // 只有空白的一行：当空行
            folded = true;
            end = next;
        }
        const raw = s[from..end].trim();
        out.push(.{ .name = name.trim(), .value = if (folded) unfolded(a, raw) else raw });
        at = end;
    }
    return at;
}

fn unfolded(a: mem.Allocator, s: []const u8) []const u8 {
    var out = List(u8).init_capacity(a, s.len);
    for c in s { if (c not in .{ '\r', '\n' }) out.push(c); }
    return out.to_owned_slice();
}

// 这一行（连换行）到哪完
fn line_end(s: []const u8, at: usize) usize {
    return if (s[at..].index_of_byte('\n')) |n| at + n + 1 else s.len;
}

// 照分界线切开，一条也没有是 null。没有收尾的那条的，最后一块到底
fn pieces(a: mem.Allocator, s: []const u8, edge: []const u8, usual: []const u8, deep: u32) ?[]const Part {
    var out = List(Part).init(a);
    var from: ?usize = null;
    var any = false;
    var at: usize = 0;
    while (at < s.len) {
        const end = line_end(s, at);
        const line = s[at..end].trim_end();
        if (line.starts_with("--") and line[2..].starts_with(edge)) {
            const rest = line[2 + edge.len ..];
            if (rest.len == 0 or rest == "--") {
                any = true;
                if (from) |f| if (f != at) out.push(part(a, before_edge(s[f..at]), usual, deep + 1));
                from = if (rest.len == 0) end else null;
                if (rest.len != 0) break;
            }
        }
        at = end;
    }
    if (from) |f| if (f < s.len) out.push(part(a, s[f..], usual, deep + 1));
    return if (any) out.to_owned_slice() else null;
}

// 分界线前面那个换行是分界线的
fn before_edge(s: []const u8) []const u8 {
    const x = s.strip_suffix("\n") ?? return s;
    return x.strip_suffix("\r") ?? x;
}

// ---------------------------------------------------------------- mbox

/// 一个文件里许多封信（Thunderbird、mutt、Google 导出的）：每封前面一行 "From …"
pub fn mbox(bytes: []const u8) Mbox { return .{ .rest = bytes }; }

pub const Mbox = struct {
    rest: []const u8,

    /// 下一封的原样（交给 mail.parse）；没有了是 null
    pub fn next(self: *Mbox) ?[]const u8 {
        const s = self.rest.trim_start("\r\n");
        if (s.len == 0) return null;
        var at = line_end(s, 0);
        while (at < s.len) {
            // 空行后面的 "From " 才是下一封：正文里也会有以 From 开头的行
            if (s[at..].starts_with("From ") and (s[0..at].ends_with("\n\n") or s[0..at].ends_with("\n\r\n"))) break;
            at = line_end(s, at);
        }
        self.rest = s[at..];
        return s[0..at];
    }
};

// ---------------------------------------------------------------- 测试

import std.core.testing;

const sample =
    \\From: =?gb2312?B?0KHVvg==?= <noreply@example.com>
    \\To: a@x.com
    \\Subject: =?utf-8?B?6LSm5Y2V?=
    \\ for December
    \\Date: Thu, 31 Dec 2026 09:30:00 +0800
    \\Message-ID: <1@example.com>
    \\Content-Type: multipart/mixed; boundary="b1"
    \\
    \\这一段给不认识 MIME 的软件看
    \\--b1
    \\Content-Type: multipart/alternative; boundary=b2
    \\
    \\--b2
    \\Content-Type: text/plain; charset=utf-8
    \\Content-Transfer-Encoding: base64
    \\
    \\5L2g5aW9Cg==
    \\--b2
    \\Content-Type: text/html; charset=utf-8
    \\Content-Transfer-Encoding: quoted-printable
    \\
    \\<p style=3D"x">=E4=BD=A0=E5=A5=BD</p>
    \\--b2--
    \\--b1
    \\Content-Disposition: attachment; filename="a.txt"
    \\
    \\--b2 is not mine
    \\--b1x
    \\--b1
    \\Content-Type: message/rfc822
    \\
    \\Subject: inner
    \\
    \\not the body of the outer one
    \\--b1--
    \\后面的不算
;

test "一封有网页、附件、转发的信；CRLF 的一样" {
    const a = testing.allocator();
    const crlf = sample.replace(a, "\n", "\r\n");
    defer mem.free(a, crlf);
    for bytes in [_][]const u8{ sample, crlf } {
        var m = try parse(a, bytes);
        defer m.deinit();
        try #expect(m.subject == "账单 for December"
            and m.from.name == "小站"
            and m.from.email == "noreply@example.com"
            and m.id == "1@example.com");
        try #expect(m.date.!.to_unix() == 1798680600 and m.to.len == 1 and m.cc.len == 0);
        try #expect(m.text().! == "你好\n" and m.html().! == "<p style=\"x\">你好</p>");
        const fs = m.attachments();
        try #expect(fs.len == 2
            and fs[0].name == "a.txt"
            and fs[0].text() == "--b2 is not mine\n--b1x"
            and fs[1].kind == "message/rfc822");
        try #expect(fs[1].parts[0].text_of("subject") == "inner");
    }
}

test "写得不好的：没有收尾的、写错编码的、没有头的、只有头的" {
    const a = testing.allocator();
    var cut = try parse(a, "Content-Type: multipart/mixed; boundary=x\n\n--x\n\nfirst\n--x\n\nsecond");
    defer cut.deinit();
    try #expect(cut.root.parts.len == 2 and cut.root.parts[1].data == "second");
    var lying = try parse(a, "Subject: x\nContent-Type: text/plain; charset=us-ascii\n\n你好");
    defer lying.deinit();
    try #expect(lying.text().! == "你好");
    var none = try parse(a, "Subject: x\nContent-Type: multipart/mixed\nthis isn't a header\nbody");
    defer none.deinit();
    try #expect(none.root.data == "this isn't a header\nbody");
    var only = try parse(a, "Subject: x");
    defer only.deinit();
    try #expect(only.subject == "x" and only.text().! == "" and only.from.email == "");
    try #expect_error(error.not_mail, parse(a, "hello there\n"));
    try #expect_error(error.not_mail, parse(a, ""));
}

test "mbox：空行后面的 From 才是下一封" {
    var box = mbox("From a@x Thu Dec 31\nSubject: 1\n\nhi\nFrom here on\n\nFrom b@x Thu Dec 31\nSubject: 2\n\nyo\n");
    var n: usize = 0;
    while (box.next()) |one| {
        n += 1;
        var m = try parse(testing.allocator(), one);
        defer m.deinit();
        try #expect(m.subject == if (n == 1) "1" else "2");
        if (n == 1) try #expect(m.text().!.contains("From here on"));
    }
    try #expect(n == 2);
}

fuzz "读信：任意字节不崩，字都是合法的 UTF-8" |data| {
    var m = parse(testing.allocator(), data) catch return;
    defer m.deinit();
    try #expect(text.first_invalid(m.subject) == null
        and text.first_invalid(m.text() ?? "") == null
        and text.first_invalid(m.html() ?? "") == null);
    for f in m.attachments() { try #expect(text.first_invalid(f.name) == null); }
    for x in m.to { try #expect(text.first_invalid(x.name) == null); }
    var box = mbox(data);
    while (box.next()) |one| { try #expect(one.len != 0); }
}

test "body：有纯文字的是它；只有网页的取看得到的字" {
    const a = testing.allocator();
    for t in [_].{ []const u8, []const u8 }{
        .{
            "Content-Type: text/html; charset=utf-8\n\n<style>p{}</style><p>你好 &amp; 再见</p><p>第二段</p>",
            "你好 & 再见\n\n第二段"
        },
        .{ "Content-Type: text/plain\n\nhi\n", "hi\n" }, .{ "Subject: x\n\n", "" }
    } {
        var m = try parse(a, t.0);
        defer m.deinit();
        try #expect(m.body() == t.1);
    }
}
