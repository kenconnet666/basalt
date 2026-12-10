// 位置元组（syntax.md 第 5.3 节）：.{ a, b } 造元组，t.0 拿元素，按位置解构；元素类型一样的是同一个类型；
// == 逐个元素比（字符串比内容），#hash 逐个元素混；泛型的 $T 能推成元组；能放在结构体字段、数组里
// #output: get: 3 three
// #output: destructure: 3 three 2.5
// #output: eq: true false true
// #output: hash: same diff
// #output: generic: 7 seven
// #output: nested: 1 2 ok
// #batch: 3
import std.io;

fn first(t: $T) T {
    return t;
}

@derive(.eq, .hash)
const Holder = struct { id: u32, name: []const u8 };

pub fn main() void {
    const pair = .{ 3 as i32, "three" };
    io.println($"get: {pair.0} {pair.1}");

    const .{ k, name } = pair;
    var .{ _, _, ratio } = .{ 1 as u8, true, 2.5 as f64 };
    ratio += 0;
    io.println($"destructure: {k} {name} {ratio}");

    const again = .{ 3 as i32, "three" };
    const other = .{ 3 as i32, "four" };
    io.print("eq:");
    io.print(if (pair == again) " true" else " false");
    io.print(if (pair == other) " true" else " false");
    io.print(if (pair != .{ 4, "three" }) " true" else " false");
    io.println("");

    io.print("hash: ");
    io.print(if (#hash(pair) == #hash(again)) "same" else "diff");
    io.print(" ");
    io.print(if (#hash(pair) == #hash(other)) "same" else "diff");
    io.println("");

    const g = first(.{ 7 as u32, "seven" });
    io.println($"generic: {g.0} {g.1}");

    var t = .{ .{ 1 as i32, 5 as i32 }, Holder{ .id = 1, .name = "h" } };
    (t.0).1 = 2;
    io.print($"nested: {(t.0).0} {(t.0).1}");
    io.print(if (t.1 == Holder{ .id = 1, .name = "h" }) " ok" else " bad");
    io.println("");
}
