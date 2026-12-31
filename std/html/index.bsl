//*
把网页读成树、用 CSS 选择器找、取里面的字、改了再写回去（2026-12-31，自己定的）：

    const doc = html.parse(a, bytes);                   // a 是区域分配器：整棵树一起放
    const title = if (doc.find("title")) |t| t.inner_text(a) else "";
    for x in doc.all("article a[href^='http']") { io.println($"{x.attr("href").!}  {x.inner_text(a)}"); }
    doc.remove_all("script, style, .ad");
    try io.write_file(fs, "clean.html", doc.outer_html(a));

- 照 WHATWG 的 HTML 标准读，和浏览器搭出来的一样：没关的标签、放错地方的、<table> 里漏了 <tbody> 都有定数，没有“读不成”。
  不是 UTF-8 的先照 BOM、<meta charset>、内容认出编码（std.core.text.charset）。
- 选择器写在源码里的编译时就查；外面来的用 try html.Selector.parse(s)，再 sel.all(doc)。
- 节点就是 *html.Node：.name（"div"）、.attr("href")、.parent、.first、.next，.children() 只给元素；.data 是字和注释。
- 树里的字能指着原文就指着：bytes 要活得比树久。
- <template> 里面的就挂在它下面，找的时候也找得到（浏览器里它们另外放着，querySelectorAll 找不到）。
- 只读、不跑脚本，<noscript> 里的是真的元素（.scripting = true 时当一段字，同开着脚本的浏览器）。
- 把别人写的网页放进自己的页面：只删 <script> 不够（onclick、javascript: 链接……），要照允许的名单重新写一遍；
  把一段字放进网页是另一回事，用 std.core.text.html（$"<b>{html.text(name)}</b>"）。

token.bsl 切标签，parse.bsl 搭树，node.bsl 是节点和它的方法，select.bsl 是选择器，write.bsl 取字、写回去。
token.bsl、parse.bsl 的初稿从 Go 的 golang.org/x/net/html 转来（BSD，见 LICENSE-go）；
拿 html5lib 的一万条用例、W3C 的选择器用例对过（tools/check/html_suite.py）。
*//

import std.core.mem;
import std.core.text;
import std.core.text.charset;
pub import .node.{Node, Kind, Space, Tag, Children};
pub import .parse.{Options};
pub import .select.{All, Selector, Wrong, problem};
pub import .token.{Attr, Token, Tokenizer};
pub import .write.{write, write_inside, WriteOptions};
import .parse.{Parser};

/// 整篇：给的是文档，下面是 <!DOCTYPE>、<html>（没写也有 <html>、<head>、<body>）
@also_called("load", "from_text", "document", "parse_document", "read")
pub fn parse(@arena a: mem.Allocator, source: []const u8, opts: Options = .{}) *Node {
    var p = Parser.init(a, in_utf8(a, source), opts);
    return p.run();
}

/// 一截网页："<li>一<li>二"。给的节点下面就是这几个，没有 <html>；inside 是它要放进哪个元素（"tr" 里的 <td> 才留得住）
@also_called("parse_fragment", "snippet")
pub fn fragment(@arena a: mem.Allocator, source: []const u8, inside: []const u8 = "body", opts: Options = .{}) *Node {
    var p = Parser.init(a, in_utf8(a, source), opts);
    return p.run_inside(inside);
}

fn in_utf8(@arena a: mem.Allocator, source: []const u8) []const u8 {
    if (source.strip_prefix("\u{feff}")) |rest| if (text.first_invalid(rest) == null) return rest;
    return if (text.first_invalid(source) == null) source else charset.decode(a, source, charset.guess(source));
}

import std.core.testing;

