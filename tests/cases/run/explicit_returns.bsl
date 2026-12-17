// inline 可以作标识符。嵌套调用按源码顺序各算一次，明确退出时执行清理。
// #output: paths 123 1243
// #release
import std.io;

const Failure = error{stop};
var trace: u32 = 0;

fn step(n: u32, fail: bool) Failure!u32 {
    trace = trace * 10 + n;
    if (fail) {
        return error.stop;
    }
    return n;
}

fn add(a: u32, b: u32) u32 {
    return a + b;
}

fn nested(fail: bool) Failure!u32 {
    const run_nested: Fn() Failure!u32 = || => {
        const tried = step(1, false) catch |err| return err;
        const inline = add(tried, step(2, fail) catch |err| return err);
        return inline;
    };
    const outcome = run_nested();
    if (outcome) |_| {} else |_| { trace = trace * 10 + 4; }
    trace = trace * 10 + 3;
    return outcome;
}

pub fn main() anyerror!void {
    const sum = nested(false) catch |err| return err;
    const ok = trace;
    trace = 0;
    if (nested(true)) |_| {
        return error.expected;
    } else |err| {
        if (err != error.stop) {
            return error.wrong;
        }
    }
    if (sum != 3 or ok != 123 or trace != 1243) {
        return error.order;
    }
    io.println($"paths {ok} {trace}");
}
