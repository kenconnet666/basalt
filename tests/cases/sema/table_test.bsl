// 表测试的编译期检查（build.md 第 3 节）
// #test
// #batch: 2
const xs = [_]i32{ 1, 2 };

fn slice() []const i32 {
    return xs[0..];
}

test "切片不行" for (slice()) |x| { // #error(S002): needs an array of cases (its length is known when compiling), found []const i32
    try #expect(x > 0);
}

test "区间不行" for (0..3) |i| { // #error(S002): takes one array of cases and one capture
    try #expect(i < 3);
}

test "两个不行" for (xs, xs) |a, b| { // #error(S002): takes one array of cases and one capture
    try #expect(a == b);
}
