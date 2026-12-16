// 覆盖率（--coverage，第八批）：分支、循环、提前返回、显式清理、and / or、条件表达式、lambda各自计数，
// 报告按行列出没跑到的行、按分支（if、while、and / or 的左边的真、假）列出有一边没走过的行（只算用户自己的包里的文件，std 不算）
// #coverage
// #output: big 2 small 3 sum 9
// #output: coverage: tests/cases/run/coverage.bsl:
// #output: not run: 23-25, 28-29, 40-42, 48; branches 14 of 18, one side never taken: 19, 39, 47, 52
// #output: coverage: tests/cases/run/_modules/blocks.bsl: 5 of 6 lines (83.3%); not run: 8
import std.io;
import ._modules.blocks;

fn classify(x: i32) i32 {
    if (x > 10) {
        return 1;
    }
    return 0;
}

fn first_negative(xs: []const i32) ?usize {
    for x, i in xs, [0..) {
        if (x < 0) return i;
    }
    // 没有负数
    var none: ?usize = null;
    none = null;
    return none;
}

fn never() void {
    io.print("never\n");
}

pub fn main() void {
    const xs = [_]i32{ 3, 20, -1, 30, 5 };
    var big: u32 = 0;
    var small: u32 = 0;
    for x in xs {
        if (classify(x) == 1 and x > 0) big += 1 else small += 1;
    }
    if (first_negative(&xs) == null) {
        io.print("all positive\n");
        io.print("done\n");
        return;
    }
    var sum: i32 = 0;
    blocks.each(xs[0..3], |x| => {
        sum += x;
        if (x > 100) {
            io.print("huge\n");
        }
    });
    sum -= 13;
    const n = if (big > 1) big else small;
    io.print($"big {n} small {small} sum {sum}\n");
    io.print("done\n");
}
