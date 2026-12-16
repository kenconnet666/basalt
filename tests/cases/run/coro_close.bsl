// 没启动不登记，正常结束和提前销毁都只调用一次，能读到挂起时的局部变量。
// #output: idle 0
// #output: early 21
// #output: done 31
import std.io;
import std.core.co;

var log: u32 = 0;

async fn values() co.Gen(u32) {
    #coro_on_close(|| => { log = log * 10 + 1; });
    var state: u32 = 0;
    #coro_on_close(|| => { log = log * 10 + state; });
    state = 2;
    yield 8;
    state = 3;
}

pub fn main() void {
    var idle = values();
    idle.deinit();
    io.print($"idle {log}\n");
    co.with_generator(values(), |it| => {
        _ = it.next();
        return;
    });
    io.print($"early {log}\n");
    log = 0;
    for x in values() { _ = x; }
    io.print($"done {log}\n");
}
