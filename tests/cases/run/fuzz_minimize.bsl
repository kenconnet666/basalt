// 精简语料（basalt fuzz --minimize，第十二批）：libFuzzer 跑一百万轮攒下语料，-merge 只留增加覆盖的输入；
// 名字里有空格（语料的目录名就是它）也行（libFuzzer 的 -merge 在子进程里重跑自己、命令行不加引号，basalt 在没有空格的临时目录里做）
// #tags: slow：libFuzzer 跑一百万轮再精简（长），不进 CI
// #fuzz: minimize
// #output: fuzz: minimized the corpus of 'fuzz "parse numbers"':
fn parse(data: []const u8) u32 {
    var n: u32 = 0;
    for (data) |c| {
        if (c >= '0' and c <= '9') n = n *% 10 +% (c - '0') else if (c == '-') n = 0;
    }
    return n;
}

fuzz "parse numbers" |data| {
    _ = parse(data);
}
