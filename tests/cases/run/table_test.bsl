// 表测试（build.md 第 3 节）：test "名字" for (cases) |c| { … }，每组单独跑、单独报（名字后面带 [第几组]）；
// 捕获可以解构；cases 是数组（组数编译期就知道）
// #test
// #exit: 1
// #output: ok   平方[0]
// #output: ok   平方[1]
// #output: table_test.bsl:32: #expect(sq(c.input) == c.want) failed: left 9, right 10 (==)
// #output: FAIL 平方[2]
// #output: ok   解构[0]
// #output: ok   解构[1]
// #output: table_test.bsl:36: #expect(sq(input) == expected) failed: left 9, right 10 (==)
// #output: FAIL 解构[2]
// #output: ok   指针[0]
// #output: ok   指针[1]
// #output: ok   普通的测试照旧
// #output: 7 passed, 2 failed
const Case = struct { input: i32, want: i32 };

const squares = [_]Case{
    .{ .input = 2, .want = 4 },
    .{ .input = -1, .want = 1 },
    .{ .input = 3, .want = 10 }, // 故意写错：只有这组失败
};

const words = [_][]const u8{ "basalt", "zig" };

fn sq(x: i32) i32 {
    return x * x;
}

test "平方" for (squares) |c| {
    #expect(sq(c.input) == c.want) catch |err| return err;
}

test "解构" for (squares) |.{ .input, .want = expected }| {
    #expect(sq(input) == expected) catch |err| return err;
}

test "指针" for (&words) |*w| {
    #expect(w.*.len > 0) catch |err| return err;
}

test "普通的测试照旧" {
    #expect(sq(4) == 16) catch |err| return err;
}
