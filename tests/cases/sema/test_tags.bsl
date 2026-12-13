// 测试的标签（build.md 第 3 节）：@tag 收标签的名字（.ci 这样的），至少一个；原来的 @slow / @serial 统一成 @tag 了
// #test
// #stage0: skip C++ 版的第 0 级不认 @tag

@tag // #error(S025): takes tag names
test "没写名字" {}

@tag("ci") // #error(S025): takes tag names
test "写成字符串" {}

@tag(.ci, .net)
test "写对的" {}

@slow // #error(S025): is a tag now
test "旧写法" {}
