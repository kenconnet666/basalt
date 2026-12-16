// 每条路径都用独立结果检查：即使两个生成器犯同一个错误也要失败。
import std.io;
import std.core.mem;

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
    const x: u32 = if (n == 0) 100 else if (n == 1) 200 else n;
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
    for i in [begin..end] {
        if (i == 255) continue;
        total += i;
    }
    return total;
}

@inline(.never)
fn slice_sum(xs: []const u32) u32 {
    var sum: u32 = 0;
    for v, i in xs, [0..) {
        if (i == 1) continue;
        if (v == 0) break;
        sum += v;
    }
    return sum;
}

// 记录清理执行顺序。返回值必须先求值，外层跳转只清理实际离开的作用域。
var trace: u64 = 0;

@inline(.never)
fn note(digit: u64) void {
    trace = trace * 10 + digit;
}

const Problem = error{bad};

@inline(.never)
fn checked(fail: bool) Problem!u32 {
    if (fail) return error.bad;
    return 42;
}

@inline(.never)
fn forward(fail: bool) Problem!u32 {
    const value = checked(fail);
    note(3);
    if (value) |_| {} else |err| {
        if (err == error.bad) note(2);
    }
    note(1);
    return value;
}

@inline(.never)
fn propagate(fail: bool) Problem!u32 {
    const value = checked(fail);
    note(5);
    if (value) |n| return n else |err| {
        note(4);
        return err;
    }
}

@inline(.never)
fn cleanup() u64 {
    var i: u32 = 0;
    outer: while (i < 3) : (i += 1) {
        while (true) {
            if (i == 0) { note(2); note(1); continue :outer; };
            note(2);
            note(1);
            break :outer;
        }
    }
    const exit_value = trace;
    note(9);
    return exit_value;
}

@inline(.never)
fn next_item(n: u32) ?u32 {
    if (n >= 5) return null;
    return n + 1;
}

// 内外层均使用捕获步进。带标签的 continue 只能执行外层步进。
@inline(.never)
fn captures() u32 {
    var cursor: ?u32 = 1;
    var sum: u32 = 0;
    outer: while (cursor) |row| : (cursor = next_item(row)) {
        if (row == 2) continue;
        var inner: ?u32 = 1;
        while (inner) |column| : (inner = next_item(column)) {
            if (column == 2) continue;
            if (column == 4) continue :outer;
            sum += row * 10 + column;
        }
    }
    return sum;
}

@inline(.never)
fn branch_exit(n: u8) u8 {
    return switch (n) {
        0 => 3,
        else => {
            if (n == 1) return 5;
            return 7;
        },
    };
}

@inline(.never)
fn paired(xs: []const u32, ys: []const u32) u32 {
    var sum: u32 = 0;
    for x, y in xs, ys {
        sum += x * y;
    }
    return sum;
}

@inline(.never)
fn stop_if(mode: usize, message: []const u8) void {
    if (mode == 3) #panic(message);
    if (mode == 4) #trap();
}

@inline(.never)
fn may_fail(fail: bool) Problem!void {
    if (fail) return error.bad;
}

@inline(.never)
fn counted_failures(flag: bool) u32 {
    var count: u32 = 0;
    for i in [0..4) {
        may_fail(i == 2) catch { count += 10; };
        if (flag) may_fail(i != 0) catch { count += 1; };
    }
    return count;
}

@inline(.never)
fn exit_code(code: u8) noreturn {
    io.process.exit(code);
}

@inline(.never)
fn choose_exit(mode: usize, stop: *fn (u8) noreturn) u8 {
    if (mode == 6) stop(38);
    const item: ?u8 = if (mode == 5) null else 7;
    return item orelse exit_code(37);
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var args = io.process.args(a) catch |err| return err;
    const n = args.list.len;
    args.deinit(a);
    stop_if(n, "explicit panic");
    if (choose_exit(n, exit_code) != 7) return error.choose_exit;
    if (captures() != 276) return error.captures;
    if (counted_failures(false) != 10 or counted_failures(true) != 13) return error.changed;
    if (branch_exit(0) != 3 or branch_exit(1) != 5 or branch_exit(2) != 7) return error.branch_exit;
    const left = [_]u32{ 1, 2 };
    const right = [_]u32{ 4, 5, 6 };
    // 首个序列较短，关闭长度检查时仍在两个数组的范围内。
    if (paired(&left, right[0 .. if (n == 2) 3 else 2]) != 14) return error.paired;
    if (stepped(0) != 0 or stepped(2) != 2 or stepped(3) != 23 or stepped(8) != 54) return error.step;
    if (nested(0) != 0 or nested(1) != 102 or nested(2) != 112 or nested(6) != 284) return error.nested;
    if (first(0) != 101 or first(1) != 201 or first(2) != 3) return error.choice;
    if (classify("abc", true) != 1 or classify("abc", false) != 2 or classify("b", true) != 3 or classify("", true) != 4) return error.guard;
    if (machine(0) != 10 or machine(32) != 42 or spin(0) != 0 or spin(127) != 127) return error.jump;
    if (scoped_values(3) != 7 or scoped_values(0) != 0) return error.scope;
    if (inclusive(253, 255) != 507 or inclusive(255, 255) != 0 or inclusive(15, 8) != 0) return error.range;
    if (slice_sum(&.{ 1, 10, 4, 0, 7 }) != 5) return error.slice;
    if (cleanup() != 2121 or trace != 21219) return error.cleanup;
    trace = 0;
    if ((forward(false) catch |cause| return cause) != 42 or trace != 31) return error.normal;
    trace = 0;
    if (forward(true)) |_| return error.expected else |_| {}
    if (trace != 321) return error.failed;
    trace = 0;
    if (propagate(true)) |_| return error.expected else |_| {}
    if (trace != 54) return error.propagated;
    trace = 0;
    if ((propagate(false) catch |cause| return cause) != 42 or trace != 5) return error.returned;
    io.println("flow ok");
}
