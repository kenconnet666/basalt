// 双向文字（UAX #9）：官方的 BidiTest（770241 条）、BidiCharacterTest（91707 条）这版全过（tools/check/bidi.bsl 跑）；这里留各种规则的代表和按行分段
// #release
// #output: ok
import std.core.mem;
import std.core.text;
import std.core.text.bidi;
import std.core.collections.{RawList};
import std.io;

fn levels(s: []const u8, base: ?u8, want: []const u8) void {
    const a = mem.c_allocator();
    const b = bidi.resolve(a, s, base);
    defer b.deinit(a);
    var got: RawList(u8) = .{}; // 每个字一位
    defer got.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        got.push(a, '0' + b.levels[i]);
        i += text.decode(s[i..]).len;
    }
    if (got.items == want) return;
    io.println($"{s}: {got.items}, want {want}");
    #panic("levels");
}

pub fn main() void {
    levels("abc 123", null, "0000000");
    levels("", null, "");
    levels("אבג abc", null, "1111222"); // 段落的方向看第一个强方向的字
    levels("abc אבג 123 def", null, "000011112220000"); // 数字跟着前面的希伯来文
    levels("ab אב", 1, "22111"); // 段落定成从右往左
    levels("ا1,2", null, "1222"); // 阿拉伯字母后面的数字
    levels("a (אב) c", null, "00011000"); // 括号跟着段落的方向（N0）
    levels("a \u{2067}b\u{2069} c", null, "0002000"); // 隔离：里面从右往左的层级
    levels("\u{2068}אב\u{2069} a", null, "011000"); // FSI 看里面第一个强方向的字
    // 折好的一行：从左到右的几段；行尾的空白回到段落的层级
    const a = mem.c_allocator();
    const s = "abc אבג דה  ";
    const b = bidi.resolve(a, s, null);
    defer b.deinit(a);
    const runs = b.visual_runs(a, b.paragraphs[0], .{ .start = 0, .end = s.len });
    defer mem.free(a, runs);
    if (runs.len != 3 or runs[1].range.start != 4 or !runs[1].is_rtl() or runs[2].level != 0) #panic("visual runs");
    if (b.is_ltr()) #panic("is_ltr");
    // 两段（段落分隔符归前一段）
    const two = bidi.resolve(a, "ab\nאב", null);
    defer two.deinit(a);
    if (two.paragraphs.len != 2 or two.paragraphs[0].range.end != 3 or two.paragraphs[1].level != 1) #panic("paragraphs");
    // 一行里的东西按层级排：层级 2 的一段在层级 1 的里面保持从左到右
    const Item = struct { name: u8, level: u8 };
    var items = [_]Item{ .{ .name = 'a', .level = 0 }, .{ .name = 'b', .level = 1 }, .{ .name = 'c', .level = 2 }, .{ .name = 'd', .level = 2 }, .{ .name = 'e', .level = 1 } };
    bidi.reorder(&items, |x| => x.level);
    var order: [5]u8 = undefined;
    for x, i in items, [0..) { order[i] = x.name; }
    if (order[0..] != "aecdb") #panic("order");
    io.println("ok");
}
