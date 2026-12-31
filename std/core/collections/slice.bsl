//*
切片和数组的操作（std.md 第 5 节）：std 给内建类型挂的方法（用户 2026-12-11 定）——xs.contains(x)、xs.sort()、xs.reverse()，
函数就是这里的（第一个参数是接收者）；数组（变量这样的位置）也能直接调，当成整个数组的切片。字节的切片先找 std.core.str
（按字符串的意思：s.contains("ab") 找一段）。方法只来自 std 固定的模块，用户不能往里加。

    if (ids.contains(id)) …
    xs.sort();                                   // 原地、不稳定、不分配（快排，递归太深时换堆排序：最坏也是 n log n）；元素要能 <
    xs.sort_by(by_age);                          // fn by_age(x: *const Person, y: *const Person) bool
    xs.sort_by_key(|p| => .{ p.year, p.name });
    try people.sort_stable(a, by_age);           // 稳定的要一块缓冲（归并），写分配器
    const i = sorted.binary_search(x) ?? …;  // 排好的里找；有几个相等的给其中一个
    list.insert(sorted.lower_bound(x), x);   // 第一个不小于 x 的在哪；按字段找用 partition_point(|e| => e.time < from)
*//

import std.core.mem;
import std.core.collections.sort as merge; // 稳定的排序（归并）；和这里的 sort 同名

pub fn contains(xs: []const $T, x: T) bool {
    return index_of(xs, x) != null;
}

// 数（整数、浮点）一次比一个向量寄存器（#lanes(T) 个：SSE / NEON 16 个 u8、AVX2 32 个、AVX-512 64 个），比到了按位找第一个；
// 别的类型、没有 SIMD 的目标（Cortex-M 上 #lanes 不到 4）一个个比。2026-12-14 量的（x86-64-v3，1 MiB 里找末尾的那个）：
// u8 从 394～585 µs 到 38 µs，u32 从 98 µs 到 37 µs（LLVM 不会自己把这种提前退出的循环向量化：它证明不了切片后面能读）
pub fn index_of(xs: []const $T, x: T) ?usize {
    const n = comptime simd_width(T);
    var i: usize = 0;
    if (n > 1) {
        const V = #Vector(n, T);
        const want = #splat(V, x);
        while (i + n <= xs.len) : (i += n) {
            const m = #bitmask(#load(V, xs[i..].ptr) == want);
            if (m != 0) return i + #ctz(m);
        }
    }
    while (i < xs.len) : (i += 1) {
        if (alike(xs[i], x)) return i;
    }
    return null;
}

// 第一个合条件的在第几位，没有是 null：users.index_where(|u| => u.id == id)。要那个值本身写 seq.items(xs).find(…)
@also_called("find_index", "position", "first_index", "index_of_first", "find_if")
pub fn index_where(xs: []const $T, fits: Fn(T) bool) ?usize {
    for x, i in xs, [0..) { if (fits(x)) return i; }
    return null;
}

