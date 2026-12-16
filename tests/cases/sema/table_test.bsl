// 表测试的编译期检查（build.md 第 3 节）
// #test
const xs = [_]i32{ 1, 2 };

fn slice() []const i32 {
    return xs[0..];
}

test "切片不行" for x in slice() { // #error(S002): needs an array of cases (its length is known when compiling), found []const i32
    #expect(x > 0) catch |err| return err;
}

test "区间不行" for i in [0..3) { // #error(S002): takes one array of cases and one capture
    #expect(i < 3) catch |err| return err;
}

test "两个不行" for a, b in xs, xs { // #error(S002): takes one array of cases and one capture
    #expect(a == b) catch |err| return err;
}
