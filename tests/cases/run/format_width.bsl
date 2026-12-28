// 格式里算出来的宽度、精度：{s:<{w}}、{x:>{w}.{digits}}（syntax.md 第 17 节）；mem.new、xs.dupe(a)
// #output: |apple     |    3|     1.250|ap|
// #output: |watermelon|   12|    30.000|wa|
// #output: |fig       |  100|     0.333|fi|
// #output: [===================]
// #output: 0000ff          5 {x} a{{{{
// #output:     x     .
// #output: 7 [1, 2, 3]
// #output: |买牛奶  |  买牛奶|买|
// #output: |read    |    read|read|
// #output: |café    |    café|cafe|
// #output: |ＡＢ    |    ＡＢ|Ａ|
// #output: |  水电  |
// #output: ├───────────────────────┤
// #output: ▉▉▉▉▉····· 问问问问  水 |7・・|
import std.core.fmt;
import std.core.mem;
import std.heap;
import std.io;

const Row = struct { name: []const u8, count: u32, price: f64 };
const Node = struct { key: u32, next: ?*Node = null };

pub fn main() void {
    const a = heap.gpa();
    const rows = [_]Row{ .{ .name = "apple", .count = 3, .price = 1.25 }, .{ .name = "watermelon", .count = 12, .price = 30 }, .{ .name = "fig", .count = 100, .price = 0.333333 } };
    var w: usize = 0;
    for r in rows { w = #max(w, r.name.len); }
    const digits: u32 = 3;
    for r in rows { io.println($"|{r.name:<{w}}|{r.count:>{w / 2}}|{r.price:>{w}.{digits}}|{r.name:.{2}}|"); }
    io.println($"[{"":=<{w + 9}}]");
    io.println($"{255:0{6}x} {5:{w}} {{x}} {"a":{<5}");
    const s = fmt.alloc_print(a, $"{"x":^{w}}.");
    defer mem.free(a, s);
    io.println(s);

    const n = mem.new(a, Node{ .key = 7 });
    defer mem.destroy(a, n);
    const xs = ([_]u32{ 1, 2, 3 }).dupe(a);
    defer mem.free(a, xs);
    io.println($"{n.key} {xs:?}");

    // 照终端里占的列数补：汉字两列，叠在前一个字上的不占；截短时不把一个字切成两半
    for name in [_][]const u8{ "买牛奶", "read", "cafe\u{301}", "ＡＢ" } { io.println($"|{name:<8}|{name:>8}|{name:.4}|"); }
    const fixed = $"|{"水电":^8}|";
    io.println(fixed);
    // 填充是任意一个字：一条横线、一根条；占两列的字填到放不下为止
    io.println($"├{"":─<{w + 13}}┤");
    io.println($"{"":▉<{5}}{"":·<5} {"":问<9} {"水":问<2} |{7:・<5}|");
}
