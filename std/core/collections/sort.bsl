//*
排序（docs/std.md 第 5 节）：稳定的归并排序（相等的保持原来的先后），要一块和它一样大的缓冲（从分配器要）；
16 个以内的段用插入排序。比较是 less(a, b)：a 要排在 b 前面时为真；less 是 Fn：函数的名字或者 lambda（可以带捕获：seq 的 order_by 按键比）。查询写法的 orderby 也用它（syntax.md 第 14 节）。

    sort.sort_by(a, people, by_age);                       // fn by_age(x: *const Person, y: *const Person) bool { return x.age < y.age; }
    sort.sort_by_key(a, sparks, |x| => -length(x.at - eye)); // 键每个只算一次；从大到小的把键取负
*//

import std.core.mem;
import std.core.types;
import std.core.testing;

const run: usize = 16;

// 按 less 排好（稳定）
pub fn sort_by(a: mem.Allocator, items: []$T, less: Fn(*const T, *const T) bool) void {
    if (items.len <= run) {
        insertion(items, less);
        return;
    }
    for i in [1..items.len) { // 已经排好的：一趟就完，不要缓冲
        if (less(&items[i], &items[i - 1])) break;
        if (i == items.len - 1) return;
    }
    const buf = mem.alloc(a, T, items.len);
    var start: usize = 0;
    while (start < items.len) : (start += run) insertion(items[start..#min(start + run, items.len)], less);
    // 自底向上两两合并：在 items 和 buf 之间来回倒
    var src = items;
    var dst = buf;
    var width = run;
    while (width < items.len) : (width *= 2) {
        var lo: usize = 0;
        while (lo < items.len) : (lo += 2 * width) {
            const mid = #min(lo + width, items.len);
            const hi = #min(lo + 2 * width, items.len);
            merge(src[lo..mid], src[mid..hi], dst[lo..hi], less);
        }
        const t = src;
        src = dst;
        dst = t;
    }
    if (src.ptr != items.ptr) {
        for x, i in src, [0..) { items[i] = x; }
    }
    mem.free(a, buf);
}

/// 两个键谁在前：负数是 x 在前、0 是一样、正数是 y 在前。文本按字节的字典序，bool 是 false 在前，可空的 null 在前，元组、数组、切片从头一个起一个个比
/// （.{ m.year, m.month }；前面都一样的短的在前），别的用 <
pub fn order_of(K: type, x: K, y: K) i32 {
    if (comptime #type_kind(K) == .optional) {
        const xv = x ?? return if (y == null) 0 else -1;
        const yv = y ?? return 1;
        return order_of(#elem(K), xv, yv);
    } else if (comptime K == []const u8 or K == []u8) {
        return mem.compare(x, y);
    } else if (comptime K == bool) {
        return if (x == y) 0 else if (!x) -1 else 1;
    } else if (comptime #type_kind(K) in .{ .slice, .array }) {
        for i in [0..#min(x.len, y.len)) {
            const o = order_of(#elem(K), x[i], y[i]);
            if (o != 0) return o;
        }
        return if (x.len < y.len) -1 else if (y.len < x.len) 1 else 0;
    } else if (comptime types.is_tuple(K)) {
        for f in #fields(K) {
            const o = order_of(f.type, #field(x, f.name), #field(y, f.name));
            if (o != 0) return o;
        }
        return 0;
    } else {
        return if (x < y) -1 else if (y < x) 1 else 0;
    }
}

fn Keyed(K: type) type {
    return struct { key: K, at: usize };
}

// 按 key(x) 从小到大排好（稳定）。键每个只算一次、排的是键和下标、最后整个搬一回：键算起来贵（开方、查表）或者一个占地方大的，
// 比 sort_by 省得多——它每比一次两边的键都重算。同 Rust 的 sort_by_cached_key
pub fn sort_by_key(a: mem.Allocator, items: []$T, key: Fn(*const T) $K) void {
    if (items.len < 2) return;
    const order = mem.alloc(a, Keyed(K), items.len);
    defer mem.free(a, order);
    for *o, *x, i in order, items, [0..) { o.* = .{ .key = key(x), .at = i }; }
    sort_by(a, order, |x, y| => order_of(K, x.key, y.key) < 0);
    const old = mem.dupe(a, T, items);
    defer mem.free(a, old);
    for *to, o in items, order { to.* = old[o.at]; }
}

fn insertion(items: []$T, less: Fn(*const T, *const T) bool) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const x = items[i];
        var j = i;
        while (j > 0 and less(&x, &items[j - 1])) : (j -= 1) items[j] = items[j - 1];
        items[j] = x;
    }
}

// 两段排好的合成一段：相等时先拿左边的（稳定）
pub fn merge(left: []$T, right: []T, out: []T, less: Fn(*const T, *const T) bool) void {
    var i: usize = 0;
    var j: usize = 0;
    if (left.len != 0 and right.len != 0 and less(&right[0], &left[^1])) { // 本来就接得上的直接拷
        while (i < left.len and j < right.len) { // 拿哪边的不分支，只加 0 或 1：随机的数据上分支总猜错
            const later = less(&right[j], &left[i]);
            out[i + j] = (if (later) &right[j] else &left[i]).*;
            j += later as usize;
            i += !later as usize;
        }
    }
    mem.copy(out[i + j ..], left[i..]);
    mem.copy(out[left.len + j ..], right[j..]);
}

test "sort_by_key：从小到大、相等的保持先后，键每个只算一次；从大到小取负" {
    const a = testing.allocator();
    const Spark = struct { at: f32, name: u32 };
    var xs: [200]Spark = undefined;
    for *x, i in &xs, [0 as u32 ..) { x.* = .{ .at = ((i * 37) % 50) as f32, .name = i }; }
    var asked: usize = 0;
    sort_by_key(a, &xs, |x| => {
        asked += 1;
        return x.at;
    });
    try #expect(asked == xs.len);
    for i in [1..xs.len) {
        const p = &xs[i - 1];
        const q = &xs[i];
        try #expect(p.at < q.at or (p.at == q.at and p.name < q.name));
    }
    sort_by_key(a, &xs, |x| => -x.at);
    try #expect(xs[0].at == 49 and xs[^1].at == 0 and xs[0].name < xs[1].name);
    // 键是文字、一组
    var words = [_][]const u8{ "pear", "fig", "apple", "kiwi" };
    sort_by_key(a, &words, |w| => w.*);
    try #expect(words[0] == "apple" and words[^1] == "pear");
    sort_by_key(a, &words, |w| => .{ w.*.len, w.* });
    try #expect(words[0] == "fig" and words[1] == "kiwi" and words[2] == "pear" and words[3] == "apple");
    var none: [0]Spark = .{};
    sort_by_key(a, &none, |x| => x.at);
}

test "切片的 sort_by_key：键能是元组、文字、可空的（空的在前）" {
    const P = struct { year: ?u16, name: []const u8 };
    var xs = [_]P{
        .{ .year = 2026, .name = "b" }, .{ .year = null, .name = "z" }, .{ .year = 2026, .name = "a" },
        .{ .year = 1999, .name = "c" }
    };
    xs.sort_by_key(|p| => .{ p.year, p.name });
    var out: [4]u8 = undefined;
    for *o, x in &out, xs { o.* = x.name[0]; }
    try #expect(out == "zcab");
    xs.sort_by_key(|p| => p.name);
    try #expect(xs[0].name == "a" and xs[3].name == "z");
}
