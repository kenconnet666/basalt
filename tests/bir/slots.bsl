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

// 长度由类型确定，仍需依次计算基址、下标及其边界检查，不能为取长度读取数组内容。
@inline(.never)
fn make_row(calls: *usize) Row {
    calls.* += 1;
    return .{ 4, 5, 6 };
}

@inline(.never)
fn returned_item(start: usize) u32 {
    var calls = start;
    const v = make_row(&calls)[next(&calls)];
    return v * 10 + calls as u32;
}

@inline(.never)
fn pair_array(n: u32) [2]Pair {
    return .{ .{ .x = 2, .y = n }, .{ .x = n, .y = 9 } };
}

@inline(.never)
fn returned_field(n: u32, index: usize) u32 {
    return pair_array(n)[index].x;
}

@inline(.never)
fn row_length(rows: []const Row, index: usize) usize {
    return rows[index].len;
}

@inline(.never)
fn lengths() usize {
    const rows = [_]Row{.{ 1, 2, 3 }};
    var count: usize = 0;
    const first = rows[next(&count)].len;
    const second = make_row(&count).len;
    return count * 100 + first * 10 + second;
}

@inline(.never)
fn volatile_length(rows: [*]volatile Row, calls: *usize) usize {
    return rows[next(calls)].len;
}

@layout(.packed)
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
    if (n == 3) {
        _ = view_length(6);
    }
    var rows = [_]Row{.{ 7, 8, 9 }};
    if (n == 4) { _ = row_length(&rows, 1); }
    if (n == 5) { _ = returned_item(2); }
    if (returned_item(0) != 52 or returned_item(1) != 63 or returned_field(44, 1) != 44) return error.returned_array;
    var calls: usize = 0;
    if (volatile_length(&rows as [*]volatile Row, &calls) != 3 or calls != 1) return error.volatile_length;
    const compile_length = comptime lengths();
    if (compile_length != 233 or lengths() != compile_length or row_length(&rows, 0) != 3) return error.length;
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
