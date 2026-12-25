// 按字节紧排，第二个字段没有自然对齐。通过 volatile 指针读写，每次只访问一次。
import std.io;
import std.core.mem;

@layout(.packed)
const Packet = struct { tag: u8, count: u32 };

@inline(.never)
fn update(p: *volatile Packet, delta: u32) void {
    p.count += delta;
}

@inline(.never)
fn position(counter: *usize) usize {
    counter.* += 1;
    return counter.*;
}

@inline(.never)
fn increment(items: []u32, counter: *usize) void {
    items[position(counter)] += 7;
}

// noalias：调用方保证两串不重叠。IR 里 dest 的指针带 noalias，发布版里这个循环成了一次 memcpy
@inline(.never)
fn blit(noalias dest: []u32, src: []const u32) void {
    for x, i in src, [0..) { dest[i] = x; }
}

@inline(.never)
fn at(items: []const u32, i: usize) u32 {
    return items[i];
}

@inline(.never)
fn sub(items: []u32, lo: usize, hi: usize) []u32 {
    return items[lo..hi];
}

@inline(.never)
fn pick(a: []u32, b: []u32, left: bool) []u32 {
    return if (left) a else b;
}

@inline(.never)
fn total(items: []const u32) u32 {
    var rest = items;
    var sum: u32 = 0;
    while (rest.len > 0) {
        sum += rest[0];
        rest = rest[1..];
    }
    return sum;
}

@inline(.never)
fn relay(items: []u32, left: bool) u32 {
    const part = pick(sub(items, 1, 3), items[3..], left);
    return total(part);
}

@inline(.never)
fn raw(items: [*]u32, i: usize) u32 {
    items[i] +%= 1;
    return items[i];
}

@inline(.never)
fn maybe(x: u32, keep: bool) ?u32 {
    return if (keep) x else null;
}

@inline(.never)
fn unwrap(x: ?u32) u32 {
    return x.!;
}

@inline(.never)
fn read_ptr(x: ?*const u32) u32 {
    return x.!.*;
}

@inline(.never)
fn narrow(x: u32) u8 {
    return x as u8;
}


@inline(.never)
fn lookup(items: []const u32, i: usize) !u32 {
    if (i >= items.len) return error.missing;
    return items[i];
}

@inline(.never)
fn relay_error(items: []const u32, i: usize) !u32 {
    const value = try lookup(items, i);
    return value + 1;
}

@inline(.never)
fn force(items: []const u32, i: usize) u32 {
    return lookup(items, i).!;
}

@inline(.never)
fn ensure(present: bool) !void {
    if (!present) return error.missing;
}

@inline(.never)
fn forward(present: bool) !void {
    try ensure(present);
}

@inline(.never)
fn absent(x: ?u32) bool {
    return x == null;
}

@inline(.never)
fn change(items: []u32, i: usize) void {
    if (i >= items.len) return;
    const ptr = items.ptr;
    ptr[i] = items[i] + 1;
}

@inline(.never)
fn or_return(value: ?u32) u32 {
    const x = value;
    if (x == null) return 41;
    return x + 1;
}

@inline(.never)
fn catch_return(items: []const u32, i: usize) u32 {
    const x = lookup(items, i) catch return 37;
    return x + 1;
}

@inline(.never)
fn recover(items: []const u32, i: usize) ?u32 {
    return lookup(items, i) catch null;
}

pub fn main() !void {
    const alloc = mem.c_allocator();
    var args = try io.process.args(alloc);
    const n = args.list.len;
    args.deinit(alloc);
    var packet = Packet{ .tag = 5, .count = 35 };
    update(&packet, 7);
    var array = [_]u32{ 1, 2, 3, 4, 5 };
    const items: []u32 = &array;
    var calls: usize = 0;
    var room = [_]u32{ 0, 0, 0 };
    blit(room[0..], items[0..3]);
    if (room[0] != 1 or room[2] != 3) return error.copied;
    increment(items, &calls);
    if (calls != 1 or items[1] != 9 or packet.count != 42 or packet.tag != 5) return error.writes;
    if (relay(items, true) != 12 or relay(items, false) != 9) return error.slices;
    if (raw(items.ptr, 4) != 6 or at(items, 4) != 6) return error.raw;
    if (maybe(12, false)) |_| return error.none;
    if (unwrap(maybe(42, true)) != 42 or read_ptr(&items[1]) != 9) return error.some;
    if (narrow(99) != 99 or (try relay_error(items, 1)) != 10) return error.normal;
    if (relay_error(items, 5)) |_| return error.unexpected else |err| {
        if (err != error.missing) return error.wrong;
    }
    if (force(items, 2) != 3 or !absent(null) or absent(1)) return error.condition;
    try forward(true);
    if (forward(false)) |_| return error.success else |err| {
        if (err != error.missing) return error.wrong;
    }
    if (or_return(null) != 41 or or_return(41) != 42) return error.optional;
    if (catch_return(items, 1) != 10 or catch_return(items, 5) != 37) return error.caught;
    if (!absent(recover(items, 5)) or unwrap(recover(items, 1)) != 9) return error.convert;
    change(items, items.len);
    change(items, 2);
    io.println($"memory {packet.count} {calls} {total(items)}");
    if (n == 2) io.println($"index {at(items,5)}");
    if (n == 3) io.println($"slice {sub(items,3,6).len}");
    if (n == 4) io.println($"optional {unwrap(null)}");
    if (n == 5) io.println($"pointer {read_ptr(null)}");
    if (n == 6) io.println($"cast {narrow(256)}");
    if (n == 7) _ = try relay_error(items, 10);
    if (n == 8) io.println($"force {force(items, 10)}");
}
