// 带标签的 switch 当解释器：每个分支都 continue / return 了，后面不用再写 return；值比一个字节宽的、有负的、有区间的、有 else 的都对。
// release 档的分派走一张块地址的表（tests/codegen 查它，也把这个文件按 release 跑一遍）
// #output: 3628800 in 32 steps
// #output: 4 -1 13
// #output: 3 5
import std.io;

const Op = enum(u8) { set, count, mul, dec, again, stop = 200 };
const Ins = struct { op: Op, arg: u64 = 0 };

fn run(code: []const Ins, steps: *u32) u64 {
    var a: u64 = 0;
    var n: u64 = 0;
    var pc: usize = 0;
    sw: switch (code[0].op) {
        .set => { a = code[pc].arg; pc += 1; steps.* += 1; continue :sw code[pc].op; },
        .count => { n = code[pc].arg; pc += 1; steps.* += 1; continue :sw code[pc].op; },
        .mul => { a *= n; pc += 1; steps.* += 1; continue :sw code[pc].op; },
        .dec => { n -= 1; pc += 1; steps.* += 1; continue :sw code[pc].op; },
        .again => { pc = if (n != 0) code[pc].arg as usize else pc + 1; steps.* += 1; continue :sw code[pc].op; },
        .stop => return a,
    }
}

fn wide(first: i32) i32 {
    var n: i32 = 0;
    var x = first;
    sw: switch (x) {
        -300 => { n += 1; x = 7; continue :sw x; },
        in [5..9] => { n += 2; x += 3; continue :sw x; },
        1000 => { n += 4; x = 5000; continue :sw x; },
        5000 => { n += 5; x = if (n > 10) 1 else -300; continue :sw x; },
        else => return if (n == 0) -1 else n + 1,
    }
}

const Mode = enum(i8) { low = -100, mid = 0, high = 90 };

fn modes(first: Mode, left0: u32) u32 {
    var left = left0;
    var n: u32 = 0;
    sw: switch (first) {
        .low => { n += 1; if (left == 0) return n; left -= 1; const to: Mode = if (left % 2 == 0) .mid else .high; continue :sw to; },
        .mid => { n += 2; if (left == 0) return n; left -= 1; const to: Mode = if (left % 2 == 0) .high else .low; continue :sw to; },
        .high => { n += 3; if (left == 0) return n; left -= 1; const to: Mode = if (left % 2 == 0) .low else .mid; continue :sw to; },
    }
}

pub fn main() void {
    const factorial = [_]Ins{
        .{ .op = .set, .arg = 1 }, .{ .op = .count, .arg = 10 }, .{ .op = .mul }, .{ .op = .dec }, .{ .op = .again, .arg = 2 },
        .{ .op = .stop }
    };
    var steps: u32 = 0;
    const got = run(&factorial, &steps);
    io.println($"{got} in {steps} steps");
    io.println($"{wide(-300)} {wide(77)} {wide(1000)}");
    io.println($"{modes(.low, 1)} {modes(.mid, 2)}");
}
