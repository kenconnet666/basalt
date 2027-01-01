//*
把字放进网页里：& < > " ' 换成 &amp; 这样的实体，字就只是字，不会变成标签、跳出属性（2026-12-29 加的，自己定的）。

    io.println(
        $\\<h1 title="{html.text(title)}">{html.text(title)}</h1>
    );
    const safe = html.escape(a, comment);

反过来，网页里取出来的 "&lt;b&gt;&copy;" 解开是 html.unescape(a, s)（entity.bsl；实体的名字在 entities.txt，std.markdown 也用它）。
读整篇网页、用选择器找是 std.html。

只管标签之间、带引号的属性里；写进 <script>、style、网址里的是另外的规矩（JSON 用 json.stringify，网址用 url.encode）。
*//

pub import .entity.{entity, unescape, entity_at, Entity};

import std.core.mem;
import std.core.fmt;
import std.core.testing;
import std.core.io;

/// 一段字，写出去时转义好的：插值里用（$"<b>{html.text(name)}</b>"），不另外分配
pub fn text(s: []const u8) Text {
    return .{ .s };
}

pub const Text = struct {
    s: []const u8,

    pub fn format(self: *const Text, w: io.Writer) !void {
        try write(w, self.s);
    }
};

/// 转义好的一份，从 a 分配
@also_called("escape_html", "html_escape", "htmlspecialchars", "encode")
pub fn escape(a: mem.Allocator, s: []const u8) []u8 {
    return fmt.alloc_print(a, $"{text(s)}");
}

/// 转义着写进 w
pub fn write(w: io.Writer, s: []const u8) !void {
    var from: usize = 0;
    for c, i in s, [0..) {
        const x: []const u8 = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&#39;",
            else => continue
        };
        try w.write(s[from..i]);
        try w.write(x);
        from = i + 1;
    }
    try w.write(s[from..]);
}

test "放进网页的字：五个有意思的字符换成实体，别的（中文也是）照抄；插值里直接用" {
    const a = testing.allocator();
    const out = escape(a, "<a href=\"x\">Tom & '杰瑞'</a>");
    defer mem.free(a, out);
    try #expect(out == "&lt;a href=&quot;x&quot;&gt;Tom &amp; &#39;杰瑞&#39;&lt;/a&gt;");
    const name = "a<b";
    const line = fmt.alloc_print(a, $"<b>{text(name)}</b>{text("")}");
    defer mem.free(a, line);
    try #expect(line == "<b>a&lt;b</b>");
}
