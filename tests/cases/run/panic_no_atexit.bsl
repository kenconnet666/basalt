// panic 以后不跑 atexit 和 C++ 的静态析构（运行时的 bs_exit_after_panic）：别的线程这时还在跑，析构它们正用着的东西会卡住——
// 用例运行器里编运行时的线程 panic，exit 析构 LLVM 的线程池时等着进程内的 lld，整个进程卡住（2026-12-13）。
// atexit 登记的函数要是跑了，退出码就是 7 不是 101
// #exit: 101
// #output: panic: boom
extern fn atexit(f: *fn () void) i32;
extern fn _exit(code: i32) noreturn;

fn on_exit() void {
    _exit(7);
}

pub fn main() void {
    _ = atexit(on_exit);
    #panic("boom");
}
