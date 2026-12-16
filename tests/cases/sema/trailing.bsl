// return 只退出 lambda，返回值必须符合回调类型。循环控制也不能越过回调。
fn apply(body: Fn() void) void {
    body();
}

fn test_boundaries() u32 {
    apply(|| => {
        return 1; // #error(S002): returns void
    });
    while (true) {
        apply(|| => {
            break; // #error(S013): outside
        });
        break;
    }
    return 2;
}
