// #release
// #not: wasm32（wasm 不能切栈（有栈协程））
// #exit: 101
// #output: co.Coroutine.result: canceled before start
// 刚复用的栈上可能还留有上一个结果。未启动就取消的协程不能取值。
import std.core.co;

fn get() u32 {
    return 42;
}

pub fn main() void {
    var first = co.spawn(.{}, get, .{}) catch unreachable;
    first.resume();
    if (first.result() != 42) unreachable;
    first.deinit();
    var second = co.spawn(.{}, get, .{}) catch unreachable;
    second.cancel();
    _ = second.result();
    second.deinit();
}
