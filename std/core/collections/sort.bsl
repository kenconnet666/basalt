//*
排序（docs/std.md 第 5 节）：稳定的归并排序（相等的保持原来的先后），要一块和它一样大的缓冲（从分配器要）；
16 个以内的段用插入排序。比较是 less(a, b)：a 要排在 b 前面时为真；less 是 Fn：函数的名字或者 lambda（可以带捕获：seq 的 order_by 按键比）。查询写法的 orderby 也用它（syntax.md 第 14 节）。

    sort.sort_by(a, people, by_age);                       // fn by_age(x: *const Person, y: *const Person) bool { return x.age < y.age; }
    sort.sort_by_key(a, sparks, |x| => -length(x.at - eye)); // 键每个只算一次；从大到小的把键取负
*//

import std.core.mem;
import std.core.testing;

const run: usize = 16;

// 按 less 排好（稳定）
pub fn sort_by(a: mem.Allocator, items: []$T, less: Fn(*const T, *const T) bool) void {
    if (items.len <= run) {
        insertion(items, less);
        return;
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
    sort_by(a, order, |x, y| => x.key < y.key);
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
fn merge(left: []$T, right: []T, out: []T, less: Fn(*const T, *const T) bool) void {
    var i: usize = 0;
    var j: usize = 0;
    var k: usize = 0;
    while (i < left.len and j < right.len) : (k += 1) {
        if (less(&right[j], &left[i])) {
            out[k] = right[j];
            j += 1;
        } else {
            out[k] = left[i];
            i += 1;
        }
    }
    while (i < left.len) {
        out[k] = left[i];
        i += 1;
        k += 1;
    }
    while (j < right.len) {
        out[k] = right[j];
        j += 1;
        k += 1;
    }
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
    var none: [0]Spark = .{};
    sort_by_key(a, &none, |x| => x.at);
}
