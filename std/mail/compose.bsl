// 写信：Draft → 一封按规矩写好的信（RFC 5322、MIME）。全部编成 ASCII，路上经过多老的服务器都不坏
import std.core.collections.{List};
import std.core.base64;
import std.core.fmt;
import std.core.mem;
import std.core.time.{DateTime};
import std.crypto;
import std.http.{mime_type};
import .address.{Address};
import .parse.{Header};

pub const Attachment = struct {
    name: []const u8,
    data: []const u8,
    content_type: []const u8 = "", // 不写照文件名认
    id: []const u8 = "", // 嵌在网页正文里的图：给一个名字，html 里写 <img src="cid:名字">
};

/// 要发的一封信。地址写 "zhang@example.com" 或者 "张三 <zhang@example.com>"
pub const Draft = struct {
    from: []const u8,
    to: []const []const u8 = &.{},
    cc: []const []const u8 = &.{},
    bcc: []const []const u8 = &.{}, // 密送：发给他们，信里不写
    reply_to: []const u8 = "",
    subject: []const u8 = "",
    text: []const u8 = "", // 纯文字和网页都给的，看信的软件挑一样
    html: []const u8 = "",
    attachments: []const Attachment = &.{},
    headers: []const Header = &.{}, // 别的头：In-Reply-To、List-Unsubscribe
    date: ?DateTime = null, // 不写是现在
    id: []const u8 = "", // Message-ID（不带尖括号）；不写造一个

    /// 写成一封信的原样（.eml 就是它）。标题、名字里夹着换行的是 error.bad_header（有人想塞别的头进来），地址不像地址是 error.bad_address
    pub fn to_text(self: *const Draft, a: mem.Allocator) ![]u8 {
        var arena = mem.Arena.init(a);
        defer arena.deinit();
        const t = arena.allocator();
        var out = List(u8).init(a);
        errdefer out.deinit();
        var w = Out{ .a = t, .out = &out };
        const from = Address.parse(t, self.from) ?? return wrong(error.bad_address, self.from);
        try w.people("From", &.{self.from});
        try w.people("To", self.to);
        try w.people("Cc", self.cc);
        if (self.reply_to.len != 0) try w.people("Reply-To", &.{self.reply_to});
        if (self.subject.len != 0) try w.words("Subject", self.subject);
        try w.line("Date", fmt.alloc_print(t, $"{self.date ?? DateTime.now_local():EEE, dd MMM yyyy HH:mm:ss Z}"));
        try w.line(
            "Message-ID",
            if (self.id.len != 0) fmt.alloc_print(t, $"<{self.id}>")
                else fmt.alloc_print(t, $"<{token(t)}@{from.email.after("@")}>")
        );
        for h in self.headers { try w.words(h.name, h.value); }
        try w.line("MIME-Version", "1.0");

        // 从外到里：附件和正文并排（mixed），文字和网页二选一（alternative），网页和它嵌的图是一起的（related）
        var loose: usize = 0;
        for f in self.attachments { if (f.id.len == 0 or self.html.len == 0) loose += 1; }
        const inlined = self.attachments.len - loose;
        const mixed = if (loose != 0) w.open("multipart/mixed") else "";
        const both = self.html.len != 0 and self.text.len != 0;
        if (loose != 0) w.edge(mixed);
        const either = if (both) w.open("multipart/alternative") else "";
        if (both) w.edge(either);
        if (self.html.len == 0 or both) w.body("text/plain", self.text);
        if (both) w.edge(either);
        if (self.html.len != 0) {
            const related = if (inlined != 0) w.open("multipart/related") else "";
            if (inlined != 0) w.edge(related);
            w.body("text/html", self.html);
            if (inlined != 0) {
                for *f in self.attachments { if (f.id.len != 0) { w.edge(related); try w.file(f, true); } }
                w.close(related);
            }
        }
        if (both) w.close(either);
        if (loose != 0) {
            for *f in self.attachments {
                if (f.id.len == 0 or self.html.len == 0) { w.edge(mixed); try w.file(f, false); }
            }
            w.close(mixed);
        }
        return out.to_owned_slice();
    }
};

