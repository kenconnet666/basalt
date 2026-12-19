// 只给测试用的声明：test fn / test const / test var / test threadlocal var（syntax.md 第 18 节）——只在测试构建里有，
// 普通构建不检查、不生成、不进产物；测试块和别的 test 声明（连同它的方法、初值）能用
// #test
// #output: ok   辅助函数和夹具
// #output: ok   只给测试用的类型和它的方法
// #output: ok   只给测试用的全局变量
// #output: 3 passed, 0 failed
import std.io;

pub fn main() void {
    io.println("hi");
}

fn triple(n: u32) u32 {
    return n * 3;
}

test const fixture = [_]u32{ 1, 2, 3, 4 };
test const doubled = fixture[1] * 2; // 初值里用别的 test 声明

test fn sum_tripled(xs: []const u32) u32 {
    var s: u32 = 0;
    for x in xs { s += triple(x); }
    return s;
}

test const Counter = struct {
    n: u32 = 0,

    fn bump(self: *Counter) void {
        self.n += sum_tripled(fixture[0..1]); // 方法里用 test 声明
    }
};

test var hits: u32 = 0;
test threadlocal var local_hits: u32 = 0;

test "辅助函数和夹具" {
    try #expect(sum_tripled(&fixture) == 30);
    try #expect(doubled == 4);
}

test "只给测试用的类型和它的方法" {
    var c = Counter{};
    c.bump();
    c.bump();
    try #expect(c.n == 6);
}

test "只给测试用的全局变量" {
    hits += 1;
    local_hits += 2;
    try #expect(hits + local_hits == 3);
}
