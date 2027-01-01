//*
slice.sort / sort_by 底下的排序：原地、不稳定、不分配，最坏 n log n。做法照 Rust 标准库的 ipnsort
（Lukas Bergdoll、Orson Peters，MIT / Apache-2.0），它又是 pdqsort 这一路来的，自己写成 basalt：

- 一上来先看是不是已经排好（或者正好反着）：是的话一趟就完；
- 划分没有分支：每个元素都挪，往左边算不算它是加 0 还是加 1。随机的数据上分支总猜错，这一样就快三四倍；
- 轴和上一个轴一样大，说明这一段里最小的就是它：和它相等的归到左边、不再管——八种键的一百万行排八趟就完，不会退化；
- 三十二个以内用小段的：一半一半排好，两头同时往中间归并，也没有分支；
- 分得太偏的次数多了换堆排序。

C 是怎么比：less(*const T, *const T) bool。比得前后矛盾（浮点里有 nan）时先后不保证，但一个也不丢、不重。
*//
import std.core.math;
import std.core.mem;
import std.core.random.{Random};
import std.core.testing;

const few = 32; // 这么少就用小段的
const shift_few = 10; // 再少就一个个插
const wide = 96; // 比这大的元素挪着贵：划分时只换该换的，小段的一个个插

pub fn quicksort(T: type, C: type, xs: []T, c: C) void {
    const n = xs.len;
    if (n < 2) return;
    if (n > shift_few) {
        const down = c.less(&xs[1], &xs[0]);
        var end: usize = 2;
        while (end < n and c.less(&xs[end], &xs[end - 1]) == down) end += 1;
        if (end == n) {
            if (down) xs.reverse(); // 相等的不算往下，所以反过来正好
            return;
        }
    }
    var depth: u32 = 0;
    var m = n;
    while (m > 1) : (m >>= 1) depth += 2;
    split(T, C, xs, null, depth, c);
}

