//*
序列（内存里的数据处理；用户 2026-12-21 定去掉 from … select 以后它是唯一的写法，照 Java Stream、Kotlin Sequence、Rust Iterator、
C# 的方法语法补齐）：把迭代器（next() 给 ?T 的）包成 Seq，链上接一节节，最后接 for，或者用出口跑完。
- 不分配的一节：filter / map / filter_map / flat_map / take / skip / take_while / skip_while / step_by / enumerate / zip / chain /
  inspect / scan / dedup / intersperse；源头：items(切片)、range、of(迭代器)、rev(切片)、chunks(切片, n)、windows(切片, n)、
  cycle(切片)（一圈圈没有头）、repeat(值, n)；
- 自己一个个取、要先看一眼下一个的（词法、解析）：peekable()，给的是带 peek / next / next_if 的迭代器；
- 要分配的一节（分配器写在调用处）：order_by / order_by_desc / then_by / then_by_desc（sort.bsl）、group_by、unique / unique_by、
  join / left_join / right_join / group_join / cross_join（group.bsl）、union_distinct / intersect / except / batches（sets.bsl）、reversed；
- 出口：collect / to_list / to_set / to_map / associate / fold_by / count_by / partition / join_text（分配）、is_empty / equals / min_max / count / sum / avg / fold / reduce / min / max / min_by / max_by /
  any / all / none / contains / find / position / first / last / nth / single / for_each。

    var names = seq.items(users).filter(|u| => u.age >= 18).map(|u| => u.name).collect(a) catch |err| return err;
    names.deinit(a);
    for e in seq.of(&m).take(3) { … }
    const n = seq.of(count(100)).filter(|x| => x % 3 == 0).count();   // 生成器也行：结束时放掉它的帧

每一节都是带 next() 的结构体，lambda 是存在里面的 Fn 值：release 档内联以后就是一个循环（没有间接调用、没有分配）。
跑完的方法（count / sum / fold ……）走内部迭代：每一节的 each(f) 把循环交给源头（切片就是一个计数的循环），
filter 这样的不再是循环套循环，能向量化（Rust 的 try_fold 一样）；for 用 next()。没有 each 的迭代器退回 next()。
跨模块（用户的代码 → std）的内联要等 release 档的 ThinLTO（plan.md）。
边界：
- Seq 拿走它包的迭代器（生成器归它管），每个适配器拿走前面那一截；跑完（collect / count ……）、for 结束或提前 break、deinit 时放掉整条链。
- 带捕获的 lambda 的上下文在写它的函数的栈上：链要在这个函数里用完，不要把链返回出去、存进活得更久的地方。
- 迭代器给的是值（切片的元素拷一份）；要改元素用 for *x in xs。
*//

import std.core.mem;
import std.core.testing;
import std.core.collections.list.{RawList};
import std.core.collections.hash_map.{HashMap, Set};
import std.core.collections.grouping.{Grouping};