extern fn bs_error_about(text: [*]const u8, n: usize) void; // std.diag 的 error_about

fn wrong(e: anyerror, what: []const u8) anyerror {
    bs_error_about(what.ptr, what.len);
    return e;
}

/// 全世界不会重的一截
fn token(@arena a: mem.Allocator) []const u8 {
    var raw: [16]u8 = undefined;
    crypto.random_bytes(&raw);
    return fmt.alloc_print(a, $"{raw[0..]:x}");
}

fn plain(s: []const u8) bool {
    for c in s { if (c < 0x20 or c > 0x7e) return false; }
    return true;
}

const Out = struct {
    @arena a: mem.Allocator,
    out: *List(u8),
    nested: bool = false, // 在 multipart 里：分界线前面那个换行不算内容的

    // 不用再编的头
    fn line(self: *Out, name: []const u8, value: []const u8) !void {
        if (value.index_of_any("\r\n\x00") != null or name.index_of_any(":\r\n\x00 ") != null or name.len == 0)
            return wrong(error.bad_header, name);
        self.out.append_slice(name);
        self.out.append_slice(": ");
        self.out.append_slice(value);
        self.out.append_slice("\r\n");
    }

    // 随便什么字的头：不是 ASCII 的写成 =?UTF-8?B?…?=，长的折行
    fn words(self: *Out, name: []const u8, value: []const u8) !void {
        var one = List(u8).init(self.a);
        if (value.index_of_any("\r\n\x00") != null) return wrong(error.bad_header, name);
        if (plain(value)) fold(&one, value, name.len + 2) else coded(&one, value, name.len + 2);
        try self.folded(name, one.items);
    }

    // 已经折好的（换行是 CRLF 加空格）
    fn folded(self: *Out, name: []const u8, value: []const u8) !void {
        if (name.len == 0 or name.index_of_any(":\r\n\x00 ") != null) return wrong(error.bad_header, name);
        self.out.append_slice(name);
        self.out.append_slice(": ");
        self.out.append_slice(value);
        self.out.append_slice("\r\n");
    }

    fn people(self: *Out, name: []const u8, who: []const []const u8) !void {
        if (who.len == 0) return;
        var one = List(u8).init(self.a);
        for s, i in who, [0..) {
            const x = Address.parse(self.a, s) ?? return wrong(error.bad_address, s);
            if (!plain(x.email) or x.email.contains(" ") or s.index_of_any("\r\n") != null)
                return wrong(error.bad_address, s);
            if (i != 0) one.append_slice(",\r\n ");
            if (x.name.len == 0) { one.append_slice(x.email); continue; }
            if (!plain(x.name)) coded(&one, x.name, if (i == 0) name.len + 2 else 1)
            else if (x.name.index_of_any("()<>[]:;@\\,.\"") == null) one.append_slice(x.name)
            else {
                one.push('"');
                for c in x.name { if (c in .{ '"', '\\' }) one.push('\\'); one.push(c); }
                one.push('"');
            }
            one.print($" <{x.email}>");
        }
        try self.folded(name, one.items);
    }

    // 起一个 multipart，给出分界线
    fn open(self: *Out, kind: []const u8) []const u8 {
        self.nested = true;
        const edge = fmt.alloc_print(self.a, $"=_{token(self.a)}");
        self.out.print($"Content-Type: {kind};\r\n boundary=\"{edge}\"\r\n\r\n");
        return edge;
    }

    fn edge(self: *Out, e: []const u8) void { self.out.print($"--{e}\r\n"); }

    fn close(self: *Out, e: []const u8) void { self.out.print($"--{e}--\r\n"); }

    // 正文：换行统一成 CRLF，ASCII 的短行照写，别的编一下
    fn body(self: *Out, kind: []const u8, s: []const u8) void {
        var t = List(u8).init(self.a);
        var longest: usize = 0;
        var run: usize = 0;
        var odd: usize = 0; // 不是 ASCII 的
        for c, i in s, [0..) {
            if (c == '\r' and i + 1 < s.len and s[i + 1] == '\n') continue;
            if (c in .{ '\n', '\r' }) { t.append_slice("\r\n"); run = 0; continue; }
            t.push(c);
            run += 1;
            longest = #max(longest, run);
            if (c >= 0x80 or (c < 0x20 and c != '\t')) odd += 1;
        }
        const how = if (odd == 0 and longest <= 900) "7bit"
            else if (odd * 6 < t.items.len) "quoted-printable"
            else "base64";
        self.out.print($"Content-Type: {kind}; charset=utf-8\r\nContent-Transfer-Encoding: {how}\r\n\r\n");
        if (how == "base64") return lines64(self.out, t.items);
        if (how == "7bit") self.out.append_slice(t.items) else quoted(self.out, t.items);
        if (self.nested or !t.items.ends_with("\r\n")) self.out.append_slice("\r\n");
    }

    fn file(self: *Out, f: *const Attachment, inside: bool) !void {
        if (f.name.index_of_any("\r\n\x00") != null or f.id.index_of_any("\r\n\x00<>") != null)
            return wrong(error.bad_header, f.name);
        const kind = if (f.content_type.len != 0) f.content_type else mime_type(f.name);
        const how = if (inside) "inline" else "attachment";
        try self.line("Content-Type", kind);
        if (f.id.len != 0) try self.line("Content-ID", fmt.alloc_print(self.a, $"<{f.id}>"));
        // 文件名写两遍：filename* 是规矩里的，=?…?= 那种是老的 Outlook、一些网页邮箱才认的
        var name = List(u8).init(self.a);
        if (plain(f.name)) {
            for c in f.name { if (c in .{ '"', '\\' }) name.push('\\'); name.push(c); }
        } else coded(&name, f.name, 12);
        self.out.print($"Content-Disposition: {how};\r\n filename=\"{name.items}\"");
        if (!plain(f.name)) {
            // 一行放不下的切成几段：filename*0*=…、filename*1*=…
            var n: usize = 0;
            var i: usize = 0;
            while (i < f.name.len) : (n += 1) {
                self.out.print($";\r\n filename*{n}*=");
                if (n == 0) self.out.append_slice("UTF-8''");
                var room: usize = 54;
                while (i < f.name.len and room >= 3) : (i += 1) {
                    const c = f.name[i];
                    const safe = c in ['a'..'z'] or c in ['A'..'Z'] or c in ['0'..'9'] or c in .{ '.', '-', '_' };
                    if (safe) { self.out.push(c); room -= 1; } else { self.out.print($"%{c:02X}"); room -= 3; }
                }
            }
        }
        self.out.append_slice("\r\nContent-Transfer-Encoding: base64\r\n\r\n");
        lines64(self.out, f.data);
    }
};