test "读一篇：找、取字、属性" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const doc = parse(a,
        \\ <!doctype html><title>价目 &amp; 说明</title>
        \\ <script>var a = "<p>不是正文</p>";</script>
        \\ <h1>  今天的
        \\    价目 </h1><p>第一段<br>换行<p>第二 <b>段</b>
        \\ <table class="price big"><tr><th>名字<th>价<tr><td><a href="/a?x=1&copy=2">茶</a><td>12<tr><td>咖啡<td>30</table>
        \\ <ul><li>一<li>二</ul>
    );
    try #expect(doc.find("title").!.inner_text(a) == "价目 & 说明");
    try #expect(doc.find("table.price td a").!.attr("href").! == "/a?x=1&copy=2");
    try #expect(doc.all("tr:has(td)").count() == 2 and doc.all("p").count() == 2 and doc.find("h2") == null);
    try #expect(doc.find("body").!
        .inner_text(a) == "今天的 价目\n\n第一段\n换行\n\n第二 段\n\n名字\t价\n茶\t12\n咖啡\t30\n一\n二");
    try #expect(doc.find("td a").!.closest("tr").!.find("td:last-child").!.text_content(a) == "12");
    try #expect(doc.find("table").!.has_class("big") and !doc.find("table").!.has_class("bi"));
    var names = doc.find("ul").!.children();
    try #expect(names.next().!.name == "li" and names.next().!.inner_text(a) == "二" and names.next() == null);
}

test "写坏的：交叉的、放错地方的，和浏览器一样" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    for x in [_][2][]const u8{
        .{ "<b>一<p>二</b>三", "<b>一</b><p><b>二</b>三</p>" },
        .{ "<table>漏的<tr><td>格</table>", "漏的<table><tbody><tr><td>格</td></tr></tbody></table>" },
        .{ "<a href=1>一<a href=2>二", "<a href=\"1\">一</a><a href=\"2\">二</a>" },
        .{ "x</p>空", "x<p></p>空" },
        .{ "a</>b<!-->c", "ab<!---->c" },
        .{ "<svg><lineargradient/><p>外", "<svg><linearGradient></linearGradient></svg><p>外</p>" },
        .{ "<textarea>\n<b></textarea>", "<textarea>&lt;b&gt;</textarea>" },
        .{ "<pre>\n\n空行</pre>", "<pre>\n\n空行</pre>" },
        .{ "<p title='\"&nbsp;<'>&nbsp;&lt;", "<p title=\"&quot;&nbsp;&lt;\">&nbsp;&lt;</p>" }
    } { try #expect(parse(a, x[0]).find("body").!.inner_html(a) == x[1]); }
    try #expect(fragment(a, "<td>一<td>二", "tr").outer_html(a) == "<td>一</td><td>二</td>"
        and fragment(a, "<td>一").outer_html(a) == "一");
    try #expect(parse(a, "<body><noscript><img src=a></noscript>").find("noscript img") != null);
    try #expect(parse(a, "<noscript><img src=a></noscript>", .{ .scripting = true }).find("img") == null);
    try #expect(parse(a, "").outer_html(a) == "<html><head></head><body></body></html>");
}

test "写成 XML：读得回来" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const doc = parse(
        a,
        "<!doctype html><p '\"x=1 b=2>a&nbsp;<br>&lt;\x01<!--a--b--><svg><a xlink:href=q /></svg><script>1<2</script>"
    );
    const s = doc.outer_html(a, .{ .xml = true });
    try #expect(s.contains("<html xmlns=\"http://www.w3.org/1999/xhtml\"><head></head><body><p b=\"2\">a&#160;<br/>&lt;"));
    try #expect(s.contains("<svg xmlns=\"http://www.w3.org/2000/svg\"><a xlink:href=\"q\"></a></svg><script>1&lt;2</script></p>"));
    const back = try xml.parse(a, s.replace(a, " xlink:href", " href"));
    try #expect(back.child("body/p").!.inner_text(a) == "a\u{a0}<1<2");
}

test "GBK 的、带 BOM 的" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const page = try charset.encode(a, "<meta charset=gb2312><p>你好</p>", .gbk);
    try #expect(parse(a, page).find("p").!.inner_text(a) == "你好");
    try #expect(parse(a, "\u{feff}<p>你好").find("p").!.inner_text(a) == "你好"
        and parse(a, "\u{feff}<p>").outer_html(a).starts_with("<html>"));
}

test "改树" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const doc = parse(a, "<div><i>x</i><script>1</script><p onclick=1 id=k>字<style>2</style></div>");
    doc.remove_all("script, style, i");
    const p = doc.find("p").!;
    p.set_attr(a, "class", "新");
    p.set_attr(a, "ID", "k2");
    p.remove_attr("onclick");
    p.append(fragment(a, "<b>粗</b>").first.!);
    try #expect(doc.find("div").!.outer_html(a) == "<div><p id=\"k2\" class=\"新\">字<b>粗</b></p></div>");
    p.set_text(a, "a < b");
    doc.find("div").!.insert(mem.new(a, Node{ .kind = .comment, .data = "记" }), p);
    try #expect(doc.find("body").!.inner_html(a) == "<div><!--记--><p id=\"k2\" class=\"新\">a &lt; b</p></div>");
}

