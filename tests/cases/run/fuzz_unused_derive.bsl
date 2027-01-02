// 派生出来、没人用的 hash：它调的 slice.hash(i32) 没查过体，以前照样生成了派生的那个，链接时缺符号（2027-01-01）
// #fuzz
// #not: wasm32
// #tags: slow：要 libFuzzer 链上、跑一百万轮，不进 CI（ARM64 的 Windows 上也没有它的库）
@derive(.eq, .hash)
const Each = struct { items: [3]i32 };

test "别的测试里造过" {
    const x = Each{ .items = .{ 1, 2, 3 } };
    try #expect(x.items[1] == 2);
}

fuzz "随便" |bytes| { try #expect(bytes.len < 1_000_000_000); }
