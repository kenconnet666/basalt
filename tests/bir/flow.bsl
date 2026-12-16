// 每条路径都用独立结果检查：即使两个生成器犯同一个错误也要失败。
import std.io;

@inline(.never)
fn stepped(end: u32) u32 {
    var i: u32 = 0;
    var sum: u32 = 0;
    while (i < end) : (i += 1) {
        if (i == 1) continue;
        if (i == 4) break;
        sum += i;
    }
    return sum * 10 + i;
}

@inline(.never)
fn nested(end: u32) u32 {
    var i: u32 = 0;
    var j: u32 = 0;
    var sum: u32 = 0;
    outer: while (i < end) : (i += 1) {
        j = 0;
        while (j < 3) : (j += 1) {
            if (i == 1 and j == 1) continue :outer;
            if (i == 3 and j == 2) break :outer;
            if (j == 1) continue;
            sum += i * 10 + j;
        }
        sum += 100;
    }
    return sum;
}

@inline(.never)
fn first(n: u32) u32 {
    const x: u32 = done: {
        if (n == 0) break :done 100;
        if (n == 1) break :done 200;
        break :done n;
    };
    return x + 1;
}

@inline(.never)
fn classify(s: []const u8, flag: bool) u32 {
    return switch (s) {
        "abc" => where (flag) 1,
        "abc" => 2,
        "ab", "b" => 3,
        else => 4,
    };
}

const State = enum { start, step, stop };

@inline(.never)
fn machine(n: u32) u32 {
    var result: u32 = 0;
    run: switch (State.start) {
        .start => continue :run .step,
        .step => {
            if (result == n) continue :run .stop;
            result += 1;
            continue :run .step;
        },
        .stop => result += 10,
    }
    return result;
}

@inline(.never)
fn spin(n: u32) u32 {
    var i: u32 = 0;
    while (true) {
        if (i == n) break;
        i += 1;
    }
    return i;
}

@inline(.never)
fn one_more(x: u32) u32 {
    return x + 1;
}

@inline(.never)
fn scoped_values(n: u32) u32 {
    var sum: u32 = 0;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const item = one_more(i);
        if (item == 2) continue;
        sum += item;
    }
    return sum + n;
}

@inline(.never)
fn inclusive(begin: u8, end: u8) u32 {
    var total: u32 = 0;
    for (begin..=end) |i| {
        if (i == 255) continue;
        total += i;
    }
    return total;
}

@inline(.never)
fn slice_sum(xs: []const u32) u32 {
    var sum: u32 = 0;
    for (xs, 0..) |v, i| {
        if (i == 1) continue;
        if (v == 0) break;
        sum += v;
    }
    return sum;
}

pub fn main() !void {
    if (stepped(0) != 0 or stepped(2) != 2 or stepped(3) != 23 or stepped(8) != 54) return error.step;
    if (nested(0) != 0 or nested(1) != 102 or nested(2) != 112 or nested(6) != 284) return error.nested;
    if (first(0) != 101 or first(1) != 201 or first(2) != 3) return error.choice;
    if (classify("abc", true) != 1 or classify("abc", false) != 2 or classify("b", true) != 3 or classify("", true) != 4) return error.guard;
    if (machine(0) != 10 or machine(32) != 42 or spin(0) != 0 or spin(127) != 127) return error.jump;
    if (scoped_values(3) != 7 or scoped_values(0) != 0) return error.scope;
    if (inclusive(253, 255) != 507 or inclusive(255, 255) != 0 or inclusive(15, 8) != 0) return error.range;
    if (slice_sum(&.{ 1, 10, 4, 0, 7 }) != 5) return error.slice;
    io.println("flow ok");
}
