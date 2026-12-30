// #release
// continue :sw 常数：直接进那个分支——离开的分支里登记的清理先跑，区间、else 都认得，外面的循环不受影响
// #output: a1 -1 b7 c9 else200 a2 -2 done
// #output: 0:in 1:in 2:out
// #output: total 60
// #output: 3 2 1 zero
import std.io;

@inline(.never)
fn walk() void {
    var n: u32 = 0;
    sw: switch (1 as u8) {
        1, 3 => {
            n += 1;
            io.print($"a{n} ");
            defer io.print($"-{n} ");
            if (n == 1) continue :sw 7;
            continue :sw 0;
        },
        in [5..8] => {
            io.print("b7 ");
            continue :sw 9;
        },
        9 => {
            io.print("c9 ");
            continue :sw 200;
        },
        0 => io.println("done"),
        else => {
            io.print("else200 ");
            continue :sw 3;
        },
    }
}

const Step = enum { check, inside, outside };

fn nested() void {
    for i in [0 as u32 .. 3) {
        sw: switch (Step.check) {
            .check => {
                if (i == 2) continue :sw .outside;
                continue :sw .inside;
            },
            .inside => {
                io.print($"{i}:in ");
                continue; // 外面的循环
            },
            .outside => io.println($"{i}:out"),
        }
    }
}

// 指令表：跳到知道的、跳到跑起来才知道的混着
fn run(code: []const u8) u32 {
    var pc: usize = 0;
    var total: u32 = 0;
    sw: switch (code[0]) {
        'a' => {
            total += 10;
            pc += 1;
            continue :sw code[pc];
        },
        'b' => {
            total += 10;
            continue :sw 'a';
        },
        else => {},
    }
    return total;
}

fn down(from: u32) void {
    var n = from;
    sw: switch (Step.inside) {
        .inside => {
            if (n == 0) continue :sw .outside;
            io.print($"{n} ");
            n -= 1;
            continue :sw .inside; // 自己跳自己：一个循环
        },
        .outside => io.println("zero"),
        .check => unreachable,
    }
}

pub fn main() void {
    walk();
    nested();
    io.println($"total {run("ababz")}");
    down(3);
}
