// 带类型的模糊测试输入（syntax.md 第 18 节）：一个写了类型，每个都要写；切不出来的类型是编译错误
// #test
// #stage0: syntax C++ 版的第 0 级分析不了带类型的输入

fuzz "少了类型" |a, b: u8| { // #error(S005): 'a' needs a type
    _ = b;
}

fuzz "切不出来" |e: anyerror| { // #error: can't take anyerror
    _ = e;
}
