// 文档里的例子当测试（docs/build.md 第 3 节）：例子里的错报在文档的那一行上（例子的代码照原来的位置编）；
// 没用到的变量不报（例子里常这样写）
// #test
// #stage0: skip C++ 版的第 0 级不编文档里的例子

// 加一。
// @example
//     const unused = inc(1);
//     const y: bool = inc(2); // #error(S002): expected bool
pub fn inc(x: i32) i32 {
    return x + 1;
}
