// 热重载：改了的函数读写线程局部变量也能补（Windows 的补丁 DLL 拿不到 exe 的 TLS，经 exe 导出的取地址函数“名字.tls_addr”；
// 以前提示重起）；线程局部变量留在原地（calls 接着数）
// #slow：热重载：等补丁编好装上（长），不进 CI
// #hot: return "hello"; => return "patched";
// #output: 0 hello
// #output: hot: patched 1 function
// #output: hot_tls.greeting
// #output: patched (calls kept counting: true)
import std.core.io;
import std.core.thread;
import std.core.time;
import std.core.mem;

threadlocal var calls: u32 = 0;

fn greeting() []const u8 {
    calls += 1; // 改了的函数里读写线程局部变量
    return "hello";
}

pub fn main() void {
    io.print($"0 {greeting()}\n");
    var i: u32 = 0;
    while (i < 1200 and !mem.eql(greeting(), "patched")) : (i += 1) thread.sleep(time.Duration.from_ms(50));
    const before = calls;
    _ = greeting();
    io.print($"{greeting()} (calls kept counting: {calls == before + 2})\n");
}
