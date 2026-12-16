// 直接路径和 BIR 都要按值传递。不能把循环上一次的载荷或外部可写存储当成不可变快照。
import std.io;
import std.core.mem;

const Pair = struct { a: i32, b: i32 };
const Failure = enum { missing };
const Result = Pair | Failure | null;
const Kind = enum(i16) { empty = -9, point = 23, text = 108 };
const Value = union(Kind) { text: []const u8, point: Pair, empty };

@inline(.never)
fn make(n: i32) Result {
    if n == 0 {
        return null;
    }
    if n < 0 {
        return Failure.missing;
    }
    return Pair{ .a = n, .b = n + 1 };
}

@inline(.never)
fn decode(r: Result) i32 {
    return switch r {
        Failure e => if (e == Failure.missing) -1 else -2,
        null => 0,
        Pair p => p.a + p.b,
    };
}

@inline(.never)
fn repeat(n: u32) i32 {
    var x = make(1);
    var y = make(5);
    for i in [0..n) {
        const saved = x;
        x = y;
        y = saved;
        if i == 3 {
            continue;
        }
    }
    return decode(x) * 100 + decode(y);
}

@inline(.never)
fn select(n: i32) Result {
    return if (n > 3) make(n) else make(-n);
}

@inline(.never)
fn replace(p: *Result) Result {
    const exit_value: Result = p.*;
    p.* = make(-1);
    return exit_value;
}

@inline(.never)
fn sum(a: Result, b: Result) i32 {
    return decode(a) + decode(b);
}

@inline(.never)
fn snapshot(p: *Result) i32 {
    const before = p.*;
    p.* = make(6);
    return sum(before, before) + decode(p.*);
}

@inline(.never)
fn tagged(n: i32) Value {
    if n == 0 {
        return .empty;
    }
    if n < 0 {
        return Value{ .text = "abc" };
    }
    return Value{ .point = .{ .a = n, .b = 4 } };
}

@inline(.never)
fn measure(v: Value) i32 {
    return switch v {
        .empty => 0,
        .point => |p| p.a * p.b,
        .text => |s| s.len as i32,
    };
}

@inline(.never)
fn checked(v: Value) i32 {
    const active = v.point;
    return active.a;
}

@inline(.never)
fn swap(p: Pair) Pair {
    return .{ .a = p.b, .b = p.a };
}

@inline(.never)
fn indirect(f: *fn (Pair) Pair, p: Pair) i32 {
    const reversed = f(p);
    return reversed.a * 10 + reversed.b;
}

pub fn main() anyerror!void {
    if indirect(swap, .{ .a = 2, .b = 7 }) != 72 {
        return error.callback;
    }
    const a = mem.c_allocator();
    var args = io.process.args(a) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        if args.list.len > 1 {
            _ = checked(tagged(0));
        }
        if decode(select(5)) != 11 or decode(select(0)) != 0 or decode(select(1)) != -1 {
            break :finish error.choice;
        }
        var slot = make(2);
        if snapshot(&slot) != 23 or decode(replace(&slot)) != 13 or decode(slot) != -1 {
            break :finish error.alias;
        }
        if checked(tagged(6)) != 6 or measure(tagged(-1)) != 3 or measure(tagged(4)) != 16 or measure(tagged(0)) != 0 {
            break :finish error.tag;
        }
        for n in [0..64] {
            const want: i32 = if (n % 2 == 0) 311 else 1103;
            if repeat(n as u32) != want {
                break :finish error.swap;
            }
        }
        io.println("aggregates ok");
        break :finish null;
    };
    args.deinit(a);
    if (failed_with) |failure| return failure;
}
