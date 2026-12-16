// main 交出错误：错误名经 semihosting 打出来，退出码 1（同宿主上的 bs_report_error）
// #targets: thumbv7m-none
// #exit: 1
// #output: error.bad_input
const E = error{bad_input};

fn check(n: u32) E!u32 {
    if (n > 10) return error.bad_input;
    return n;
}

pub fn main() anyerror!void {
    _ = check(#black_box(11 as u32)) catch |err| return err;
}
