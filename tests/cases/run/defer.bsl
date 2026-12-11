// defer 在多个出口：return（返回值在 defer 之前算好）、break、continue、块正常走完；倒序跑
// #output: early: enter a b leave
// #output: late: enter a c b2 b leave
// #output: loop: 0 d0 1 d1 skip d2 3 d3 stop d4 done
// #output: result = 7
import std.core.io;

var counter: i32 = 0;

fn steps(early: bool) void {
    io.print("enter");
    defer io.println(" leave");
    defer io.print(" b");
    io.print(" a");
    if (early) return;
    io.print(" c");
    // 正常走到末尾：倒序跑 b2、b、leave
    defer io.print(" b2");
}

fn loop() void {
    var i: u32 = 0;
    while (i < 10) : (i += 1) {
        defer {
            io.print($" d{i}");
        }
        if (i == 2) {
            io.print(" skip");
            continue;
        }
        if (i == 4) {
            io.print(" stop");
            break;
        }
        io.print($" {i}");
    }
    io.println(" done");
}

fn result() i32 {
    counter = 7;
    defer counter += 100;
    return counter;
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
