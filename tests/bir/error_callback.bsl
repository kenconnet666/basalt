// 回调里出的错误经 lambda、run 交上去，
// 在 serve 里换成 error.unavailable 接着往上交；
// 追踪里每层都在。

fn allocate() !u32 {
    return error.out_of_memory;
}

fn run(action: Fn() !u32) !u32 {
    return action();
}

// 第一次失败在这里恢复，不能向入口输出，也不能混入下一次失败的来源。
fn recovered() u32 {
    const value = allocate() catch return 42;
    return value;
}

fn serve() !void {
    if (recovered() != 42) unreachable;
    _ = run(|| => allocate()) catch return error.unavailable;
    return;
}

pub fn main() !void {
    return serve();
}