// 序列、迭代器、容器的元素类型（用户 2026-12-20 定的 Item 约定，query.md 第 6.1 节）：
// 切片、数组取元素；指向它们的指针先解引用；带 next() 的（迭代器、Seq、生成器、查询当值）是 next() 的 ?T 里的 T；
// 带 iter() 的容器（Set、HashMap）先取迭代器；List / RawList 取 items 的元素。查询、数据库的计划类型也走这里：`Item(#TypeOf(查询值))`
pub fn Item(S: type) type {
    const k = #type_kind(S);
    if (k == .slice or k == .array) return #elem(S);
    if (k == .pointer) return Item(#elem(S));
    if (comptime #has_method(S, "next")) return #elem(#return_type(#TypeOf(S.next)));
    if (comptime #has_method(S, "iter")) return Item(#return_type(#TypeOf(S.iter)));
    if (comptime #has_field(S, "items")) { // List / RawList：它的 items
        for f in #fields(S) {
            if (f.name == "items") return Item(f.type);
        }
    }
    #compile_error($"{#type_name(S)} has no element type: it is not a slice, an array, an iterator (next()) or a container (iter())");
}

/// 能 for 走一遍的都能接成流水线：seq.of(xs).filter(…)。切片、迭代器（生成器、text.chars(s)、s.split(",")、查询当值、自己写的
/// 带 next() 的）直接给；数组、容器给它的地址，seq.of(&m)——流水线只是借着它，给值的话拷进来的那份一返回就没了
@also_called("from", "iter", "stream")
pub fn of(it: $I) Seq(IterOf(I)) {
    return .{ .inner = iter_of(it) };
}

// 切片的元素（按值给出）
pub fn items(xs: []const $T) Seq(SliceIter(T)) {
    return .{ .inner = .{ .xs = xs } };
}

// [lo, hi) 的整数
pub fn range(lo: usize, hi: usize) Seq(Range) {
    return .{ .inner = .{ .i = lo, .end = hi } };
}

// [lo, hi) 的整数，从大的往小的给（倒着数，不分配）：for i in seq.range_down(0, n) { … }
pub fn range_down(lo: usize, hi: usize) Seq(RangeDown) {
    return .{ .inner = .{ .lo, .i = hi } };
}

// chain 的另一段：元素类型要是 T（在签名里查，不对就报这一条，不连带出 Chain 里的错）
fn SameItem(T: type, J: type) type {
    if (Item(J) != T) #compile_error($"seq.chain: both sides give the same type, found {T} and {Item(J)}");
    return J;
}

// 有 deinit 的放掉（生成器的帧），没有的什么都不做
pub fn drop(it: *$I) void {
    if (#has_method(I, "deinit")) it.deinit();
}

// 内部迭代：把剩下的一个个交给 f，f 返回 false 就停；返回有没有走完（被 f 叫停是 false）。
// 迭代器有 each 就用它（循环在源头里），没有就不停 next()
pub fn drive(it: *$I, f: Fn(Item(I)) bool) bool {
    if (#has_method(I, "each")) return it.each(f);
    while (it.next()) |x| if (!f(x)) return false;
    return true;
}

pub const Seq(I: type) = struct {
    inner: I,

    const T = Item(I);

    pub fn next(self: *Self) ?T {
        return self.inner.next();
    }

    pub fn each(self: *Self, f: Fn(T) bool) bool {
        return drive(&self.inner, f);
    }

    // 放掉整条链（for 结束时自动调）
    pub fn deinit(self: *Self) void {
        drop(&self.inner);
    }

    // ---- 适配器：拿走这条链，接上一节 ----

    // 只留 f 说是的
    @releases
    @also_called("where", "filtered", "keep", "retain", "select_if", "grep")
    pub fn filter(self: Self, f: Fn(T) bool) Seq(Filter(I)) {
        return .{ .inner = .{ .src = self.inner, .f = f } };
    }

    // 每个换成 f(x)；R 从 lambda 推出来
    @releases
    @also_called("select", "mapped", "transform", "project", "convert_all")
    pub fn map(self: Self, f: Fn(T) $R) Seq(Map(I, R)) {
        return .{ .inner = .{ .src = self.inner, .f = f } };
    }

    // 最多前 n 个（拿够了就不再往前要）
    @releases
    @also_called("limit", "first_n", "take_n")
    pub fn take(self: Self, n: usize) Seq(Take(I)) {
        return .{ .inner = .{ .src = self.inner, .left = n } };
    }

    // 跳过前 n 个
    @releases
    @also_called("drop", "offset", "skip_n", "advance")
    pub fn skip(self: Self, n: usize) Seq(Skip(I)) {
        return .{ .inner = .{ .src = self.inner, .left = n } };
    }

    // f 说是的时候一直给，第一个不是的就结束
    @releases
    pub fn take_while(self: Self, f: Fn(T) bool) Seq(TakeWhile(I)) {
        return .{ .inner = .{ .src = self.inner, .f = f } };
    }

    // 开头 f 说是的都跳过，之后的全给
    @releases
    @also_called("drop_while")
    pub fn skip_while(self: Self, f: Fn(T) bool) Seq(SkipWhile(I)) {
        return .{ .inner = .{ .src = self.inner, .f = f } };
    }

    // 带上序号：.{ .index, .value }
    @releases
    @also_called("with_index", "indexed", "zip_with_index", "each_with_index")
    pub fn enumerate(self: Self) Seq(Enumerate(I)) {
        return .{ .inner = .{ .src = self.inner } };
    }

    // 两边一对一对地给：.{ .a, .b }，短的一边完了就结束（other 收什么同 seq.of：切片、迭代器、Seq、容器的地址；也归这条链）
    @releases
    pub fn zip(self: Self, other: $J) Seq(Zip(I, IterOf(J))) {
        return .{ .inner = .{ .a = self.inner, .b = iter_of(other) } };
    }

    // 先给完自己的，再给 other 的（元素类型要一样；other 收什么同 zip）
    @releases
    @also_called("concat", "append", "followed_by", "extend", "plus")
    pub fn chain(self: Self, other: $J) Seq(Chain(I, IterOf(SameItem(T, J)))) {
        return .{ .inner = .{ .a = self.inner, .b = iter_of(other) } };
    }

    // 每个换成 f(x)，是 null 的丢掉（Rust 的 filter_map、Kotlin 的 mapNotNull）
    @releases
    @also_called("map_not_null", "compact_map", "choose", "map_some")
    pub fn filter_map(self: Self, f: Fn(T) ?$R) Seq(FilterMap(I, R)) {
        return .{ .inner = .{ .src = self.inner, .f = f } };
    }

    // 每个换成 f(x) 给的一串（切片或者迭代器），接起来（Java 的 flatMap、C# 的 SelectMany）
    @releases
    @also_called("select_many", "flatten", "flat", "mapcat", "map_many")
    pub fn flat_map(self: Self, f: Fn(T) $J) Seq(FlatMap(I, J)) {
        return .{ .inner = .{ .src = self.inner, .f = f } };
    }

    // 每隔 n 个取一个（第一个总取；Rust 的 step_by）
    @releases
    @also_called("step", "stride", "every_nth", "take_every")
    pub fn step_by(self: Self, n: usize) Seq(StepBy(I)) {
        return .{ .inner = .{ .src = self.inner, .n = if (n == 0) 1 else n } };
    }

    // 经过时看一眼（调试、记日志；Java 的 peek、Rust 的 inspect）
    @releases
    @also_called("tap", "on_each", "peek")
    pub fn inspect(self: Self, f: Fn(T) void) Seq(Inspect(I)) {
        return .{ .inner = .{ .src = self.inner, .f = f } };
    }

    // 一路折、每一步的结果都给出来（Rust 的 scan、Kotlin 的 runningFold 不含初值）
    @releases
    @also_called("running_fold", "running_reduce", "prefix_fold")
    pub fn scan(self: Self, init: $A, f: Fn(A, T) A) Seq(Scan(I, A)) {
        return .{ .inner = .{ .src = self.inner, .acc = init, .f = f } };
    }

    // 每两个中间插一个 x（分隔符、逗号记号）
    @releases
    @also_called("separated_by", "interpose", "interleave_with", "intercalate")
    pub fn intersperse(self: Self, x: T) Seq(Intersperse(I)) {
        return .{ .inner = .{ .src = self.inner, .x = x } };
    }

    /// 能先看一眼下一个是什么再决定取不取：var t = seq.items(tokens).peekable(); if (t.next_if(|k| => k == .minus)) |_| …
    @releases
    @also_called("lookahead", "look_ahead", "buffered")
    pub fn peekable(self: Self) Peek(I) {
        return .{ .src = self.inner };
    }

    // 连着一样的只留第一个（用 ==；Rust 的 dedup）
    @releases
    @also_called("distinct_until_changed", "unique_adjacent", "dedupe", "remove_repeats")
    pub fn dedup(self: Self) Seq(Dedup(I)) {
        return .{ .inner = .{ .src = self.inner } };
    }

    // ---- 要分配的一节（分配器写在调用处）----

    // 按 f 的键排（稳定；收进 a 的 List，第一次取的时候排）
    @releases
    @also_called(
        "sort", "sorted", "sort_by", "sorted_by", "sort_by_key", "sorted_by_key", "order", "order_by_ascending",
        "sort_with", "sorted_with"
    )
    pub fn order_by(self: Self, a: mem.Allocator, f: Fn(T) $K) Seq(Sorted(T, By(T, K, NoKey(T)))) {
        return .{ .inner = .{ .a = a, .items = self.collect(a), .keys = .{ .prev = .{}, .f = f, .desc = false } } };
    }

    @releases
    @also_called(
        "order_by_descending", "sort_desc", "sorted_desc", "sort_by_desc", "sorted_by_descending", "sort_descending"
    )
    pub fn order_by_desc(self: Self, a: mem.Allocator, f: Fn(T) $K) Seq(Sorted(T, By(T, K, NoKey(T)))) {
        return .{ .inner = .{ .a = a, .items = self.collect(a), .keys = .{ .prev = .{}, .f = f, .desc = true } } };
    }

    // 前面的键一样时再按 f 比（紧跟在 order_by / then_by 后面）
    @releases
    @also_called("then_sort_by", "then_by_key", "then_order_by")
    pub fn then_by(self: Self, f: Fn(T) $K) Seq(Sorted(T, By(T, K, KeysOf(I)))) {
        return .{ .inner = .{
            .a = self.inner.a,
            .items = self.inner.items,
            .keys = .{ .prev = self.inner.keys, .f = f, .desc = false }
        } };
    }

    @releases
    @also_called("then_by_descending", "then_order_by_descending")
    pub fn then_by_desc(self: Self, f: Fn(T) $K) Seq(Sorted(T, By(T, K, KeysOf(I)))) {
        return .{ .inner = .{
            .a = self.inner.a,
            .items = self.inner.items,
            .keys = .{ .prev = self.inner.keys, .f = f, .desc = true }
        } };
    }

    // 按键分组（键按第一次出现的先后）：给 Group（.key、.items、count / sum(|x| => …) / min / max / avg ……）
    @releases
    @also_called("grouped", "grouping_by", "to_lookup", "into_groups", "group")
    pub fn group_by(self: Self, a: mem.Allocator, f: Fn(T) $K) Seq(Groups(K, T)) {
        var g = Grouping(K, T){};
        var s = self;
        while (s.next()) |x| g.push(a, f(x), x);
        s.deinit();
        return .{ .inner = .{ .a = a, .g = g } };
    }

    // 去重：留第一次出现的（distinct 是关键字：叫 unique，同 Rust 的 itertools）
    @releases
    @also_called("distinct", "uniq", "deduplicate")
    pub fn unique(self: Self, a: mem.Allocator) Seq(Distinct(I, T)) {
        return .{ .inner = .{ .a = a, .src = self.inner } };
    }

    @releases
    @also_called("distinct_by", "uniq_by")
    pub fn unique_by(self: Self, a: mem.Allocator, f: Fn(T) $K) Seq(Distinct(I, K)) {
        return .{ .inner = .{ .a = a, .src = self.inner, .key = f } };
    }

    // 哈希连接：other 按 kr 的键收进表，自己按 kl 的键去配，配上的给 .{ .a = 自己的, .b = 另一边的 }
    @releases
    @also_called("inner_join", "equi_join")
    pub fn join(
        self: Self, a: mem.Allocator, other: $J, kl: Fn(T) $K, kr: Fn(Item(J)) K
    ) Seq(Join(I, Item(J), K, false)) {
        return .{ .inner = .{ .a = a, .src = self.inner, .kl = kl, .table = build_table(a, Item(J), K, other, kr) } };
    }

    // 同 join，没配上的也给一次（.b 是 null）
    @releases
    @also_called("left_outer_join")
    pub fn left_join(
        self: Self, a: mem.Allocator, other: $J, kl: Fn(T) $K, kr: Fn(Item(J)) K
    ) Seq(Join(I, Item(J), K, true)) {
        return .{ .inner = .{ .a = a, .src = self.inner, .kl = kl, .table = build_table(a, Item(J), K, other, kr) } };
    }

    // 同 left_join，方向反过来：另一边的每个都给，自己没配上的 .a 是 null（先走自己配上的，剩下的照另一边的先后放在最后）
    @releases
    @also_called("right_outer_join")
    pub fn right_join(
        self: Self, a: mem.Allocator, other: $J, kl: Fn(T) $K, kr: Fn(Item(J)) K
    ) Seq(RightJoin(I, Item(J), K)) {
        return .{ .inner = RightJoin(I, Item(J), K).init(a, self.inner, other, kl, kr) };
    }

    // 每个配上它的一组：.{ .a = 自己的, .b = 另一边键一样的（借的切片，没有的是空的） }（C# 的 GroupJoin）
    @releases
    pub fn group_join(
        self: Self, a: mem.Allocator, other: $J, kl: Fn(T) $K, kr: Fn(Item(J)) K
    ) Seq(GroupJoin(I, Item(J), K)) {
        return .{ .inner = .{ .a = a, .src = self.inner, .kl = kl, .table = build_table(a, Item(J), K, other, kr) } };
    }

    // 每一对（另一边先收进 a）
    @releases
    @also_called("cartesian_product", "cartesian", "combinations_with")
    pub fn cross_join(self: Self, a: mem.Allocator, other: $J) Seq(CrossJoin(I, Item(J))) {
        var list: RawList(Item(J)) = .{};
        for u in other { list.push(a, u); }
        return .{ .inner = .{ .a = a, .src = self.inner, .list = list } };
    }

    // 两边合起来去重（自己的在前）
    @releases
    @also_called("union")
    pub fn union_distinct(self: Self, a: mem.Allocator, other: $J) Seq(Distinct(Chain(I, IterOf(J)), T)) {
        return .{ .inner = .{ .a = a, .src = .{ .a = self.inner, .b = iter_of(other) } } };
    }

    // 两边都有的（去重）
    @releases
    @also_called("intersection")
    pub fn intersect(self: Self, a: mem.Allocator, other: $J) Seq(Within(I, true)) {
        return .{ .inner = .{ .a = a, .src = self.inner, .other = set_of(a, T, other) } };
    }

    // 只有自己有的（去重）
    @releases
    @also_called("difference", "minus", "subtract")
    pub fn except(self: Self, a: mem.Allocator, other: $J) Seq(Within(I, false)) {
        return .{ .inner = .{ .a = a, .src = self.inner, .other = set_of(a, T, other) } };
    }

    // 每 n 个一批（最后一批可能不满）；一批借到取下一批为止
    @releases
    @also_called("chunk", "chunked", "chunks", "batch", "batched", "in_groups_of", "each_slice")
    pub fn batches(self: Self, a: mem.Allocator, n: usize) Seq(Batches(I)) {
        return .{ .inner = .{ .a = a, .src = self.inner, .n = #max(n, 1) } };
    }

    // 倒过来（收进 a；切片上不分配的是 rev）
    @releases
    @also_called("reverse", "rev")
    pub fn reversed(self: Self, a: mem.Allocator) Seq(Reversed(T)) {
        const list = self.collect(a);
        return .{ .inner = .{ .a = a, .i = list.items.len, .list = list } };
    }

    // ---- 跑完：拿结果、放掉整条链 ----

    // 同 collect（C#、Kotlin 的叫法）
    @releases
    pub fn to_list(self: Self, a: mem.Allocator) RawList(T) {
        return self.collect(a);
    }

    // 收进集合（重复的留一个）
    @releases
    @also_called("to_hash_set", "into_set")
    pub fn to_set(self: Self, a: mem.Allocator) Set(T) {
        var s = self;
        defer s.deinit();
        var out = Set(T){};
        while (s.next()) |x| _ = out.put(a, x);
        return out;
    }

    // 按 f 的键收成表（同一个键后来的盖掉先来的；Kotlin 的 associateBy、C# 的 ToDictionary）
    @releases
    @also_called("to_dictionary", "to_dict", "to_hash_map", "associate_by", "key_by", "index_by", "to_map_by")
    pub fn to_map(self: Self, a: mem.Allocator, f: Fn(T) $K) HashMap(K, T) {
        var s = self;
        defer s.deinit();
        var out = HashMap(K, T){};
        while (s.next()) |x| out.put(a, f(x), x);
        return out;
    }

    // 键、值各由一个函数给（同一个键后来的盖掉先来的；Kotlin 的 associate、C# 的 ToDictionary(键, 值)）
    @releases
    @also_called("associate_with", "to_map_with")
    pub fn associate(self: Self, a: mem.Allocator, key: Fn(T) $K, value: Fn(T) $V) HashMap(K, V) {
        var s = self;
        defer s.deinit();
        var out = HashMap(K, V){};
        while (s.next()) |x| out.put(a, key(x), value(x));
        return out;
    }

    // 按键各折各的，不留成员：组多、只要汇总时比 group_by 省内存（C# 的 AggregateBy、Java 的 groupingBy(键, reducing)）
    @releases
    @also_called("aggregate_by", "group_fold")
    pub fn fold_by(self: Self, a: mem.Allocator, key: Fn(T) $K, init: $A, f: Fn(A, T) A) HashMap(K, A) {
        var s = self;
        defer s.deinit();
        var out = HashMap(K, A){};
        while (s.next()) |x| {
            const k = key(x);
            if (out.get_ptr(k)) |acc| acc.* = f(acc.*, x) else out.put(a, k, f(init, x));
        }
        return out;
    }

    // 每个键出现几次（C# 的 CountBy、Kotlin 的 eachCount）
    @releases
    @also_called("frequencies", "tally", "counts", "value_counts", "histogram")
    pub fn count_by(self: Self, a: mem.Allocator, key: Fn(T) $K) HashMap(K, usize) {
        return self.fold_by(a, key, 0 as usize, |n, _| => n + 1);
    }

    // 一个都没有
    @releases
    pub fn is_empty(self: Self) bool {
        return self.first() == null;
    }

    // 和另一边一样长、逐个相等（C# 的 SequenceEqual、Rust 的 eq）
    @releases
    @also_called("sequence_equal")
    pub fn equals(self: Self, other: $J) bool {
        var s = self;
        defer s.deinit();
        var o = of(iter_of(other));
        defer o.deinit();
        while (s.next()) |x| {
            const y = o.next() ?? return false;
            if (x != y) return false;
        }
        return o.next() == null;
    }

    // 最小和最大的，走一遍（空的是 null）
    @releases
    pub fn min_max(self: Self) ?MinMax(T) {
        var s = self;
        defer s.deinit();
        const x0 = s.next() ?? return null;
        var out = MinMax(T){ .min = x0, .max = x0 };
        while (s.next()) |x| {
            if (order_of(T, x, out.min) < 0) out.min = x;
            if (order_of(T, x, out.max) > 0) out.max = x;
        }
        return out;
    }

    // 按 f 分成两堆：是的、不是的（Kotlin 的 partition）
    @releases
    @also_called("partition_by", "span_by")
    pub fn partition(self: Self, a: mem.Allocator, f: Fn(T) bool) Partition(T) {
        var s = self;
        defer s.deinit();
        var out = Partition(T){};
        while (s.next()) |x| {
            if (f(x)) out.yes.push(a, x) else out.no.push(a, x);
        }
        return out;
    }

    // 文本接起来，中间夹 sep（元素是 []const u8；Java 的 joining、Kotlin 的 joinToString）
    @releases
    @also_called("join_to_string", "concat_text", "joined", "string_join")
    pub fn join_text(self: Self, a: mem.Allocator, sep: []const u8) []u8 {
        var s = self;
        defer s.deinit();
        var out: RawList(u8) = .{};
        var first_one = true;
        while (s.next()) |x| {
            if (!first_one) out.append_slice(a, sep);
            first_one = false;
            out.append_slice(a, x);
        }
        return out.to_owned_slice(a);
    }

    // 平均数（空的是 null；元素是数）
    @releases
    @also_called("average", "mean")
    pub fn avg(self: Self) ?f64 {
        var s = self;
        defer s.deinit();
        var total: f64 = 0;
        var n: usize = 0;
        _ = drive(&s.inner, |x| => {
            total += x as f64;
            n += 1;
            return true;
        });
        return if (n == 0) null else total / (n as f64);
    }

    // 拿第一个当初值一路折（空的是 null；Rust 的 reduce）
    @releases
    @also_called("reduce_left", "fold_first")
    pub fn reduce(self: Self, f: Fn(T, T) T) ?T {
        var s = self;
        defer s.deinit();
        var acc = s.next() ?? return null;
        _ = drive(&s.inner, |x| => {
            acc = f(acc, x);
            return true;
        });
        return acc;
    }

    // 按 f 的键最小 / 最大的那个（一样的给第一个）
    @releases
    pub fn min_by(self: Self, f: Fn(T) $K) ?T {
        var s = self;
        defer s.deinit();
        var out = s.next() ?? return null;
        var best = f(out);
        _ = drive(&s.inner, |x| => {
            const k = f(x);
            if (order_of(K, k, best) < 0) {
                out = x;
                best = k;
            }
            return true;
        });
        return out;
    }

    @releases
    pub fn max_by(self: Self, f: Fn(T) $K) ?T {
        var s = self;
        defer s.deinit();
        var out = s.next() ?? return null;
        var best = f(out);
        _ = drive(&s.inner, |x| => {
            const k = f(x);
            if (order_of(K, k, best) > 0) {
                out = x;
                best = k;
            }
            return true;
        });
        return out;
    }

    // 一个都没有 f 说是的（空的是 true；Java 的 noneMatch）
    @releases
    pub fn none(self: Self, f: Fn(T) bool) bool {
        return !self.any(f);
    }

    // 有没有等于 x 的（用 ==）
    @releases
    @also_called("includes", "has")
    pub fn contains(self: Self, x: T) bool {
        return self.any(|y| => y == x);
    }

    // 第一个 f 说是的在第几个（从 0 数）
    @releases
    @also_called("index_of", "find_index", "index_where")
    pub fn position(self: Self, f: Fn(T) bool) ?usize {
        var s = self;
        defer s.deinit();
        var i: usize = 0;
        var out: ?usize = null;
        _ = drive(&s.inner, |x| => {
            if (f(x)) {
                out = i;
                return false;
            }
            i += 1;
            return true;
        });
        return out;
    }

    // 第 n 个（从 0 数）
    @releases
    @also_called("element_at", "at", "get")
    pub fn nth(self: Self, n: usize) ?T {
        var s = self;
        defer s.deinit();
        var i: usize = 0;
        while (s.next()) |x| {
            if (i == n) return x;
            i += 1;
        }
        return null;
    }

    // 正好一个：没有报 no_items，多于一个报 many_items（C# 的 Single）
    @releases
    @also_called("sole", "only", "exactly_one")
    pub fn single(self: Self) !T {
        var s = self;
        defer s.deinit();
        const x = s.next() ?? return error.no_items;
        if (s.next() != null) return error.many_items;
        return x;
    }

    // 每个交给 f（Java 的 forEach）
    @releases
    @also_called("for_each_item", "do_each")
    pub fn for_each(self: Self, f: Fn(T) void) void {
        var s = self;
        defer s.deinit();
        _ = drive(&s.inner, |x| => {
            f(x);
            return true;
        });
    }

    // ---- 跑完：拿结果、放掉整条链 ----

    // 收进新的 List（调用方 deinit 它）
    @releases
    @also_called("to_list", "to_vec", "collect_vec", "into_list")
    pub fn collect(self: Self, a: mem.Allocator) RawList(T) {
        var s = self;
        var out: RawList(T) = .{};
        while (s.next()) |x| out.push(a, x);
        s.deinit();
        return out;
    }

    /// 收进新的一段（用完 mem.free）：给函数返回、存进字段
    @releases
    @also_called("to_array", "to_owned", "to_owned_slice", "collect_slice")
    pub fn to_slice(self: Self, a: mem.Allocator) []T {
        var out = self.collect(a);
        return out.to_owned_slice(a);
    }

    /// f 说是的有几个（切片的 xs.count_where 同名）
    @releases
    @also_called("count_if", "how_many")
    pub fn count_where(self: Self, f: Fn(T) bool) usize {
        var s = self;
        defer s.deinit();
        var n: usize = 0;
        _ = drive(&s.inner, |x| => {
            n += f(x) as usize;
            return true;
        });
        return n;
    }

    // 有几个
    @releases
    @also_called("length", "size")
    pub fn count(self: Self) usize {
        var s = self;
        defer s.deinit();
        var n: usize = 0;
        _ = drive(&s.inner, |_| => {
            n += 1;
            return true;
        });
        return n;
    }

    // 从 init 开始，acc = f(acc, x) 一路折下来
    @releases
    @also_called("aggregate", "fold_left", "accumulate", "inject")
    pub fn fold(self: Self, init: $A, f: Fn(A, T) A) A {
        var s = self;
        defer s.deinit();
        var acc = init;
        _ = drive(&s.inner, |x| => {
            acc = f(acc, x);
            return true;
        });
        return acc;
    }

    // 乘起来（T 要能 *；空的是 1）
    @releases
    @also_called("multiply", "prod")
    pub fn product(self: Self) T {
        return self.fold(1 as T, |acc, x| => acc * x);
    }

    // 加起来（T 要能 +；空的是 0）
    @releases
    @also_called("total", "sum_of", "sum_by")
    pub fn sum(self: Self) T {
        var s = self;
        defer s.deinit();
        var acc = #zero(T);
        _ = drive(&s.inner, |x| => {
            acc = acc + x;
            return true;
        });
        return acc;
    }

    // 有一个 f 说是就是 true（找到就停）
    @releases
    @also_called("some", "exists", "any_match")
    pub fn any(self: Self, f: Fn(T) bool) bool {
        var s = self;
        defer s.deinit();
        return !drive(&s.inner, |x| => !f(x));
    }

    // 全都 f 说是才是 true（空的是 true；碰到不是的就停）
    @releases
    @also_called("every", "all_match")
    pub fn all(self: Self, f: Fn(T) bool) bool {
        var s = self;
        defer s.deinit();
        return drive(&s.inner, f);
    }

    // 第一个 f 说是的
    @releases
    @also_called("find_first", "first_where", "detect", "first_match")
    pub fn find(self: Self, f: Fn(T) bool) ?T {
        var s = self;
        defer s.deinit();
        var out: ?T = null;
        _ = drive(&s.inner, |x| => {
            if (!f(x)) return true;
            out = x;
            return false;
        });
        return out;
    }

    // 第一个
    @releases
    @also_called("first_or_default", "first_or_null", "head", "front")
    pub fn first(self: Self) ?T {
        var s = self;
        defer s.deinit();
        return s.next();
    }

    // 最后一个
    @releases
    @also_called("last_or_default", "last_or_null", "back")
    pub fn last(self: Self) ?T {
        var s = self;
        defer s.deinit();
        var out: ?T = null;
        _ = drive(&s.inner, |x| => {
            out = x;
            return true;
        });
        return out;
    }

    // 最小的（用 <；一样小的给第一个）
    @releases
    @also_called("minimum", "smallest")
    pub fn min(self: Self) ?T {
        var s = self;
        defer s.deinit();
        var out = s.next() ?? return null;
        _ = drive(&s.inner, |x| => {
            if (x < out) out = x;
            return true;
        });
        return out;
    }

    // 最大的（用 <；一样大的给第一个）
    @releases
    @also_called("maximum", "largest")
    pub fn max(self: Self) ?T {
        var s = self;
        defer s.deinit();
        var out = s.next() ?? return null;
        _ = drive(&s.inner, |x| => {
            if (out < x) out = x;
            return true;
        });
        return out;
    }
};

// ---- 源头 ----

// 切片倒着给
pub fn rev(xs: []const $T) Seq(RevIter(T)) {
    return .{ .inner = .{ .xs = xs, .i = xs.len } };
}

// 切片切成每段 n 个（最后一段可能不满；不分配，给子切片；Rust 的 chunks、Kotlin 的 chunked）
pub fn chunks(xs: []const $T, n: usize) Seq(Chunks(T)) {
    return .{ .inner = .{ .xs = xs, .n = if (n == 0) 1 else n } };
}

// 切片上滑动的窗口，每个 n 个（Rust 的 windows、Kotlin 的 windowed）
pub fn windows(xs: []const $T, n: usize) Seq(Windows(T)) {
    return .{ .inner = .{ .xs = xs, .n = if (n == 0) 1 else n } };
}

// 切片一圈圈地给，没有头：配 take、zip 用（轮着发颜色、轮着派活）。空切片什么也不给
pub fn cycle(xs: []const $T) Seq(Cycle(T)) {
    return .{ .inner = .{ .xs = xs } };
}

// 同一个值给 n 次
pub fn repeat(x: $T, n: usize) Seq(Repeat(T)) {
    return .{ .inner = .{ .x = x, .left = n } };
}

pub const Cycle(T: type) = struct {
    xs: []const T,
    i: usize = 0,

    pub fn next(self: *Self) ?T {
        if (self.xs.len == 0) return null;
        defer self.i = if (self.i + 1 == self.xs.len) 0 else self.i + 1;
        return self.xs[self.i];
    }
};

pub const Repeat(T: type) = struct {
    x: T,
    left: usize,

    pub fn next(self: *Self) ?T {
        if (self.left == 0) return null;
        self.left -= 1;
        return self.x;
    }
};

pub const Intersperse(I: type) = struct {
    src: I,
    x: Item(I),
    ahead: ?Item(I) = null, // 已经取出来、等着给的
    begun: bool = false,

    pub fn next(self: *Self) ?Item(I) {
        if (self.ahead) |v| {
            self.ahead = null;
            return v;
        }
        const v = self.src.next() ?? return null;
        if (!self.begun) {
            self.begun = true;
            return v;
        }
        self.ahead = v;
        return self.x;
    }

    pub fn deinit(self: *Self) void {
        drop(&self.src);
    }
};

// 看得见下一个的迭代器（next() 给 ?T，照样能接 for、seq.of）
pub const Peek(I: type) = struct {
    src: I,
    ahead: ?Item(I) = null, // 看过了、还没取的
    looked: bool = false,

    /// 下一个是什么，不取走；没有了是 null
    pub fn peek(self: *Self) ?Item(I) {
        if (!self.looked) {
            self.ahead = self.src.next();
            self.looked = true;
        }
        return self.ahead;
    }

    pub fn next(self: *Self) ?Item(I) {
        if (!self.looked) return self.src.next();
        self.looked = false;
        return self.ahead;
    }

    /// 下一个合 f 的意才取走，不合的留着、给 null
    @also_called("next_when", "accept", "take_if", "consume_if")
    pub fn next_if(self: *Self, f: Fn(Item(I)) bool) ?Item(I) {
        const x = self.peek() ?? return null;
        return if (f(x)) self.next() else null;
    }

    pub fn deinit(self: *Self) void {
        drop(&self.src);
    }
};

pub const RevIter(T: type) = struct {
    xs: []const T,
    i: usize,

    pub fn next(self: *Self) ?T {
        if (self.i == 0) return null;
        self.i -= 1;
        return self.xs[self.i];
    }
};

pub const Chunks(T: type) = struct {
    xs: []const T,
    n: usize,
    i: usize = 0,

    pub fn next(self: *Self) ?[]const T {
        if (self.i >= self.xs.len) return null;
        const end = #min(self.i + self.n, self.xs.len);
        defer self.i = end;
        return self.xs[self.i..end];
    }
};

pub const Windows(T: type) = struct {
    xs: []const T,
    n: usize,
    i: usize = 0,

    pub fn next(self: *Self) ?[]const T {
        if (self.i + self.n > self.xs.len) return null;
        defer self.i += 1;
        return self.xs[self.i .. self.i + self.n];
    }
};

pub const MinMax(T: type) = struct { min: T, max: T };

pub const Reversed(T: type) = struct {
    a: mem.Allocator,
    list: RawList(T),
    i: usize,

    pub fn next(self: *Self) ?T {
        if (self.i == 0) return null;
        self.i -= 1;
        return self.list.items[self.i];
    }

    pub fn deinit(self: *Self) void {
        self.list.deinit(self.a);
    }
};

// partition 给的两堆
pub const Partition(T: type) = struct {
    yes: RawList(T) = .{},
    no: RawList(T) = .{},

    pub fn deinit(self: *Self, a: mem.Allocator) void {
        self.yes.deinit(a);
        self.no.deinit(a);
    }
};

pub const FilterMap(I: type, R: type) = struct {
    src: I,
    f: Fn(Item(I)) ?R,

    pub fn next(self: *Self) ?R {
        while (self.src.next()) |x| {
            if (self.f(x)) |y| return y;
        }
        return null;
    }

    pub fn deinit(self: *Self) void {
        drop(&self.src);
    }
};

// of、flat_map 走的那一串：切片、指着数组的指针包成 SliceIter，指着容器的取它的 iter()，迭代器（和指着它的指针）原样
pub fn IterOf(J: type) type {
    const k = #type_kind(J);
    if (k == .slice) return SliceIter(#elem(J));
    if (k == .pointer) {
        const E = #elem(J);
        if (#type_kind(E) == .array) return SliceIter(#elem(E));
        if (#has_method(E, "next")) return J;
        if (#has_method(E, "iter")) return #return_type(#TypeOf(E.iter));
        if (#type_kind(E) == .struct_ and #has_field(E, "items"))
            #compile_error($"the items of a {#type_name(E)} are in '.items': 'seq.of(x.items)'");
        return J;
    }
    if (#has_method(J, "next")) return J;
    if (k == .array or #has_method(J, "iter"))
        #compile_error($"the chain only borrows what it goes over: give the address of the {#type_name(J)}, 'seq.of(&x)'");
    if (k == .struct_ and #has_field(J, "items"))
        #compile_error($"the items of a {#type_name(J)} are in '.items': 'seq.of(x.items)'");
    #compile_error($"a chain goes over what a 'for' can go over, and {#type_name(J)} is not that: a slice, an iterator (next()), the address of a container (iter())");
}

fn iter_of(x: $J) IterOf(J) {
    if (comptime #type_kind(J) == .slice) {
        return .{ .xs = x };
    } else if (comptime IterOf(J) == J) {
        return x;
    } else if (comptime #type_kind(#elem(J)) == .array) {
        return .{ .xs = x };
    } else {
        return x.iter();
    }
}

pub const FlatMap(I: type, J: type) = struct {
    src: I,
    f: Fn(Item(I)) J,
    cur: ?IterOf(J) = null,

    pub fn next(self: *Self) ?Item(J) {
        while (true) {
            if (self.cur) |*c| {
                if (c.next()) |y| return y;
                drop(c);
                self.cur = null;
            }
            const x = self.src.next() ?? return null;
            self.cur = iter_of(self.f(x));
        }
    }

    pub fn deinit(self: *Self) void {
        if (self.cur) |*c| drop(c);
        drop(&self.src);
    }
};

pub const StepBy(I: type) = struct {
    src: I,
    n: usize,
    started: bool = false,

    pub fn next(self: *Self) ?Item(I) {
        if (self.started) {
            for _ in [0 .. self.n - 1) {
                _ = self.src.next() ?? return null;
            }
        }
        self.started = true;
        return self.src.next();
    }

    pub fn deinit(self: *Self) void {
        drop(&self.src);
    }
};

pub const Inspect(I: type) = struct {
    src: I,
    f: Fn(Item(I)) void,

    pub fn next(self: *Self) ?Item(I) {
        const x = self.src.next() ?? return null;
        self.f(x);
        return x;
    }

    pub fn deinit(self: *Self) void {
        drop(&self.src);
    }
};

pub const Scan(I: type, A: type) = struct {
    src: I,
    acc: A,
    f: Fn(A, Item(I)) A,

    pub fn next(self: *Self) ?A {
        const x = self.src.next() ?? return null;
        self.acc = self.f(self.acc, x);
        return self.acc;
    }

    pub fn deinit(self: *Self) void {
        drop(&self.src);
    }
};

pub const Dedup(I: type) = struct {
    src: I,
    prev: ?Item(I) = null,

    pub fn next(self: *Self) ?Item(I) {
        while (self.src.next()) |x| {
            if (self.prev) |p| {
                if (p == x) continue;
            }
            self.prev = x;
            return x;
        }
        return null;
    }

    pub fn deinit(self: *Self) void {
        drop(&self.src);
    }
};

pub const SliceIter(T: type) = struct {
    xs: []const T,
    i: usize = 0,

    pub fn next(self: *Self) ?T {
        if (self.i >= self.xs.len) return null;
        const x = self.xs[self.i];
        self.i += 1;
        return x;
    }

    pub fn each(self: *Self, f: Fn(T) bool) bool {
        var i = self.i;
        while (i < self.xs.len) : (i += 1) {
            if (!f(self.xs[i])) {
                self.i = i + 1;
                return false;
            }
        }
        self.i = i;
        return true;
    }
};

pub const RangeDown = struct {
    lo: usize,
    i: usize, // 下一个给的是它的前一个

    pub fn next(self: *RangeDown) ?usize {
        if (self.i <= self.lo) return null;
        self.i -= 1;
        return self.i;
    }
};

pub const Range = struct {
    i: usize,
    end: usize,

    pub fn next(self: *Range) ?usize {
        if (self.i >= self.end) return null;
        const x = self.i;
        self.i += 1;
        return x;
    }

    pub fn each(self: *Range, f: Fn(usize) bool) bool {
        var i = self.i;
        while (i < self.end) : (i += 1) {
            if (!f(i)) {
                self.i = i + 1;
                return false;
            }
        }
        self.i = i;
        return true;
    }
};

// ---- 适配器的每一节（Seq 的方法造它们；字段是公开的，自己拼也行） ----

pub const Filter(I: type) = struct {
    src: I,
    f: Fn(Item(I)) bool,

    pub fn next(self: *Self) ?Item(I) {
        while (self.src.next()) |x| if (self.f(x)) return x;
        return null;
    }

    pub fn each(self: *Self, f: Fn(Item(I)) bool) bool {
        return drive(&self.src, |x| => if (self.f(x)) f(x) else true);
    }

    pub fn deinit(self: *Self) void {
        drop(&self.src);
    }
};

pub const Map(I: type, R: type) = struct {
    src: I,
    f: Fn(Item(I)) R,

    pub fn next(self: *Self) ?R {
        const x = self.src.next() ?? return null;
        return self.f(x);
    }

    pub fn each(self: *Self, f: Fn(R) bool) bool {
        return drive(&self.src, |x| => f(self.f(x)));
    }

    pub fn deinit(self: *Self) void {
        drop(&self.src);
    }
};

pub const Take(I: type) = struct {
    src: I,
    left: usize,

    pub fn next(self: *Self) ?Item(I) {
        if (self.left == 0) return null;
        self.left -= 1;
        return self.src.next();
    }

    // 拿够了停下不算被 f 叫停（chain 的前一段是 take 时还要接着给后一段）
    pub fn each(self: *Self, f: Fn(Item(I)) bool) bool {
        if (self.left == 0) return true;
        var stopped = false;
        _ = drive(&self.src, |x| => {
            self.left -= 1;
            if (!f(x)) {
                stopped = true;
                return false;
            }
            return self.left > 0;
        });
        return !stopped;
    }

    pub fn deinit(self: *Self) void {
        drop(&self.src);
    }
};

pub const Skip(I: type) = struct {
    src: I,
    left: usize,

    pub fn next(self: *Self) ?Item(I) {
        while (self.left > 0) {
            self.left -= 1;
            _ = self.src.next() ?? return null;
        }
        return self.src.next();
    }

    pub fn each(self: *Self, f: Fn(Item(I)) bool) bool {
        while (self.left > 0) {
            self.left -= 1;
            _ = self.src.next() ?? return true;
        }
        return drive(&self.src, f);
    }

    pub fn deinit(self: *Self) void {
        drop(&self.src);
    }
};

pub const TakeWhile(I: type) = struct {
    src: I,
    f: Fn(Item(I)) bool,
    done: bool = false,

    pub fn next(self: *Self) ?Item(I) {
        if (self.done) return null;
        const x = self.src.next() ?? return null;
        if (self.f(x)) return x;
        self.done = true;
        return null;
    }

    pub fn each(self: *Self, f: Fn(Item(I)) bool) bool {
        if (self.done) return true;
        var stopped = false;
        _ = drive(&self.src, |x| => {
            if (!self.f(x)) {
                self.done = true;
                return false;
            }
            if (f(x)) return true;
            stopped = true;
            return false;
        });
        return !stopped;
    }

    pub fn deinit(self: *Self) void {
        drop(&self.src);
    }
};

pub const SkipWhile(I: type) = struct {
    src: I,
    f: Fn(Item(I)) bool,
    started: bool = false,

    pub fn next(self: *Self) ?Item(I) {
        if (self.started) return self.src.next();
        while (self.src.next()) |x| {
            if (!self.f(x)) {
                self.started = true;
                return x;
            }
        }
        return null;
    }

    pub fn each(self: *Self, f: Fn(Item(I)) bool) bool {
        return drive(&self.src, |x| => {
            if (!self.started) {
                if (self.f(x)) return true;
                self.started = true;
            }
            return f(x);
        });
    }

    pub fn deinit(self: *Self) void {
        drop(&self.src);
    }
};

// enumerate 给的：序号和元素
pub const Indexed(T: type) = struct {
    index: usize,
    value: T,
};

pub const Enumerate(I: type) = struct {
    src: I,
    i: usize = 0,

    pub fn next(self: *Self) ?Indexed(Item(I)) {
        const x = self.src.next() ?? return null;
        defer self.i += 1;
        return .{ .index = self.i, .value = x };
    }

    pub fn each(self: *Self, f: Fn(Indexed(Item(I))) bool) bool {
        return drive(&self.src, |x| => {
            const i = self.i;
            self.i += 1;
            return f(.{ .index = i, .value = x });
        });
    }

    pub fn deinit(self: *Self) void {
        drop(&self.src);
    }
};

// zip 给的：两边各一个
pub const Pair(A: type, B: type) = struct {
    a: A,
    b: B,
};

pub const Zip(I: type, J: type) = struct {
    a: I,
    b: J,

    pub fn next(self: *Self) ?Pair(Item(I), Item(J)) {
        const x = self.a.next() ?? return null;
        const y = self.b.next() ?? return null;
        return .{ .a = x, .b = y };
    }

    pub fn deinit(self: *Self) void {
        drop(&self.b);
        drop(&self.a);
    }
};

pub const Chain(I: type, J: type) = struct {
    a: I,
    b: J,
    first_done: bool = false,

    pub fn next(self: *Self) ?Item(I) {
        if (!self.first_done) {
            if (self.a.next()) |x| return x;
            self.first_done = true;
        }
        return self.b.next();
    }

    pub fn each(self: *Self, f: Fn(Item(I)) bool) bool {
        if (!self.first_done) {
            if (!drive(&self.a, f)) return false;
            self.first_done = true;
        }
        return drive(&self.b, f);
    }

    pub fn deinit(self: *Self) void {
        drop(&self.b);
        drop(&self.a);
    }
};

test "Item：切片、数组、带 next() 的迭代器、带 iter() 的容器的元素类型" {
    const a = testing.allocator();
    try #expect(Item([]const u32) == u32);
    try #expect(Item([4]i64) == i64);
    try #expect(Item(*const [4]i64) == i64);
    const Countdown = struct {
        n: u8,
        pub fn next(self: *Self) ?u8 {
            if (self.n == 0) return null;
            self.n -= 1;
            return self.n;
        }
    };
    try #expect(Item(Countdown) == u8);
    var xs = RawList(u16){};
    defer xs.deinit(a);
    try #expect(Item(RawList(u16)) == u16);
}

test "不分配的一节：filter_map / flat_map / step_by / scan / dedup / inspect，源头 rev / chunks / windows" {
    const xs = [_]i32{ 1, 2, 2, 3, 3, 3, 4 };
    try #expect(items(xs[0..]).dedup().count() == 4);
    try #expect(items(xs[0..]).filter_map(|x| => if (x % 2 == 0) (x * 10) as ?i32 else null).sum() == 80);
    const nested = [_][]const i32{ xs[0..2], xs[5..7] };
    try #expect(items(nested[0..]).flat_map(|s| => s).sum() == 10);
    try #expect(range(0, 10).step_by(3).sum() == 18); // 0 3 6 9
    try #expect(range(1, 6).product() == 120 and range(0, 0).product() == 1);
    var down: usize = 0;
    for i in range_down(1, 4) { down = down * 10 + i; }
    try #expect(down == 321 and range_down(3, 3).none(|_| => true) and range_down(0, 5).step_by(2).sum() == 6); // 4 2 0
    try #expect(items(xs[0..3]).scan(0 as i32, |acc, x| => acc + x).last().! == 5);
    var seen: i32 = 0;
    _ = items(xs[0..3]).inspect(|x| => {
        seen += x;
    }).count();
    try #expect(seen == 5);
    try #expect(rev(xs[0..]).first().! == 4);
    try #expect(chunks(xs[0..], 3).count() == 3 and chunks(xs[0..], 3).last().!.len == 1);
    try #expect(windows(xs[0..], 3).count() == 5 and windows(xs[0..], 3).nth(1).![2] == 3);
}

test "出口：to_set / to_map / partition / join_text / avg / reduce / min_by / max_by / none / contains / position / nth / single / for_each" {
    const a = testing.allocator();
    const xs = [_]i32{ 5, 3, 8, 3 };
    var set = items(xs[0..]).to_set(a);
    defer set.deinit(a);
    try #expect(set.len() == 3);
    var m = items(xs[0..]).to_map(a, |x| => x % 2);
    defer m.deinit(a);
    try #expect(m.get(0).! == 8 and m.get(1).! == 3);
    var p = items(xs[0..]).partition(a, |x| => x > 4);
    defer p.deinit(a);
    try #expect(p.yes.items.len == 2 and p.no.items.len == 2);
    const words = [_][]const u8{ "a", "bb", "c" };
    const joined = items(words[0..]).join_text(a, ", ");
    defer mem.free(a, joined);
    try #expect(joined == "a, bb, c");
    try #expect(items(xs[0..]).avg().! == 4.75 and items(xs[0..0]).avg() == null);
    try #expect(items(xs[0..]).reduce(|x, y| => x * y).! == 360);
    try #expect(items(words[0..]).max_by(|w| => w.len).! == "bb" and items(words[0..]).min_by(|w| => w).! == "a");
    try #expect(items(xs[0..]).none(|x| => x > 10) and items(xs[0..]).contains(8) and !items(xs[0..]).contains(9));
    try #expect(items(xs[0..]).position(|x| => x == 8).! == 2
        and items(xs[0..]).nth(3).! == 3
        and items(xs[0..]).nth(9) == null);
    try #expect((try items(xs[0..1]).single()) == 5);
    try #expect_error(error.many_items, items(xs[0..]).single());
    try #expect_error(error.no_items, items(xs[0..0]).single());
    var total: i32 = 0;
    items(xs[0..]).for_each(|x| => {
        total += x;
    });
    try #expect(total == 19);
}

test "cycle、repeat、intersperse" {
    const a = testing.allocator();
    const xs = [_]i32{ 1, 2, 3 };
    var round = cycle(&xs).take(7).collect(a);
    defer round.deinit(a);
    try #expect(round.items.eql(&.{ 1, 2, 3, 1, 2, 3, 1 }));
    try #expect(cycle(xs[0..0]).take(3).count() == 0 and repeat(5 as u8, 4).sum() == 20 and repeat("x", 0).is_empty());
    var mixed = items(&xs).intersperse(0).collect(a);
    defer mixed.deinit(a);
    try #expect(mixed.items.eql(&.{ 1, 0, 2, 0, 3 }));
    try #expect(items(xs[0..1]).intersperse(9).count() == 1 and items(xs[0..0]).intersperse(9).count() == 0);
}

test "zip、chain 的另一边：切片、数组的地址、容器的地址、迭代器都收" {
    const a = testing.allocator();
    const xs: []const u32 = &.{ 1, 2, 3 };
    const more = [_]u32{ 7, 8 };
    var m = items(xs).zip(&more).map(|p| => p.a * 10 + p.b).collect(a);
    defer m.deinit(a);
    try #expect(m.items.eql(&.{ 17, 28 }));
    var both = items(xs).chain(&more).chain(xs[2..]).chain(items(xs[0..1])).collect(a);
    defer both.deinit(a);
    try #expect(both.items.eql(&.{ 1, 2, 3, 7, 8, 3, 1 }));
    var s: Set(u32) = .{};
    defer s.deinit(a);
    s.put(a, 40);
    try #expect(items(xs).chain(&s).sum() == 46 and items(xs).zip("ab").count() == 2);
}

test "peekable：看了不取，next_if 合意才取；null 元素也分得清" {
    var t = items("12+3").peekable();
    var n: u32 = 0;
    while (t.next_if(|c| => c >= '0' and c <= '9')) |c| { n = n * 10 + (c - '0'); }
    try #expect(n == 12
        and t.peek() == '+'
        and t.peek() == '+'
        and t.next() == '+'
        and t.next() == '3'
        and t.peek() == null);
    try #expect(t.next() == null and t.next_if(|_| => true) == null);
    var left: u32 = 0;
    var u = range(0, 5).peekable();
    _ = u.peek();
    for x in u { left += x as u32; }
    try #expect(left == 10);
}