// above：这一段前面紧挨着的那个轴，这一段里没有比它小的
fn split(T: type, C: type, xs0: []T, above0: ?*const T, depth0: u32, c: C) void {
    var xs = xs0;
    var above = above0;
    var depth = depth0;
    while (xs.len > (if (comptime #size_of(T) <= wide) few else 20)) {
        if (depth == 0) {
            heap(T, C, xs, c);
            return;
        }
        depth -= 1;
        swap(xs, 0, pivot_of(T, C, xs, c));
        if (above) |p| {
            if (!c.less(p, &xs[0])) { // 轴就是这一段里最小的：一样大的全归到左边，那些已经在该在的地方了
                const same = part(T, C, true, xs, c);
                xs = xs[same + 1 ..];
                above = null;
                continue;
            }
        }
        const mid = part(T, C, false, xs, c);
        // 小的一边递归、大的一边接着循环：栈深最多 log₂n
        if (mid < xs.len / 2) {
            split(T, C, xs[0..mid], above, depth, c);
            above = &xs[mid];
            xs = xs[mid + 1 ..];
        } else {
            split(T, C, xs[mid + 1 ..], &xs[mid], depth, c);
            xs = xs[0..mid];
        }
    }
    if (comptime #size_of(T) <= wide) { if (xs.len > shift_few) { small(T, C, xs, c); return; } }
    insertion(T, C, xs, c);
}

// 按 xs[0] 分成 [比它小] 它 [不比它小]，给出它在第几个。same：分成 [不比它大] 它 [比它大]
fn part(T: type, C: type, comptime same: bool, xs: []T, c: C) usize {
    const goes: Fn(*const T) bool = |x| => if (comptime same) !c.less(&xs[0], x) else c.less(x, &xs[0]);
    const rest = xs[1..];
    var low: usize = 0;
    if (comptime #size_of(T) <= wide) {
        // 留一个空位轮着挪：空位后面、读到的前面都是大的那一边
        const first = rest[0];
        var hole: usize = 0;
        for i in [1..rest.len) {
            const left = goes(&rest[i]);
            rest[hole] = rest[low];
            rest[low] = rest[i];
            hole = i;
            low += left as usize;
        }
        const left = goes(&first);
        rest[hole] = rest[low];
        rest[low] = first;
        low += left as usize;
    } else {
        var high = rest.len;
        while (true) {
            while (low < high and goes(&rest[low])) low += 1;
            while (low < high and !goes(&rest[high - 1])) high -= 1;
            if (low >= high) break;
            swap(rest, low, high - 1);
            low += 1;
            high -= 1;
        }
    }
    swap(xs, 0, low);
    return low;
}

// 取哪个当轴：三处取中；长的每一处又是三处取中，一层层下去（n 的 0.4 次方个左右）
fn pivot_of(T: type, C: type, xs: []const T, c: C) usize {
    const n = xs.len / 8;
    if (xs.len < 64) return median(T, C, xs, c, 0, n * 4, n * 7);
    return deep_median(T, C, xs, c, 0, n * 4, n * 7, n);
}

fn deep_median(T: type, C: type, xs: []const T, c: C, a0: usize, b0: usize, d0: usize, n: usize) usize {
    var a = a0;
    var b = b0;
    var d = d0;
    if (n * 8 >= 64) {
        const m = n / 8;
        a = deep_median(T, C, xs, c, a, a + m * 4, a + m * 7, m);
        b = deep_median(T, C, xs, c, b, b + m * 4, b + m * 7, m);
        d = deep_median(T, C, xs, c, d, d + m * 4, d + m * 7, m);
    }
    return median(T, C, xs, c, a, b, d);
}

// 三个下标里按值居中的那个
fn median(T: type, C: type, xs: []const T, c: C, a: usize, b: usize, d: usize) usize {
    const x = c.less(&xs[a], &xs[b]);
    if (x != c.less(&xs[a], &xs[d])) return a; // 一个比它大、一个不比它大
    return if (c.less(&xs[b], &xs[d]) != x) d else b;
}

// 小段：前后两半各自在旁边排好，再从两头往中间归并回来
fn small(T: type, C: type, xs: []T, c: C) void {
    var room: [few]T = undefined;
    const n = xs.len;
    const half = n / 2;
    four(T, C, xs[0..4], room[0..4], c);
    four(T, C, xs[half..][0..4], room[half..][0..4], c);
    for run in [2][2]usize{ .{ 0, half }, .{ half, n } } {
        const to = room[run[0]..run[1]];
        for i in [4..to.len) {
            to[i] = xs[run[0] + i];
            slide(T, C, to[0 .. i + 1], c);
        }
    }
    if (!merge_ends(T, C, room[0..n], xs, c)) { for *x, y in xs, room[0..n] { x.* = y; } } // 比得前后矛盾：一个也别丢
}

// 四个排好写到 to：五次比较，没有分支
fn four(T: type, C: type, xs: []const T, to: []T, c: C) void {
    const p = c.less(&xs[1], &xs[0]) as usize;
    const q = c.less(&xs[3], &xs[2]) as usize;
    const a = p; // a <= b，d <= e
    const b = 1 - p;
    const d = 2 + q;
    const e = 3 - q;
    const x = c.less(&xs[d], &xs[a]);
    const y = c.less(&xs[e], &xs[b]);
    const least = if (x) d else a;
    const most = if (y) b else e;
    const l = if (x) a else (if (y) d else b); // 中间的两个，谁先还不知道
    const r = if (y) e else (if (x) b else d);
    const z = c.less(&xs[r], &xs[l]);
    to[0] = xs[least];
    to[1] = xs[if (z) r else l];
    to[2] = xs[if (z) l else r];
    to[3] = xs[most];
}

// from 的前一半、后一半各自排好了：从小的那头和大的那头同时往 to 里归并。比得前后矛盾、两头没碰上时是 false
fn merge_ends(T: type, C: type, from: []const T, to: []T, c: C) bool {
    const n = from.len;
    const half = n / 2;
    var a: usize = 0;
    var b = half;
    var x = half - 1;
    var y = n - 1;
    for i in [0..half) {
        const later = c.less(&from[b], &from[a]);
        to[i] = from[if (later) b else a];
        b += later as usize;
        a += !later as usize;
        const early = c.less(&from[y], &from[x]);
        to[n - 1 - i] = from[if (early) x else y];
        x -%= early as usize;
        y -%= !early as usize;
    }
    if (n % 2 == 1) { // 正中间那个
        const first = a < x +% 1;
        to[half] = from[if (first) a else b];
        a += first as usize;
        b += !first as usize;
    }
    return a == x +% 1 and b == y +% 1;
}

fn insertion(T: type, C: type, xs: []T, c: C) void {
    for i in [1..#max(xs.len, 1)) { slide(T, C, xs[0 .. i + 1], c); }
}

// 前面都排好了，把最后一个插进去
fn slide(T: type, C: type, xs: []T, c: C) void {
    var j = xs.len - 1;
    if (!c.less(&xs[j], &xs[j - 1])) return;
    const v = xs[j];
    while (true) {
        xs[j] = xs[j - 1];
        j -= 1;
        if (j == 0 or !c.less(&v, &xs[j - 1])) break;
    }
    xs[j] = v;
}

fn heap(T: type, C: type, xs: []T, c: C) void {
    const n = xs.len;
    var i = n / 2;
    while (i > 0) {
        i -= 1;
        sift(T, C, xs, c, i, n);
    }
    var end = n;
    while (end > 1) {
        end -= 1;
        swap(xs, 0, end);
        sift(T, C, xs, c, 0, end);
    }
}

fn sift(T: type, C: type, xs: []T, c: C, root0: usize, n: usize) void {
    var root = root0;
    while (true) {
        var child = 2 * root + 1;
        if (child >= n) return;
        if (child + 1 < n and c.less(&xs[child], &xs[child + 1])) child += 1;
        if (!c.less(&xs[root], &xs[child])) return;
        swap(xs, root, child);
        root = child;
    }
}

fn swap(xs: []$T, a: usize, b: usize) void {
    const v = xs[a];
    xs[a] = xs[b];
    xs[b] = v;
}

// 各种样子的数据，和稳定排序（另一套实现）的结果比
test "排序：长短、随机、几种值、排好的、倒着的、中间高、只乱几个；大的小的元素" {
    const a = testing.allocator();
    var r = Random.init(1);
    const Small = struct { key: i32, id: u32 };
    const Big = struct { key: i32, id: u32, rest: [30]u32 = #zero([30]u32) };
    for n in [_]usize{ 0, 1, 2, 3, 7, 10, 11, 12, 13, 20, 31, 32, 33, 34, 50, 63, 64, 65, 100, 500, 3000 } {
        for shape in [0 as u32 .. 8) {
            const xs = mem.alloc(a, Small, n);
            defer mem.free(a, xs);
            for *x, i in xs, [0 as u32 ..) {
                const k = i as i32;
                x.* = .{ .id = i, .key = switch (shape) {
                    0 => #trunc(i32, r.next()),
                    1 => (r.next() % 4) as i32,
                    2 => k,
                    3 => -k,
                    4 => #min(k, n as i32 - k),
                    5 => if (r.next() % 30 == 0) (r.next() % 1000) as i32 else k,
                    6 => 7,
                    else => k % 2
                } };
            }
            const big = mem.alloc(a, Big, n);
            defer mem.free(a, big);
            for *b, x in big, xs { b.* = .{ .key = x.key, .id = x.id }; }
            const want = mem.dupe(a, Small, xs);
            defer mem.free(a, want);
            want.sort_stable(a, |x, y| => x.key < y.key);
            xs.sort_by(|x, y| => x.key < y.key);
            big.sort_by(|x, y| => x.key < y.key);
            var ids: [2]u64 = .{ 0, 0 };
            for x, b, w in xs, big, want {
                try #expect(x.key == w.key and b.key == w.key);
                ids[0] += x.id;
                ids[1] += b.id;
            }
            try #expect(ids[0] == (n * (n -| 1) / 2) as u64 and ids[1] == ids[0]); // 一个也没丢、没重
        }
    }
}

test "排序：只有几种值时一种一趟，不退化；排好的、倒着的比一趟；换堆排序" {
    const a = testing.allocator();
    var r = Random.init(2);
    const n: usize = 20_000;
    const xs = mem.alloc(a, u32, n);
    defer mem.free(a, xs);
    var count: usize = 0;
    const less: Fn(*const u32, *const u32) bool = |x, y| => { count += 1; return x.* < y.*; };
    for *x in xs { x.* = (r.next() % 4) as u32; }
    xs.sort_by(less);
    try #expect(xs.is_sorted() and count < n * 7);
    for down in [_]bool{ false, true } {
        for *x, i in xs, [0 as u32 ..) { x.* = if (down) n as u32 - i else i; }
        count = 0;
        xs.sort_by(less);
        try #expect(xs.is_sorted() and count == n - 1);
    }
    for *x in xs { x.* = #trunc(u32, r.next()); }
    count = 0;
    xs.sort_by(less);
    try #expect(xs.is_sorted() and count < n * 17); // log₂n 是 14.3
    const Plain = struct { pub fn less(_: Self, x: *const u32, y: *const u32) bool { return x.* < y.*; } };
    for *x in xs { x.* = #trunc(u32, r.next()); }
    heap(u32, Plain, xs, .{});
    try #expect(xs.is_sorted());
    for *x in xs { x.* = #trunc(u32, r.next()); }
    split(u32, Plain, xs, null, 3, .{}); // 层数用完：换堆排序
    try #expect(xs.is_sorted());
}

test "比得前后矛盾（nan、乱答的）：先后不保证，一个也不丢、不重" {
    const a = testing.allocator();
    var r = Random.init(3);
    for n in [1 as usize .. 200) {
        const xs = mem.alloc(a, f32, n);
        defer mem.free(a, xs);
        for *x, i in xs, [0..) { x.* = if (r.next() % 5 == 0) math.nan as f32 else i as f32 * 3; }
        var nans: usize = 0;
        for x in xs { if (x != x) nans += 1; }
        xs.sort();
        for x in xs { if (x != x) nans -%= 1; }
        try #expect(nans == 0);
        const ids = mem.alloc(a, u32, n);
        defer mem.free(a, ids);
        for *x, i in ids, [0 as u32 ..) { x.* = i; }
        ids.sort_by(|_, _| => r.next() % 2 == 0);
        ids.sort();
        for x, i in ids, [0 as u32 ..) { try #expect(x == i); }
    }
}