// ASCII 的：第 78 列以前找个空格折
fn fold(out: *List(u8), s: []const u8, start: usize) void {
    var col = start;
    var it = s.split(" ");
    var first = true;
    while (it.next()) |word| {
        if (!first) {
            if (col + 1 + word.len > 78 and word.len != 0) { out.append_slice("\r\n"); col = 0; }
            out.push(' ');
            col += 1;
        }
        first = false;
        out.append_slice(word);
        col += word.len;
    }
}

// 不是 ASCII 的：切成一截截 =?UTF-8?B?…?=，每截不到 75 个字、不切开一个汉字
fn coded(out: *List(u8), s: []const u8, start: usize) void {
    var i: usize = 0;
    var col = start;
    while (i < s.len) {
        const room = #max(4, (76 -| col -| 12) / 4 * 3);
        var to = #min(s.len, i + #min(room, 45));
        while (to < s.len and s[to] & 0xc0 == 0x80 and to > i + 1) { to -= 1; }
        var buf: [96]u8 = undefined;
        if (i != 0) out.append_slice("\r\n ");
        out.print($"=?UTF-8?B?{base64.encode(&buf, s[i..to])}?=");
        i = to;
        col = 1;
    }
}

fn lines64(out: *List(u8), data: []const u8) void {
    var buf: [80]u8 = undefined;
    var i: usize = 0;
    while (i < data.len) : (i += 57) {
        out.append_slice(base64.encode(&buf, data[i..#min(i + 57, data.len)]));
        out.append_slice("\r\n");
    }
}

// quoted-printable：一行 76 个字以内
fn quoted(out: *List(u8), s: []const u8) void {
    var col: usize = 0;
    for c, i in s, [0..) {
        if (c == '\r') continue;
        if (c == '\n') { out.append_slice("\r\n"); col = 0; continue; }
        const last = i + 1 == s.len or s[i + 1] == '\r'; // 行尾的空白会被路上去掉
        const keep = (c > 0x20 and c < 0x7f and c != '=') or (c in .{ ' ', '\t' } and !last);
        if (col + (if (keep) 1 else 3) > 75) { out.append_slice("=\r\n"); col = 0; }
        if (keep) { out.push(c); col += 1; } else { out.print($"={c:02X}"); col += 3; }
    }
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import .parse.{parse};

test "写出来的自己读得回来：名字、标题、两种正文、附件、嵌的图；全是 ASCII、一行不超过 80" {
    const a = testing.allocator();
    const long = "会议改到周四下午三点，请各位准时参加，附件里是上个月的报表和预算表格。 The quick brown fox jumps over the lazy dog.";
    const d = Draft{
        .from = "小站 <noreply@example.com>",
        .to = &.{ "\"Last, F\" <l@x.com>", "b@x.com" },
        .bcc = &.{"secret@x.com"},
        .reply_to = "help@x.com",
        .subject = long,
        .text = "第一行\r\n.\n  最后  ",
        .html = "<img src=\"cid:pic\"> caf\u{e9} \n",
        .headers = &.{.{ .name = "X-标", .value = "1" }},
    };
    try #expect_error(error.bad_header, Draft{ ..d, .headers = &.{.{ .name = "X y", .value = "1" }} }.to_text(a));
    const full = Draft{ ..d, .headers = &.{.{ .name = "In-Reply-To", .value = "<1@x.com>" }}, .attachments = &.{
        .{ .name = "图 1.png", .data = "\x89PNG", .id = "pic" },
        .{ .name = "二〇二六年十二月份的南极船坞第三组物资清单和预算表格（最终版）.xlsx", .data = "PK\x03\x04" },
        .{ .name = "a \"b\".txt", .data = "" }
    } };
    const s = try full.to_text(a);
    defer mem.free(a, s);
    var lines = s.split("\r\n");
    while (lines.next()) |x| { try #expect(x.len <= 80 and !x.contains("\n") and x.is_ascii()); }
    try #expect(!s.contains("secret"));
    var m = try parse(a, s);
    defer m.deinit();
    try #expect(m.subject == long
        and m.from.name == "小站"
        and m.to.len == 2
        and m.to[0].name == "Last, F"
        and m.reply_to[0].email == "help@x.com");
    try #expect(m.text().! == "第一行\n.\n  最后  "
        and m.html().! == "<img src=\"cid:pic\"> caf\u{e9} \n"
        and m.header("in-reply-to") == "<1@x.com>");
    const fs = m.attachments();
    try #expect(fs.len == 3
        and fs[0].id == "pic"
        and fs[0].kind == "image/png"
        and !fs[0].attached
        and fs[0].data == "\x89PNG");
    for f, g in fs, full.attachments { try #expect(f.name == g.name and f.data == g.data); }
}

test "塞不进别的头；地址不像地址" {
    const a = testing.allocator();
    try #expect_error(error.bad_header, Draft{ .from = "a@x.com", .subject = "x\r\nBcc: e@x.com" }.to_text(a));
    try #expect_error(error.bad_address, Draft{ .from = "a@x.com", .to = &.{"b@x.com\r\nBcc: e@x.com"} }.to_text(a));
    try #expect_error(error.bad_address, Draft{ .from = "nobody" }.to_text(a));
    try #expect_error(
        error.bad_header,
        Draft{ .from = "a@x.com", .attachments = &.{.{ .name = "x\n.txt", .data = "" }} }.to_text(a)
    );
}
