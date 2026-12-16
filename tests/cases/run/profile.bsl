// std.core.prof（第八批）：不开 --profile 时区段、帧、曲线都是空的（编译期去掉、不链 Tracy），程序照常跑；
// 开了的（// #profile）编进 Tracy 的客户端，没有界面连上时也照常跑完（run/profile_on）
// #output: sum 4950
// #output: done
import std.io;
import std.core.prof;

fn work(n: u32) u32 {
    var z = prof.zone(#src(), "work");
    var s: u32 = 0;
    for i in [0..n) { s += i as u32; }
    const exit_value = s;
    z.deinit();
    return exit_value;
}

pub fn main() void {
    prof.thread_name("main");
    const s = work(100);
    prof.plot("sum", s as f64);
    prof.message("finished");
    prof.frame();
    io.print($"sum {s}\ndone\n");
}