// 按向量比时一次几个：数按目标的向量宽度，别的类型（结构体、指针……）、太窄的是 1（一个个比）
fn simd_width(T: type) usize {
    if (#type_kind(T) != .int and #type_kind(T) != .float) return 1;
    if (#bits(T) != 8 and #bits(T) != 16 and #bits(T) != 32 and #bits(T) != 64) return 1; // i128、f80、u24 这些没有对应的向量元素
    return if (#lanes(T) >= 4) #lanes(T) else 1;
}

// 两个元素一不一样：向量是每个分量都一样（它的 == 给的是掩码），别的就是 ==
@inline(.always)
pub fn alike(x: $T, y: T) bool {
    if (comptime #type_kind(T) == .vector) {
        return #reduce_and(x == y);
    } else {
        return x == y;
    }
}

pub fn last_index_of(xs: []const $T, x: T) ?usize {
    var i = xs.len;
    while (i > 0) {
        i -= 1;
        if (alike(xs[i], x)) return i;
    }
    return null;
}

// 同 index_of：数按向量比，一次数一个向量里有几个（比出来的位数）
pub fn count(xs: []const $T, x: T) usize {
    const w = comptime simd_width(T);
    var n: usize = 0;
    var i: usize = 0;
    if (w > 1) {
        const V = #Vector(w, T);
        const want = #splat(V, x);
        while (i + w <= xs.len) : (i += w) n += #pop_count(#bitmask(#load(V, xs[i..].ptr) == want));
    }
    while (i < xs.len) : (i += 1) {
        if (alike(xs[i], x)) n += 1;
    }
    return n;
}

/// 拷一份（从 a 分配，用完 mem.free）。要接着往里放的是 List(T).from(a, xs)
pub fn dupe(xs: []const $T, a: mem.Allocator) []T {
    return mem.dupe(a, T, xs);
}

// 一样长、每个元素 ==
pub fn eql(xs: []const $T, ys: []const T) bool {
    if (xs.len != ys.len) return false;
    for x, y in xs, ys {
        if (!alike(x, y)) return false;
    }
    return true;
}

// 长度和每个元素的 #hash 混在一起（@derive(.hash) 的切片字段用它；字节的切片 #hash(s) 直接按字节算，更快）
pub fn hash(xs: []const $T) u64 {
    var h = #hash(xs.len);
    for x in xs { h = #hash(.{ h, #hash(x) }); }
    return h;
}

pub fn reverse(xs: []$T) void {
    if (xs.len < 2) return;
    var i: usize = 0;
    var j = xs.len - 1;
    while (i < j) {
        swap(xs, i, j);
        i += 1;
        j -= 1;
    }
}

/// 有没有一个 f 说是；空的是 false。要找的就是一个值时用 contains
@also_called("some", "exists", "any_of", "contains_where")
pub fn any(xs: []const $T, f: Fn(T) bool) bool {
    for x in xs { if (f(x)) return true; }
    return false;
}

/// 是不是个个 f 都说是；空的是 true
@also_called("every", "all_of", "for_all")
pub fn all(xs: []const $T, f: Fn(T) bool) bool {
    for x in xs { if (!f(x)) return false; }
    return true;
}

/// 第一个 f 说是的，没有是 null。要指着它（改它、不拷）：`&xs[xs.index_where(f) ?? …]`；接着变换、过滤的是 std.core.seq
@also_called("first_where", "detect", "find_first", "find_if", "find_by")
pub fn find(xs: []const $T, f: Fn(T) bool) ?T {
    for x in xs { if (f(x)) return x; }
    return null;
}

/// f 说是的有几个；数一个值有几个是 count
@also_called("count_if", "count_by", "how_many")
pub fn count_where(xs: []const $T, f: Fn(T) bool) usize {
    var n: usize = 0;
    for x in xs { n += f(x) as usize; }
    return n;
}

/// 从最后一个往前给，不分配：for x in xs.reversed() { … }，元素大的写 for *x in xs.reversed()（x 是只读的指针），要下标写 for x, i in xs.reversed(), [0..)。原地倒过来是 reverse
@also_called("rev", "backwards", "reverse_iter", "reverse_iterator", "to_reversed", "rbegin", "last_to_first")
pub fn reversed(xs: []const $T) Reversed(T) {
    return .{ .left = xs };
}

pub const Reversed(T: type) = struct {
    left: []const T,

    pub fn next(self: *Self) ?T {
        if (self.left.len == 0) return null;
        const x = self.left[self.left.len - 1];
        self.left = self.left[0 .. self.left.len - 1];
        return x;
    }

    /// for *x in … 用的
    pub fn next_ptr(self: *Self) ?*const T {
        if (self.left.len == 0) return null;
        const x = &self.left[self.left.len - 1];
        self.left = self.left[0 .. self.left.len - 1];
        return x;
    }
};

pub fn fill(xs: []$T, v: T) void {
    for *x in xs { x.* = v; }
}

pub fn swap(xs: []$T, i: usize, j: usize) void {
    const t = xs[i];
    xs[i] = xs[j];
    xs[j] = t;
}

/// 头一个、最后一个；空的是 null（肯定不空的直接写 xs[0]、xs[^1]）
pub fn first(xs: []const $T) ?T {
    return if (xs.len == 0) null else xs[0];
}

pub fn last(xs: []const $T) ?T {
    return if (xs.len == 0) null else xs[xs.len - 1];
}

// 最小、最大的（空的给 null；浮点按 <，有 NaN 时结果看它在哪）
pub fn min(xs: []const $T) ?T {
    if (xs.len == 0) return null;
    var m = xs[0];
    for x in xs[1..] {
        if (before(x, m)) m = x;
    }
    return m;
}

pub fn max(xs: []const $T) ?T {
    if (xs.len == 0) return null;
    var m = xs[0];
    for x in xs[1..] {
        if (before(m, x)) m = x;
    }
    return m;
}

// 最小、最大的在第几位（一样大的给前面那个；空的给 null）
@also_called("argmin", "arg_min", "min_index", "position_min")
pub fn index_of_min(xs: []const $T) ?usize {
    if (xs.len == 0) return null;
    var at: usize = 0;
    for x, i in xs, [0..) { if (before(x, xs[at])) at = i; }
    return at;
}

@also_called("argmax", "arg_max", "max_index", "position_max")
pub fn index_of_max(xs: []const $T) ?usize {
    if (xs.len == 0) return null;
    var at: usize = 0;
    for x, i in xs, [0..) { if (before(xs[at], x)) at = i; }
    return at;
}

// 加起来（空的是 0；整数溢出同 +）
pub fn sum(xs: []const $T) T {
    var s: T = 0;
    for x in xs { s += x; }
    return s;
}

/// 平均（整数也给小数）；空的是 null
@also_called("average", "avg")
pub fn mean(xs: []const $T) ?f64 {
    if (xs.len == 0) return null;
    var s: f64 = 0;
    for x in xs { s += x as f64; }
    return s / xs.len as f64;
}

/// 样本的标准差（除以 n - 1）；不到两个的是 null
@also_called("std_dev", "stdev", "standard_deviation", "variance")
pub fn stddev(xs: []const $T) ?f64 {
    const m = xs.mean() ?? return null;
    if (xs.len < 2) return null;
    var s: f64 = 0;
    for x in xs { s += (x as f64 - m) * (x as f64 - m); }
    return #sqrt(s / (xs.len - 1) as f64);
}

/// 排好的一列里，q（0 到 1）这么多不比它大的那个：0.5 是中位数，0.99 是 p99。给的是列里真有的一个，不在两个之间插，
/// 所以时间、日期、按键排好的结构体也行；没排过的先排：xs.sort()。空的是 null
@also_called("percentile", "median", "quantile_sorted", "percentile_sorted")
pub fn quantile(sorted: []const $T, q: f64) ?T {
    if (sorted.len == 0) return null;
    const at = #ceil(#max(0.0, #min(q, 1.0)) * sorted.len as f64 - 1e-9) as usize; // 0.07 * 100 比 7 大一点点
    return sorted[at -| 1];
}

pub fn is_sorted(xs: []const $T) bool {
    for i in [1..xs.len) {
        if (before(xs[i], xs[i - 1])) return false;
    }
    return true;
}

// 排好的（按自然的先后，见 before）里找 x 的下标；有几个相等的给其中一个，没有给 null（该插在哪用 lower_bound）
pub fn binary_search(xs: []const $T, x: T) ?usize {
    var lo: usize = 0;
    var hi = xs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (before(xs[mid], x)) lo = mid + 1 else if (before(x, xs[mid])) hi = mid else return mid;
    }
    return null;
}

/// 前面一段都合适（fits 给 true）、后面都不合适的一串里，第一个不合适的在哪（也就是合适的有几个）：二分着找。
/// 排好的记录按某个字段找：`log.partition_point(|x| => x.time < from)` 是第一条不早于 from 的
@also_called("search", "sort_search", "bisect_by", "binary_search_by")
pub fn partition_point(xs: []const $T, fits: Fn(T) bool) usize {
    var lo: usize = 0;
    var hi = xs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (fits(xs[mid])) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// 排好的（按自然的先后）里第一个不小于 x 的在哪，都小就是 xs.len：x 插在这里还是排好的
@also_called("bisect_left", "insertion_point", "insert_index", "ceiling_index")
pub fn lower_bound(xs: []const $T, x: T) usize {
    return partition_point(xs, |y| => before(y, x));
}

/// 排好的里第一个比 x 大的在哪：xs[xs.lower_bound(x) .. xs.upper_bound(x)] 是所有等于 x 的
@also_called("bisect_right", "bisect")
pub fn upper_bound(xs: []const $T, x: T) usize {
    return partition_point(xs, |y| => !before(x, y));
}

// 原地排好（按 <；不稳定、不分配）
pub fn sort(xs: []$T) void {
    quick(T, Natural(T), xs, .{}, depth_limit(xs.len));
}

// 原地排好（按 less；不稳定、不分配）。less 可以用外面的变量：order.sort_by(|a, b| => far[a.*] < far[b.*])
pub fn sort_by(xs: []$T, less: Fn(*const T, *const T) bool) void {
    quick(T, ByFn(T), xs, .{ .f = less }, depth_limit(xs.len));
}

/// 原地按 key(x) 从小到大排（不稳定、不分配）：people.sort_by_key(|p| => .{ p.year, p.name })——键能是数、文字、可空的（空的在前）、
/// 元组（前面的一样再比后面的）。键每次比都重算，算着贵的用 sort.sort_by_key(a, xs, …)（每个只算一次）
@also_called("sort_on", "sort_by_field")
pub fn sort_by_key(xs: []$T, key: Fn(*const T) $K) void {
    sort_by(xs, |x, y| => merge.order_of(K, key(x), key(y)) < 0);
}

/// 同 sort_by_key，从大到小：posts.sort_by_key_desc(|p| => p.date)
@also_called("sort_by_desc", "sort_by_descending", "sort_desc", "sort_descending", "rsort")
pub fn sort_by_key_desc(xs: []$T, key: Fn(*const T) $K) void {
    sort_by(xs, |x, y| => merge.order_of(K, key(x), key(y)) > 0);
}

// 几段字符串用 sep 接起来：parts.join(a, ", ")；结果从 a 分配（以前是 str.join(a, sep, parts)，分配器在前当不了方法）
pub fn join(parts: []const []const u8, a: mem.Allocator, sep: []const u8) []u8 {
    var n: usize = 0;
    for p, i in parts, [0..) { n += p.len + (if (i > 0) sep.len else 0); }
    const out = mem.alloc(a, u8, n);
    var at: usize = 0;
    for p, i in parts, [0..) {
        if (i > 0) {
            mem.copy(out[at .. at + sep.len], sep);
            at += sep.len;
        }
        mem.copy(out[at .. at + p.len], p);
        at += p.len;
    }
    return out;
}

// 几段切片接成一段新的，从 a 分配：.{ xs, ys }.concat(a)
@also_called("flatten", "flat", "chain")
pub fn concat(parts: []const []const $T, a: mem.Allocator) []T {
    var n: usize = 0;
    for p in parts { n += p.len; }
    const out = mem.alloc(a, T, n);
    var at: usize = 0;
    for p in parts {
        mem.copy(out[at .. at + p.len], p);
        at += p.len;
    }
    return out;
}

// 稳定地排好（相等的保持原来的先后）：归并，要一块和 xs 一样大的缓冲，从 a 分配
pub fn sort_stable(xs: []$T, a: mem.Allocator, less: Fn(*const T, *const T) bool) void {
    return merge.sort_by(a, xs, less);
}

// ---------------------------------------------------------------- 排序的实现
// 快排（三数取中选轴，元素多时九数取中）、小段插入排序；递归超过 2·log₂n 层换堆排序（introsort，最坏 n log n）。
// 比较是类型参数：按 < 的和按函数的各生成一份，内联得进去

// 自然的先后（sort / is_sorted / binary_search / min / max 共用）：数按大小；字符串（字节的切片）按字节的字典序，同 mem.less
// （2026-12-13 加的：以前字符串要写 sort_by(|x, y| => mem.less(x.*, y.*))）
fn before(x: $T, y: T) bool {
    if (#type_kind(T) == .slice) {
        if (#elem(T) != u8)
            #compile_error("ordering slices of slices only knows strings ([]const u8); use the *_by form");
        return mem.less(x, y);
    } else {
        return x < y;
    }
}

const Natural(T: type) = struct {
    fn less(self: Self, x: *const T, y: *const T) bool {
        _ = self;
        return before(x.*, y.*);
    }
};

const ByFn(T: type) = struct {
    f: Fn(*const T, *const T) bool,

    fn less(self: Self, x: *const T, y: *const T) bool {
        return self.f(x, y);
    }
};

fn depth_limit(n: usize) u32 {
    var d: u32 = 0;
    var m = n;
    while (m > 1) : (m >>= 1) d += 2;
    return d;
}

fn insertion(T: type, C: type, xs: []T, c: C) void {
    for i in [1..xs.len) {
        const v = xs[i];
        var j = i;
        while (j > 0 and c.less(&v, &xs[j - 1])) : (j -= 1) xs[j] = xs[j - 1];
        xs[j] = v;
    }
}

// 三个下标里按值居中的那个
fn median3(T: type, C: type, xs: []T, c: C, a: usize, b: usize, d: usize) usize {
    if (c.less(&xs[a], &xs[b])) {
        if (c.less(&xs[b], &xs[d])) return b;
        return if (c.less(&xs[a], &xs[d])) d else a;
    }
    if (c.less(&xs[a], &xs[d])) return a;
    return if (c.less(&xs[b], &xs[d])) d else b;
}

fn quick(T: type, C: type, xs0: []T, c: C, depth0: u32) void {
    var xs = xs0;
    var depth = depth0;
    while (xs.len > 24) {
        if (depth == 0) {
            heap(T, C, xs, c);
            return;
        }
        depth -= 1;
        const n = xs.len;
        var p = median3(T, C, xs, c, 0, n / 2, n - 1);
        if (n > 128) { // 九数取中：三组各取中，再取中
            const s = n / 8;
            p = median3(
                T, C, xs, c, median3(T, C, xs, c, 0, s, 2 * s), median3(T, C, xs, c, n / 2 - s, n / 2, n / 2 + s),
                median3(T, C, xs, c, n - 1 - 2 * s, n - 1 - s, n - 1)
            );
        }
        swap(xs, 0, p);
        // 按轴分成 [< 轴] 轴 [>= 轴]
        var i: usize = 1;
        var j = n - 1;
        while (true) {
            while (i <= j and c.less(&xs[i], &xs[0])) i += 1;
            while (i <= j and !c.less(&xs[j], &xs[0])) j -= 1;
            if (i > j) break;
            swap(xs, i, j);
            i += 1;
            j -= 1;
        }
        swap(xs, 0, j);
        // 小的一边递归、大的一边接着循环：栈深最多 log₂n
        const left = xs[0..j];
        const right = xs[j + 1 ..];
        if (left.len < right.len) {
            quick(T, C, left, c, depth);
            xs = right;
        } else {
            quick(T, C, right, c, depth);
            xs = left;
        }
    }
    insertion(T, C, xs, c);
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

// ---------------------------------------------------------------- 测试

import std.core.testing;

fn by_desc(x: *const i32, y: *const i32) bool {
    return x.* > y.*;
}

test "找、数、比" {
    const xs = [_]u32{ 3, 1, 4, 1, 5 };
    const same = [_]u32{ 3, 1, 4, 1, 5 };
    const shorter = [_]u32{ 3, 1 };
    try #expect(contains(&xs, 4) and !contains(&xs, 9));
    try #expect(index_of(&xs, 1).! == 1 and last_index_of(&xs, 1).! == 3);
    try #expect(count(&xs, 1) == 2);
    try #expect(eql(&xs, &same) and !eql(&xs, &shorter));
    try #expect(min(&xs).! == 1 and max(&xs).! == 5 and sum(&xs) == 14);
    const waits = [_]u32{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 100 };
    try #expect(waits.quantile(0.5) == 5 and waits.quantile(0.9) == 9 and waits.quantile(0.99) == 100);
    try #expect(waits.quantile(0) == 1 and waits.quantile(1) == 100 and waits[0..0].quantile(0.5) == null);
    try #expect(waits[0..1].stddev() == null and #abs([_]f64{ 2, 4, 4, 4, 5, 5, 7, 9 }.stddev().! - 2.13809) < 0.0001);
    try #expect(mean(&xs).! == 14.0 / xs.len as f64 and mean(xs[0..0]) == null);
    const empty: []const u32 = &.{};
    try #expect(min(empty) == null);
}

test "最大最小的在第几位" {
    const xs = [_]f32{ 2, 9, -1, 9 };
    try #expect(xs[0..].index_of_max() == 1 and xs[0..].index_of_min() == 2);
    try #expect(xs[0..0].index_of_max() == null);
}

test "原地改：反过来、填、排好" {
    var xs = [_]i32{ 5, -2, 9, 0, 3 };
    const downward = [_]i32{ 3, 0, 9, -2, 5 };
    const ascending = [_]i32{ -2, 0, 3, 5, 9 };
    const descending = [_]i32{ 9, 5, 3, 0, -2 };
    reverse(&xs);
    try #expect(eql(&xs, &downward));
    sort(&xs);
    try #expect(eql(&xs, &ascending) and is_sorted(&xs));
    try #expect(binary_search(&xs, 5).! == 3 and binary_search(&xs, 4) == null);
    sort_by(&xs, by_desc);
    try #expect(eql(&xs, &descending));
    fill(&xs, 7);
    try #expect(count(&xs, 7) == 5);
    var names = [_][]const u8{ "pear", "apple", "fig", "apples" }; // 字符串按字节的字典序
    sort(&names);
    try #expect(names[0] == "apple" and names[1] == "apples" and names[3] == "pear" and is_sorted(&names));
    try #expect(binary_search(&names, "fig").! == 2 and min(&names).! == "apple" and max(&names).! == "pear");
}

test "sort_by 的比较函数能用外面的变量：照另一张表排下标" {
    const far = [_]f32{ 3, 1, 2 };
    var order = [3]usize{ 0, 1, 2 };
    order.sort_by(|a, b| => far[a.*] < far[b.*]);
    try #expect(order == .{ 1, 2, 0 });
}

test "找第一个合条件的" {
    const xs = [_]i32{ 4, 9, 12, 9 };
    try #expect(xs.index_where(|x| => x > 8) == 1 and xs.index_where(|x| => x > 20) == null);
    const none: []const i32 = &.{};
    try #expect(none.index_where(|_| => true) == null);
}

test "排序：大的、全一样的、已经排好的、倒着的（走到快排、九数取中、换堆排序）" {
    const a = testing.allocator();
    const n: usize = 5000;
    const xs = mem.alloc(a, u64, n);
    defer mem.free(a, xs);
    var seed: u64 = 12345;
    for *x in xs {
        seed = seed *% 6364136223846793005 +% 1442695040888963407;
        x.* = seed >> 40;
    }
    sort(xs);
    try #expect(is_sorted(xs));
    fill(xs, 4);
    sort(xs);
    try #expect(is_sorted(xs));
    for *x, i in xs, [0..) { x.* = i; }
    sort(xs);
    try #expect(is_sorted(xs));
    reverse(xs);
    sort(xs);
    try #expect(is_sorted(xs) and xs[0] == 0 and xs[n - 1] == n - 1);
    // 递归的深度上限是 0：直接堆排序
    reverse(xs);
    heap(u64, Natural(u64), xs, .{});
    try #expect(is_sorted(xs));
}

test "二分：第一个不小于的、第一个大于的，空的、都小的、都大的；按条件的" {
    const xs = [_]i32{ 1, 3, 3, 3, 7, 9 };
    for c in [_][3]usize{
        .{ 0, 0, 0 },
        .{ 1, 0, 1 },
        .{ 2, 1, 1 },
        .{ 3, 1, 4 },
        .{ 8, 5, 5 },
        .{ 9, 5, 6 },
        .{ 10, 6, 6 }
    } {
        try #expect(lower_bound(&xs, c[0] as i32) == c[1] and upper_bound(&xs, c[0] as i32) == c[2]);
    }
    try #expect(lower_bound(xs[0..0], 5) == 0 and upper_bound(xs[0..0], 5) == 0);
    const names = [_][]const u8{ "apple", "fig", "pear" };
    try #expect(lower_bound(&names, "banana") == 1
        and lower_bound(&names, "fig") == 1
        and upper_bound(&names, "zoo") == 3);
    const log = [_]struct { at: u32, what: []const u8 }{
        .{ .at = 10, .what = "a" },
        .{ .at = 20, .what = "b" },
        .{ .at = 30, .what = "c" }
    };
    const from: u32 = 15;
    try #expect(log[partition_point(&log, |x| => x.at < from)].what == "b");
    for n in [0 as usize .. 40) { // 和从头数的比
        var ys: [40]u32 = undefined;
        for *y, i in ys[0..n], [0 as u32 ..) { y.* = i / 3 * 2; }
        for x in [0 as u32 .. 30) {
            try #expect(lower_bound(ys[0..n], x) == count_where(ys[0..n], |y| => y < x));
            try #expect(upper_bound(ys[0..n], x) == count_where(ys[0..n], |y| => y <= x));
        }
    }
}

test "sort_by_key_desc：按键从大到小，键是元组、文字也行" {
    var xs = [_]struct { n: i32, s: []const u8 }{ .{ .n = 1, .s = "b" }, .{ .n = 3, .s = "a" }, .{ .n = 3, .s = "c" } };
    (&xs).sort_by_key_desc(|x| => .{ x.n, x.s });
    try #expect(xs[0].s == "c" and xs[1].s == "a" and xs[2].n == 1);
}
