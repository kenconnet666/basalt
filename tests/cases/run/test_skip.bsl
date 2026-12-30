// 测试自己说跳过：return error.skip 是这台机器跑不了它（没有显示器、没装那个字体），不算没过；和别的错误、标签跳过的分开
// #test
// #exit: 1
// #output: ok   跑得了的
// #output: no display here
// #output: skip 要显示器的
// #output: skip 借来的函数里说跳过
// #output: FAIL 真的出错  (
// #output: error.skipped_by_mistake
// #output: 1 passed, 1 failed, 3 skipped (slow; --slow or --tags=… runs them)
import std.io;

test fn screen(there: bool) !u32 {
    return if (there) 1 else error.skip;
}

test "跑得了的" {
    try #expect(try screen(true) == 1);
}

test "要显示器的" {
    io.println("no display here");
    return error.skip;
}

test "借来的函数里说跳过" {
    _ = try screen(false);
}

test "真的出错" {
    return error.skipped_by_mistake;
}

@tag(.slow)
test "慢的" {}
