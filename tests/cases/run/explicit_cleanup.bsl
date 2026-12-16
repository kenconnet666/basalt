// 多个出口显式清理：返回值先保存，break 和 continue 之前调用清理函数
// #output: early: enter a b leave
// #output: late: enter a c b2 b leave
// #output: loop: 0 d0 1 d1 skip d2 3 d3 stop d4 done
// #output: result = 7
import std.io;

var counter: i32 = 0;

fn steps(early: bool) void {
    io.print("enter");
    io.print(" a");
    if (early) { io.print(" b"); io.println(" leave"); return; };
    io.print(" c");
    // 正常走到末尾：倒序跑 b2、b、leave
    io.print(" b2");
    io.print(" b");
    io.println(" leave");
}

fn loop() void {
    var i: u32 = 0;
    while (i < 10) : (i += 1) {
        const release: Fn() void = || => {
            io.print($" d{i}");
        };
        if (i == 2) {
            io.print(" skip");
            release();
            continue;
        }
        if (i == 4) {
            io.print(" stop");
            release();
            break;
        }
        io.print($" {i}");
        release();
    }
    io.println(" done");
}

fn result() i32 {
    counter = 7;
    const exit_value = counter;
    counter += 100;
    return exit_value;
}

pub fn main() void {
    io.print("early: ");
    steps(true);
    io.print("late: ");
    steps(false);
    io.print("loop:");
    loop();
    io.println($"result = {result()}");
}