test "选择器：错在哪、外面来的" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const doc = parse(
        a, "<ul><li class='a sm:flex'>1<li id=1a>2<li>3<li>4<li>5</ul><input type=CHECKBOX checked><p>跨<b>着</b>的"
    );
    try #expect(texts(a, doc, "li:nth-child(odd)") == "1 3 5" and texts(a, doc, "li:nth-last-child(2n)") == "2 4");
    try #expect(texts(a, doc, "li:nth-child(-n+2)") == "1 2"
        and texts(a, doc, "li:not(.a, [id])") == "3 4 5"
        and texts(a, doc, ".a ~ li + li") == "3 4 5");
    try #expect(texts(a, doc, ".sm\\:flex") == "1"
        and texts(a, doc, "#\\31 a") == "2"
        and doc.all("[type=checkbox]:checked").count() == 1);
    try #expect(doc.find("p:contains('跨着的')") != null and doc.find("p:contains('跨的')") == null);
    const sel = try Selector.parse("ul > li:last-child");
    try #expect(sel.find(doc).!.inner_text(a) == "5");
    try #expect_error(error.bad_selector, Selector.parse("ul >"));
    try #expect(problem("li:nth-child(x)").!.at == 13
        and problem("a[href").!.what == "']' or one of = ~= |= ^= $= *= goes here");
}

test fn texts(a: mem.Allocator, doc: *Node, css: []const u8) []const u8 {
    const sel = Selector.parse(css) catch return "?";
    var out = mem.dupe(a, u8, "");
    for n in sel.all(doc) { out = fmt.alloc_print(a, $"{out}{if (out.len == 0) "" else " "}{n.inner_text(a)}"); }
    return out;
}

fuzz "任意字节：树是连着的，写出去还是合法的字；选择器随便写不崩" |s| {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const doc = parse(a, s);
    var n: usize = 0;
    var x = doc.first;
    while (x) |k| : (x = k.after(doc)) {
        n += 1;
        if (k.prev) |p| try #expect(p.next == k) else try #expect(k.parent.!.first == k);
        if (k.next == null) try #expect(k.parent.!.last == k);
    }
    try #expect(n < 20_000 + s.len * 600);
    const once = doc.outer_html(a);
    _ = doc.inner_text(a);
    try #expect(text.first_invalid(once) == null);
    _ = fragment(a, s, "td").outer_html(a);
    _ = fragment(a, s, "svg path").outer_html(a);
    _ = fragment(a, s, "select").text_content(a);
    if (s.index_of("\n")) |i| if (Selector.parse(s[0..i])) |sel| { _ = sel.all(doc).count(); } else |_| {};
}

import std.core.collections.{List};
import std.core.fmt;
import std.core.xml;

test "table：表头、跨行跨列、几段、套着的表格" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const flat: Fn([]const u8) []const u8 = |s| => {
        var out = List(u8).init(a);
        for row in fragment(a, s).find("table").!.table(a) {
            for x in row { out.print($"{x},"); }
            out.append_slice("|");
        }
        return out.items;
    };
    try #expect(flat("<table><caption>x</caption><tr><th>名字<th>价钱<tr><td> 茶\n 杯 <td>3<tr><td>伞</table>") == "名字,价钱,|茶 杯,3,|伞,|");
    try #expect(flat("<table><tr><td rowspan=2>a<td colspan=2>b<tr><td>c<td>d<tr><td>e</table>") == "a,b,b,|a,c,d,|e,|");
    try #expect(flat("<table><tr><td>a<td rowspan=0>b<tr><td>c<tr></table>") == "a,b,|c,b,|,b,|");
    try #expect(flat("<table><thead><tr><th rowspan=9>h<tbody><tr><td>1<td><table><tr><td>里面</table><tfoot><tr><td>f</table>") == "h,|1,里面,|f,|");
    try #expect(flat("<table><tr><td colspan=x>a<td colspan=0>b</table>") == "a,b,|" and flat("<table></table>") == "");
}
