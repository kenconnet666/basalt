// 局部地址在分支、回边和清理体中保持一致，按值传递的副本不能跟着变。
import std.io;
import std.core.mem;

const Pair = struct { x: u32, y: u32 };
const Frame = struct { first: Pair, second: Pair };
const Failure = error{bad};

@inline(.never)
fn add(p: *u32, n: u32) void {
    p.* += n;
}

@inline(.never)
fn read(p: *const u32) u32 {
    return p.*;
}

@inline(.never)
fn parameter(input: u32) u32 {
    const offset = input + 3;
    return read(&input) + read(&offset);
}

@inline(.never)
fn aliases(n: u32) u32 {
    @align(64) var total = parameter(n);
    const ref = &total;
    add(ref, 7);
    total += 5;
    return read(ref) + total;
}

@inline(.never)
fn branch(flag: bool) u32 {
    var current: u32 = 2;
    if (flag) {
        add(&current, 8);
    } else {
        current = 19;
    }
    return current + 1;
}

@inline(.never)
fn iterations(n: u32) u32 {
    var counter: u32 = 5;
    var sum: u32 = 0;
    for i in [0..n) {
        if (i % 2 == 0) {
            add(&counter, 4);
            continue;
        }
        counter += 3;
        sum += counter;
    }
    return sum * 100 + counter;
}

@inline(.never)
fn record(n: u32) u32 {
    var frame = Frame{ .first = .{ .x = n, .y = 7 }, .second = .{ .x = 3, .y = 1 } };
    const ref = &frame.first.y;
    const before = frame;
    frame.first = frame.second;
    frame.second.x += 4;
    add(ref, 10);
    return before.first.y * 1000 + frame.first.y * 10 + frame.second.x;
}

@inline(.never)
fn fields(n: u32) u32 {
    var p = Pair{ .x = 0, .y = 3 };
    p.x = n;
    p.y += p.x;
    return p.y;
}

@inline(.never)
fn leave(out: *u32, fail: bool) Failure!u32 {
    var n: u32 = 13;
    const outcome: Failure!u32 = if (fail) error.bad else n;
    if (fail) add(&n, 2);
    add(&n, 7);
    out.* = n;
    return outcome;
}

@inline(.never)
fn assigned(n: u32) u32 {
    var result: u32 = undefined;
    result = n;
    return result;
}

const Row = [3]u32;
const Grid = struct { cells: [2]Row };

@inline(.never)
fn change(values: []u32) void {
    values[1] += 2;
}

@inline(.never)
fn by_value(row: Row) u32 {
    return row[1];
}

@inline(.never)
fn matrix(at: usize) u32 {
    var grid = Grid{ .cells = .{ .{ 1, 2, 3 }, .{ 4, 5, 6 } } };
    const backup = grid.cells[1];
    const cells = grid.cells[1][1..];
    cells[0] = 20;
    change(&grid.cells[1]);
    const ptr = &grid.cells[1][at];
    add(ptr, 1);
    return by_value(backup) * 100 + grid.cells[1][at] + cells[0];
}

@inline(.never)
fn next(index: *usize) usize {
    const n = index.*;
    index.* += 1;
    return n;
}

@inline(.never)
fn ordered() u32 {
    var values = [_]u32{ 4, 7, 12 };
    var i: usize = 0;
    values[next(&i)] += values[next(&i)];
    return values[0] * 100 + i as u32;
}

@inline(.never)
fn in_bounds(i: usize) u32 {
    const data = [_]u32{ 1, 2, 3 };
    return data[i];
}

@inline(.never)
fn view_length(end: usize) usize {
    var data: [5]u8 = undefined;
    data[0] = 9;
    return data[1..end].len;
}

@layout(.packed)
const Packet = struct { header: u8, data: [2]u32 };

@inline(.never)
fn volatile_array(p: *volatile Packet, i: usize) void {
    p.data[i] += 1;
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var args = io.process.args(a) catch |err| return err;
    const n = args.list.len;
    args.deinit(a);
    if (n == 2) {
        _ = in_bounds(3);
    }
    if (args.list.len == 3) {
        _ = view_length(6);
    }
    var packet = Packet{ .header = 42, .data = .{ 5, 6 } };
    volatile_array(&packet, 1);
    if (packet.header != 42 or packet.data[1] != 7) {
        return error.packed_value;
    }
    if (matrix(1) != 546 or ordered() != 1102 or view_length(4) != 3 or in_bounds(1) != 2) {
        return error.array;
    }
    if (aliases(4) != 46 or branch(true) != 11 or branch(false) != 20) {
        return error.alias;
    }
    if (iterations(0) != 5 or iterations(5) != 3123) {
        return error.loop;
    }
    if (record(2) != 7117 or fields(10) != 13 or assigned(53) != 53) {
        return error.record;
    }
    var got: u32 = 0;
    const value = leave(&got, false) catch |err| return err;
    if (value != 13 or got != 20) {
        return error.saved_value;
    }
    if (leave(&got, true)) |_| return error.expected else |_| {}
    if (got != 22) {
        return error.cleanup;
    }
    io.println("slots ok");
}
