// 测试的标签（build.md 第 3 节）：@tag(.名字, …) 打一个或几个（slow 默认不跑、serial 一个个跑）；--tags= 选：
// 不带 ! 的取并集（有其中一个才跑），带 ! 的去掉
// #test
// #stage0: skip C++ 版的第 0 级不认 @tag
// #args: --tags=ci,net,!blocking
// #output: ok   有 ci
// #output: ok   有 net
// #output: 2 passed, 0 failed, 3 skipped (not selected by --tags)

@tag(.ci)
test "有 ci" {}

@tag(.ci, .blocking)
test "有 ci 也阻塞" {}

@tag(.net)
test "有 net" {}

test "没有标签" {}

@tag(.slow)
test "慢的" {}
