// test { … }（syntax.md 第 18 节）：只在测试构建里有的一组声明——测试用的辅助函数、夹具、import；普通构建里没有（不检查、不生成）
// #test
// #output: ok   用测试块里的辅助函数和夹具
// #output: ok   测试块里的 import
// #output: 2 passed, 0 failed
import std.io;

pub fn main() void {
    io.println("hi");
}

fn triple(n: u32) u32 {
    return n * 3;
}

test {
    import std.core.testing;
    import std.core.mem;

    const fixture = [_]u32{ 1, 2, 3, 4 };

    fn sum_tripled(xs: []const u32) u32 {
        var s: u32 = 0;
        for x in xs { s += triple(x); }
        return s;
    }
}

test "用测试块里的辅助函数和夹具" {
    try #expect(sum_tripled(&fixture) == 30);
}

test "测试块里的 import" {
    const a = testing.allocator();
    const xs = mem_dup(a);
    defer mem.free(a, xs);
    try #expect(xs.len == 4);
}

test {
    fn mem_dup(a: mem.Allocator) []u32 {
        return mem.dupe(a, u32, &fixture);
    }
}
