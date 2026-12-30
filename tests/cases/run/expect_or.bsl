// #expect(a or b) 没过：每一段都不成立，都写出来；短路照旧（前面成立了后面不算）；同一个东西只写一遍
// #test
// #exit: 1
// #output: #expect(x > 5 or y > 5 or x == y) failed
// #output:   x = 3
// #output:   y = 4
// #output: FAIL 三段都不成立
// #output: #expect(name.starts_with(want) or count(name) > 9) failed
// #output:   name = "swarm"
// #output:   want = "wave"
// #output:   count(name) = 5
// #output: FAIL 文字和调用
// #output: #expect(sum(x, x) == 7) failed: left 6, right 7 (==)
// #output:   x = 3
// #output: FAIL 同一个写一遍
// #output: 1 passed, 3 failed

var counted: u32 = 0; // 只有第一条测试动它（测试并行跑，共用会串）

fn noted(s: []const u8) usize {
    counted += 1;
    return s.len;
}

fn count(s: []const u8) usize {
    return s.len;
}

fn sum(a: i32, b: i32) i32 {
    return a + b;
}

test "前面成立了后面不算" {
    const name = "swarm";
    try #expect(name.len == 5 or noted(name) > 9);
    try #expect(counted == 0);
}

test "三段都不成立" {
    const x: i32 = 3;
    const y: i32 = 4;
    try #expect(x > 5 or y > 5 or x == y);
}

test "文字和调用" {
    const .{ name, want } = .{ "swarm", "wave" };
    try #expect(name.starts_with(want) or count(name) > 9);
}

test "同一个写一遍" {
    const x: i32 = 3;
    try #expect(sum(x, x) == 7);
}
