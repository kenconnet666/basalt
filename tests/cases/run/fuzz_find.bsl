// basalt fuzz（第八批）：模糊测试块交给 libFuzzer（加 SanitizerCoverage、ASan），比较的两边记下来，几千轮就猜出 "FUZ"，
// 再碰上后面跟着 3～9 的越界：panic 按崩溃算，libFuzzer 存下这个输入、退出码 77
// #tags: slow：libFuzzer 跑到找出崩溃，至多一百万轮（长），不进 CI
// #fuzz
// #exit: 77
// #output: panic: index
// #output: fuzz_find.bsl:14
// #output: the input that broke 'fuzz "parse"' is saved as
fn parse(data: []const u8) u32 {
    if (data.len >= 4 and data[0] == 'F' and data[1] == 'U' and data[2] == 'Z') {
        const table = [_]u32{ 1, 2, 3 };
        const i = data[3] -% '0';
        if (i < 10) {
            return table[i];
        }
    }
    return 0;
}

fuzz "parse" |data| {
    _ = parse(data);
}
