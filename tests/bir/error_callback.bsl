const AllocError = enum { out_of_memory };
const ServiceError = enum { unavailable };
const Result = u32 | !AllocError;

fn allocate() Result {
    return error.out_of_memory;
}

fn run(action: Fn() Result) Result {
    return action();
}

// 第一次失败在这里恢复，不能向入口输出，也不能混入下一次失败的来源。
fn recovered() u32 {
    const value = allocate() catch return 42;
    return value;
}

fn serve() void | !ServiceError {
    if (recovered() != 42) unreachable;
    _ = run(|| => allocate()) catch return error.unavailable;
    return;
}

pub fn main() void | !ServiceError {
    return serve();
}
