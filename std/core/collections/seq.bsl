//*
序列适配器（syntax.md 第 14 节的方法链）：把迭代器（next() 给 ?T 的）包成 Seq，链上 filter / map / take ……，
最后接 for，或者用 collect / count / fold …… 跑完。

    var names = seq.items(users).filter(|u| => u.age >= 18).map(|u| => u.name).collect(a) catch |err| return err;
    names.deinit(a);
    for e in seq.of(m.iter()).take(3) { … }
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

// 把迭代器包成序列：生成器、容器的 iter()、查询当值、自己写的带 next() 的结构体
pub fn of(it: $I) Seq(I) {
    return .{ .inner = it };
}

// 切片的元素（按值给出）
pub fn items(xs: []const $T) Seq(SliceIter(T)) {
    return .{ .inner = .{ .xs = xs } };
}

// [lo, hi) 的整数
pub fn range(lo: usize, hi: usize) Seq(Range) {
    return .{ .inner = .{ .i = lo, .end = hi } };
}

// chain 的另一段：元素类型要是 T（在签名里查，不对就报这一条，不连带出 Chain 里的错）
fn SameItem(T: type, J: type) type {
    if (Item(J) != T) #compile_error($"seq.chain: both sides give the same type, found {T} and {Item(J)}");
    return J;
}

// 有 deinit 的放掉（生成器的帧），没有的什么都不做
fn drop(it: *$I) void {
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
    pub fn filter(self: Self, f: Fn(T) bool) Seq(Filter(I)) {
        return .{ .inner = .{ .src = self.inner, .f = f } };
    }

    // 每个换成 f(x)；R 从 lambda 推出来
    @releases
    pub fn map(self: Self, f: Fn(T) $R) Seq(Map(I, R)) {
        return .{ .inner = .{ .src = self.inner, .f = f } };
    }

    // 最多前 n 个（拿够了就不再往前要）
    @releases
    pub fn take(self: Self, n: usize) Seq(Take(I)) {
        return .{ .inner = .{ .src = self.inner, .left = n } };
    }

    // 跳过前 n 个
    @releases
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
    pub fn skip_while(self: Self, f: Fn(T) bool) Seq(SkipWhile(I)) {
        return .{ .inner = .{ .src = self.inner, .f = f } };
    }

    // 带上序号：.{ .index, .value }
    @releases
    pub fn enumerate(self: Self) Seq(Enumerate(I)) {
        return .{ .inner = .{ .src = self.inner } };
    }

    // 两边一对一对地给：.{ .a, .b }，短的一边完了就结束（other 是迭代器或者 Seq，也归这条链）
    @releases
    pub fn zip(self: Self, other: $J) Seq(Zip(I, J)) {
        return .{ .inner = .{ .a = self.inner, .b = other } };
    }

    // 先给完自己的，再给 other 的（元素类型要一样）
    @releases
    pub fn chain(self: Self, other: $J) Seq(Chain(I, SameItem(T, J))) {
        return .{ .inner = .{ .a = self.inner, .b = other } };
    }

    // ---- 跑完：拿结果、放掉整条链 ----

    // 收进新的 List（调用方 deinit 它）
    @releases
    pub fn collect(self: Self, a: mem.Allocator) RawList(T) {
        var s = self;
        var out: RawList(T) = .{};
        while (s.next()) |x| out.push(a, x);
        s.deinit();
        return out;
    }

    // 有几个
    @releases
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

    // 加起来（T 要能 +；空的是 0）
    @releases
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
    pub fn any(self: Self, f: Fn(T) bool) bool {
        var s = self;
        defer s.deinit();
        return !drive(&s.inner, |x| => !f(x));
    }

    // 全都 f 说是才是 true（空的是 true；碰到不是的就停）
    @releases
    pub fn all(self: Self, f: Fn(T) bool) bool {
        var s = self;
        defer s.deinit();
        return drive(&s.inner, f);
    }

    // 第一个 f 说是的
    @releases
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
    pub fn first(self: Self) ?T {
        var s = self;
        defer s.deinit();
        return s.next();
    }

    // 最后一个
    @releases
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
