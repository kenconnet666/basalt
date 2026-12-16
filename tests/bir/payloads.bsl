// 多分量载荷穿过参数、返回、分支和回边。可选值按引用捕获时必须修改原对象。
import std.io;
import std.core.mem;
import std.core.collections.{List};

const ReadError = error{missing};
const Item = struct { id: u32, name: []const u8, pair: [2]u32 };
const Reason = enum { empty };
const Reply = Item | !Reason | null;

@inline(.never)
fn maybe_view(bytes: []u8, present: bool) ?[]u8 {
    if (!present) return null;
    return bytes;
}

@inline(.never)
fn freeze(view: ?[]u8) ?[]const u8 {
    return view;
}

@inline(.never)
fn require_view(bytes: []u8, ok: bool) ReadError![]u8 {
    return maybe_view(bytes, ok) orelse return error.missing;
}

@inline(.never)
fn forward(bytes: []u8, ok: bool) anyerror![]const u8 {
    return require_view(bytes, ok);
}

@inline(.never)
fn nested(bytes: []u8, mode: u32) ReadError!?[]const u8 {
    if (mode == 0) return null;
    const got = require_view(bytes, mode == 1) catch |err| return err;
    return got;
}

@inline(.never)
fn record(n: u32, name: []const u8) ?Item {
    if (n == 0) return null;
    return .{ .id = n, .name, .pair = .{ n, n + 1 } };
}

@inline(.never)
fn result(n: u32) ReadError!Item {
    return record(n, "abc") orelse return error.missing;
}

@inline(.never)
fn choose(a: ?Item, b: ?Item, first: bool) ?Item {
    return if (first) a else b;
}

@inline(.never)
fn swap(a: ?Item, b: ?Item, count: u32) ?Item {
    var left = a;
    var right = b;
    for _ in [0..count) {
        const old = left;
        left = right;
        right = old;
    }
    return left;
}

@inline(.never)
fn borrow(n: u32) u32 {
    var item = record(n, "hello");
    if (item) |*value| {
        value.id += 10;
        value.pair[1] += 3;
    } else return 0;
    const saved = item.?;
    item.?.id += 1;
    return saved.id * 100 + item.?.id + item.?.pair[1];
}

@inline(.never)
fn mutate(view: ?[]u8) usize {
    var current = view;
    if (current) |*part| {
        part.* = part.*[1..];
        part.*[0] = 'Z';
    } else return 0;
    return current.?.len;
}

@inline(.never)
fn zeros(buf: []u8) ?[:0]const u8 {
    if (buf.len == 0) return null;
    buf[^1] = 0;
    return buf[0..^1] as [:0]const u8;
}

@inline(.never)
fn force_view(view: ?[]const u8) usize {
    return view.?.len;
}

@inline(.never)
fn force_item(n: u32) u32 {
    return result(n).!.id;
}

@inline(.never)
fn bridge(n: u32) Reply {
    if (n == 0) return null;
    const got = result(n - 1) catch return error.empty;
    return got;
}

@inline(.never)
fn classify(n: u32) u32 {
    const reply = bridge(n);
    if (reply is Item) { return reply.id; }
    if (reply is !Reason) { return 100; }
    return 200;
}

// 同一函数的多个空值出口共用调用方的返回槽。
@inline(.never)
fn large_exit(n: u32) ?[32768]u8 {
    if (n == 0) return null;
    if (n == 1) return null;
    return null;
}

@layout(.packed)
const Packed = struct { mark: u8, id: u32 };

@inline(.never)
fn packed_write(p: *volatile ?Packed) void {
    p.*.?.id += 1;
}

@inline(.never)
fn borrow_word(n: u32) u32 {
    var maybe: ?u32 = n;
    if (maybe) |*v| v.* += 4;
    return maybe.?;
}

@inline(.never)
fn borrow_volatile(p: *volatile ?Item) void {
    if (p.*) |*item| item.id += 3;
}

@inline(.never)
fn edit_pointer(n: u32) u32 {
    var item = record(n, "editable");
    const p = &item.?.id;
    p.* += 7;
    return item.?.id;
}

// 普通联合的类型分支既能按值读取，也能在分支里显式操作原对象。
@inline(.never)
fn lookup(found: bool) []const u8 | null {
    if (!found) { return null; }
    return "";
}

@inline(.never)
fn rename(id: u32) u32 {
    var reply = bridge(id);
    switch (reply) {
        Item => |*item| { item.id += 10; },
        !Reason => return 100,
        null => return 200,
    }
    return switch (reply) {
        Item item => item.id,
        !Reason => 0,
        null => 0,
    };
}

@inline(.never)
fn release_list(source: List(u32) | null, a: mem.Allocator) usize {
    var owned = source;
    switch (owned) {
        List(u32) => |*list| {
            const count = list.items.len;
            list.deinit(a);
            return count;
        },
        null => return 0,
    }
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var args = io.process.args(a) catch |err| return err;
    const argc = args.list.len;
    args.deinit(a);
    if (argc == 2) _ = force_view(null);
    if (argc == 3) _ = force_item(0);
    if (argc == 4) _ = nested(&.{}, 2) catch |err| return err;

    var data = [_]u8{ 'a', 'b', 'c', 'd' };
    if (maybe_view(&data, false) != null or freeze(maybe_view(&data, true)).? != "abcd") return error.view;
    if (maybe_view(data[0..0], true) == null) return error.empty_slice;
    if (forward(&data, false)) |_| return error.unexpected else |err| {
        if (err != error.missing) return error.wrong;
    }
    if (forward(&data, true).! != "abcd") return error.forward;
    if (nested(&data, 0).! != null or nested(&data, 1).!.? != "abcd") return error.nested;
    if (nested(&data, 2)) |_| return error.unexpected else |err| {
        if (err != error.missing) return error.wrong;
    }
    const one = record(1, "one");
    const two = record(2, "two");
    if (choose(one, two, false).?.name != "two" or choose(null, two, true) != null) return error.choice;
    if (swap(one, two, 3).?.id != 2 or swap(one, null, 4).?.id != 1 or swap(one, null, 1) != null) return error.loop;
    if (borrow(5) != 1525 or borrow(0) != 0) return error.reference;
    if (mutate(maybe_view(&data, true)) != 3 or data[1] != 'Z' or mutate(null) != 0) return error.mutation;
    if (zeros(&data).? != "aZc" or data[3] != 0 or force_view("aZc") != 3 or force_item(3) != 3) return error.force;
    if (classify(0) != 200 or classify(1) != 100 or classify(8) != 7) return error.reply;
    if (large_exit(1) != null) return error.large;
    var packed: ?Packed = .{ .mark = 9, .id = 1 };
    packed_write(&packed);
    if (packed.?.mark != 9 or packed.?.id != 2) return error.packed_value;
    var original = two;
    borrow_volatile(&original);
    if (original.?.id != 5 or borrow_word(4) != 8 or edit_pointer(5) != 12) return error.alias;
    const found = lookup(true);
    if (found == null) { return error.lost; }
    if (found.len != 0 or lookup(false) != null) return error.lookup;
    if (rename(3) != 12 or rename(0) != 200 or rename(1) != 100) return error.branch;
    var list: List(u32) = .{};
    list.push(a, 7) catch |err| return err;
    if (release_list(list, a) != 1 or release_list(null, a) != 0) return error.list;
    io.println("payloads ok");
}
