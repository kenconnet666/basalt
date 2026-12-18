// 模糊测试块（第八批）：basalt test 拿语料（这个文件旁边的 fuzz/<名字>/）里的每个文件跑一遍，名字后面带文件名；
// basalt fuzz 把它交给 libFuzzer，找出 FUZ 后面跟着 3～9 时的越界（run/fuzz_find 用例）
// #test
// #not: android（语料在仓库里，模拟器上只推了程序）
// #output: ok   parse：不崩[fuz1]
// #output: ok   parse：不崩[hello]
// #output: ok   parse 认得 FUZ
// #output: 3 passed, 0 failed
fn parse(data: []const u8) u32 {
    if (data.len >= 4 and data[0] == 'F' and data[1] == 'U' and data[2] == 'Z') {
        const table = [_]u32{ 1, 2, 3 };
        return table[data[3] -% '0'];
    }
    return 0;
}

fuzz "parse：不崩" |data| {
    _ = parse(data);
}

test "parse 认得 FUZ" {
    try #expect(parse("FUZ1") == 2);
}
// #not: wasm32（WASI 的沙箱只看得到 --dir 给的目录：宿主的绝对路径、往上的 .. 出不去；放在最后：上面的行号不变）
