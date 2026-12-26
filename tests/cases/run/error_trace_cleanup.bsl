// #release
// #exit: 1
// #output: error.broken
// #output: error_trace_cleanup.bsl:24  open
// #output: error_trace_cleanup.bsl:30  pass
// #output: error_trace_cleanup.bsl:35  late
// #output: error_trace_cleanup.bsl:43  main
// #not-output: drop
// 出错以后跑的 defer / errdefer 里处理掉的错误、更早处理掉的，都不混进打出来的来路；函数算出来的错误（return code(n)）也从头记
fn code(n: u32) anyerror {
    return if (n == 1) error.busy else error.gone;
}

fn drop(n: u32) !void {
    if (n != 0) return code(n);
}

fn sweep() void {
    for i in [0 as u32..40) { drop(1 + i % 2) catch {}; }
}

fn open(bad: bool) !u32 {
    defer sweep();
    if (bad) return error.broken;
    return 3;
}

fn pass(bad: bool) !u32 {
    defer sweep(); // 直接转交：成功和失败走同一句
    return open(bad);
}

fn late() !u32 {
    errdefer sweep();
    const n = try pass(true);
    return n + 1;
}

pub fn main() !void {
    sweep();
    drop(2) catch {};
    _ = pass(false) catch 0;
    const n = try late();
    _ = n;
}
