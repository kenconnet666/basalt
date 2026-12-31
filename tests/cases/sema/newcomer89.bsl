// 读网页：从别的语言带来的名字、没 import 的、选择器写错的
import std.bs4; // #error(S004): web pages are read by 'std.html'
import std.html.{fragment};
import std.core.mem;

pub fn titles(a: mem.Allocator, page: []const u8) usize {
    const doc = html.parse(a, page); // #error(S001): the module 'std.html' isn't imported here
    _ = doc;
    return page.len;
}

pub fn safe(a: mem.Allocator, name: []const u8) []const u8 {
    return html.escape(a, name); // #error(S001): the module 'std.core.text.html' isn't imported here
}

pub fn links(@arena a: mem.Allocator, page: []const u8) usize {
    const doc = fragment(a, page);
    const first = doc.find("a[href"); // #error(S035): ']' or one of = ~= |= ^= $= *= goes here
    const second = doc.find("a::text"); // #error(S035): take the text with inner_text
    const third = doc.find("a:hover"); // #error(S035): depends on what the person is doing in the browser
    const all = doc.query_selector_all("li:first"); // #error(S012): did you mean 'all'
    _ = .{ first, second, third, all };
    return doc.all("td:nth-child(2n + 1) > b").count();
}
