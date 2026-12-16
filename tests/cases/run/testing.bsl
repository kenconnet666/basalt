// basalt test（build.md 第 3 节、syntax.md 第 18 节）：测试块编成测试程序；#expect 失败时打出原文和两边的值；
// #expect_error；测试里的错误打出错误名和追踪；panic 时这个测试算失败、后面的照跑；能调本模块不 pub 的函数
// #test
// #exit: 1
// #output: ok   加法
// #output: ok   私有的函数也能测
// #output: testing.bsl:39: #expect(add(2, 2) == 5) failed: left 4, right 5 (==)
// #output: FAIL 失败的比较
// #output: testing.bsl:44: #expect(name == "basalt!") failed: left "basalt", right "basalt!" (==)
// #output: ok   解析报错
// #output: error.empty
// #output: FAIL 没接住的错误
// #output: panic: division by zero
// #output: FAIL 会 panic 的测试
// #output: ok   panic 之后的测试照跑
// #output: FAIL 字符串的比较
// #output: 4 passed, 4 failed
const E = error{ empty, bad };

fn add(a: i32, b: i32) i32 {
    return a + b;
}

fn parse(s: []const u8) E!u32 {
    if (s.len == 0) return error.empty;
    return 1;
}

test "加法" {
    #expect(add(2, 3) == 5) catch |err| return err;
}

test "私有的函数也能测" {
    const r = parse("x") catch |err| return err;
    #expect(r == 1) catch |err| return err;
}

test "失败的比较" {
    #expect(add(2, 2) == 5) catch |err| return err;
}

test "字符串的比较" {
    const name: []const u8 = "basalt";
    #expect(name == "basalt!") catch |err| return err;
}

test "解析报错" {
    #expect_error(error.empty, parse("")) catch |err| return err;
}

test "没接住的错误" {
    _ = parse("") catch |err| return err;
}

test "会 panic 的测试" {
    var zero: i32 = 0;
    _ = add(1, 1) / zero;
    zero = 1;
}

test "panic 之后的测试照跑" {
    #expect(true) catch |err| return err;
}
