// basalt test（build.md 第 3 节、syntax.md 第 18 节）：测试块编成测试程序；#expect 失败时打出原文和两边的值；
// #expect_error；测试里的错误打出错误名和追踪；panic 时这个测试算失败、后面的照跑；能调本模块不 pub 的函数
// #test
// #exit: 1
// #output: ok   加法
// #output: ok   私有的函数也能测
// #output: testing.bsl:38: #expect(add(2, 2) == 5) failed: left 4, right 5 (==)
// #output: FAIL 失败的比较
// #output: testing.bsl:43: #expect(name == "basalt!") failed: left "basalt", right "basalt!" (==)
// #output: ok   解析报错
// #output: error.empty
// #output: FAIL 没接住的错误
// #output: panic: division by zero
// #output: FAIL 会 panic 的测试
// #output: ok   panic 之后的测试照跑
// #output: FAIL 字符串的比较
// #output: 4 passed, 4 failed

fn add(a: i32, b: i32) i32 {
    return a + b;
}

fn parse(s: []const u8) !u32 {
    if (s.len == 0) return error.empty;
    return 1;
}

test "加法" {
    try #expect(add(2, 3) == 5);
}

test "私有的函数也能测" {
    const r = try parse("x");
    try #expect(r == 1);
}

test "失败的比较" {
    try #expect(add(2, 2) == 5);
}

test "字符串的比较" {
    const name: []const u8 = "basalt";
    try #expect(name == "basalt!");
}

test "解析报错" {
    try #expect_error(error.empty, parse(""));
}

test "没接住的错误" {
    _ = try parse("");
}

test "会 panic 的测试" {
    var zero: i32 = 0;
    _ = add(1, 1) / zero;
    zero = 1;
}

test "panic 之后的测试照跑" {
    try #expect(true);
}
// #not: wasm32（wasm 上测试里的 panic 接不住：要切栈，以后用 wasm 的异常处理；放在最后：上面的行号不变）
