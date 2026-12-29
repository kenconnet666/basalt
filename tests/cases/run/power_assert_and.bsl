// #expect(a and b and c) 没过：说是哪一段，只写那一段里的值；后面的段不算（判过空的照旧能直接用），每一段只算一次（2026-12-28）
// #test
// #exit: 1
// #output: #expect(m.code == "B001" and m.text.contains(want) and m.at > 3) failed
// #output:   m.text.contains(want) = false
// #output:   m.text = "no package 'x'"
// #output:   want = "unknown"
// #output: #expect(p != null and p.x == 2) failed
// #output:   p != null = false
// #output:   p = null
// #output: #expect(p != null and p.x == 2) failed
// #output:   p.x == 2 = false
// #output:   p.x = 1
// #output: #expect(n > 0 and find(n) == 7 and n < 9) failed
// #output:   find(n) == 7 = false
// #output:   left = null
// #output:   right = 7
// #output: ok   都成立
// #output: #expect(step(&n) == 1 and step(&n) == 2 and step(&n) == 9 and step(&n) == 4) failed
// #output:   step(&n) == 9 = false
// #output:   step(&n) = 3
// #output: 3 steps
// #output: 1 passed, 5 failed
import std.io;

const Message = struct { code: []const u8, text: []const u8, at: u32 };
const Point = struct { x: i32, y: i32 };

test "哪一段没过" {
    const m = Message{ .code = "B001", .text = "no package 'x'", .at = 0 };
    const want: []const u8 = "unknown";
    try #expect(m.code == "B001" and m.text.contains(want) and m.at > 3);
}

test "空的不往后看" {
    const p: ?*const Point = null;
    try #expect(p != null and p.x == 2);
}

test "判过空的直接用" {
    const at = Point{ .x = 1, .y = 1 };
    const p: ?*const Point = &at;
    try #expect(p != null and p.x == 2);
}

fn find(n: i32) ?i32 { return if (n > 5) 7 else null; }

test "按内容比的" {
    const n: i32 = 3;
    try #expect(n > 0 and find(n) == 7 and n < 9);
}

test "都成立" {
    const n: i32 = 6;
    const xs = [_]i32{ 1, 2 };
    try #expect(n > 0 and find(n) == 7 and (n < 9 or xs[0] == 3) and xs[0..].contains(2));
}

fn step(n: *i32) i32 {
    n.* += 1;
    return n.*;
}

test "一段只算一次" {
    var n: i32 = 0;
    defer io.println($"{n} steps");
    try #expect(step(&n) == 1 and step(&n) == 2 and step(&n) == 9 and step(&n) == 4);
}
