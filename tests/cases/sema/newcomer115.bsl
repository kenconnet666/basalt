// 照别的语言的习惯写：数几个字、在迭代器里找、zip 的一项、网页的实体；前一个错不连带出“没用过”（2027-01-01）
import std.compress.{zip};
import std.core.collections.{List};
import std.core.mem;
import std.core.text.html;
import std.core.xml;
import std.io;

fn read(@arena a: mem.Allocator, page: []const u8) !usize {
    const doc = try xml.parse(a, page, .{ .entity = html.entity }); // XHTML、电子书里的 &nbsp;
    const first = doc.children("item").find(|x| => x.attr("id") == "a"); // #error(S012): a chain starts from 'seq.of(it)'
    _ = first;
    return page.count_chars(); // #error(S012): how many characters it has is 'text.count(s)'
}

fn cut(rows: []const []const u8, from: usize, to: usize) []const []const u8 {
    const all = rows.to_sorted(); // #error(S012): 
    return all[from..to]; // from、to 不再跟着报“没用过”
}

pub fn main() !void {
    const a = mem.c_allocator();
    var entries = List(zip.Entry).init(a);
    defer entries.deinit();
    entries.push(.{ .path = "mimetype", .data = "application/epub+zip" });
    io.println($"{entries.items.len} {html.entity("hellip") ?? "?"}");
}
