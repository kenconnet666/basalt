// L7：engine.sum_tree（移植自 C++ 引擎的 src/text/buffer/sum_tree.h），测试照那边的两个搬：
// 随机切开、拼接、就地改叶子后和对照的数组一致，结构合规，快照不受影响，内存放干净（测试分配器查）；大量项并行建树，高度是对数级
// #test
// #output: ok   随机切开、拼接、就地改叶子后和数组一致，结构合规，快照不受影响
// #output: ok   大量项并行建树，高度是对数级
// #output: 2 passed, 0 failed
// #o2-again: skip 自举的生成器在这里第二遍 O2 还能再省（SumTree.seek / Blake3.final，docs/plan.md 记着、原因还没找到）
import std.core.mem;
import std.thread.tasks;
import std.core.testing;
import std.core.{List};
import engine.sum_tree;

// 项是整数，摘要是个数和总和
const CountSum = struct {
    count: u64 = 0,
    sum: u64 = 0,

    pub fn add(self: *CountSum, o: *const CountSum) void {
        self.count += o.count;
        self.sum += o.sum;
    }
};

const IntTraits = struct {
    pub const Item = u32;
    pub const Summary = CountSum;
    pub const leaf_capacity: usize = 4; // 小容量：几百项就有好几层，切开拼接的各种情况都走到
    pub const fanout: usize = 4;

    pub fn summarize(x: *const u32) CountSum {
        return .{ .count = 1, .sum = x.* as u64 };
    }
};

const IntTree = sum_tree.SumTree(IntTraits);

fn same(x: *const CountSum, y: *const CountSum) bool {
    return x.count == y.count and x.sum == y.sum;
}

fn valid(t: *const IntTree) bool {
    return t.check(same);
}

// 树里的项按顺序和 ref 一样
fn equals(t: *const IntTree, ref: []const u32) bool {
    var c = t.first();
    var i: usize = 0;
    while (c.valid()) : (c.next()) {
        if (i >= ref.len or c.item().* != ref[i]) return false;
        i += 1;
    }
    return i == ref.len;
}

// 按下标切：前 k 项去左边（消耗 t）
fn split_at(a: mem.Allocator, t: *IntTree, k: usize) IntTree.Halves {
    return t.split(a, |s| => s.count <= k);
}

// 固定种子的伪随机数（xorshift64*）：结果和平台无关
const Rng = struct {
    s: u64,

    fn next(self: *Rng) u32 {
        self.s ^= self.s >> 12;
        self.s ^= self.s << 25;
        self.s ^= self.s >> 27;
        return ((self.s *% 2685821657736338717) >> 32) as u32;
    }

    fn below(self: *Rng, n: usize) usize {
        return (self.next() as usize) % n;
    }
};

// 快照和拍的时候的项
const Snapshot = struct { tree: IntTree, items: []u32 };

test "随机切开、拼接、就地改叶子后和数组一致，结构合规，快照不受影响" {
    const a = testing.allocator();
    var rng = Rng{ .s = 7 };
    var ref: List(u32) = .{};
    for (0..300) |i| (ref.push(a, i as u32) catch |err| { ref.deinit(a); return err; });
    var tree = IntTree.from_items(a, null, ref.items);
    #expect(valid(&tree)) catch |err| { tree.deinit(a); ref.deinit(a); return err; };
    #expect(equals(&tree, ref.items)) catch |err| { tree.deinit(a); ref.deinit(a); return err; };
    var snaps: List(Snapshot) = .{};
    const release: Fn() void = || => {
        for (snaps.items) |*sn| {
            sn.tree.deinit(a);
            mem.free(a, sn.items);
        }
    };
    const failed_with: ?anyerror = finish: {
        var ins: [12]u32 = undefined;
        for (0..2000) |round| {
            var lo = rng.below(ref.len() + 1);
            var hi = rng.below(ref.len() + 1);
            if (lo > hi) {
                const t = lo;
                lo = hi;
                hi = t;
            }
            const n_ins = rng.below(12);
            for (0..n_ins) |i| ins[i] = rng.next() % 1000;
            const with = ins[0..n_ins];
            const kind = rng.below(3);
            if (kind == 0) { // 切成三段，换掉中间
                var h1 = split_at(a, &tree, lo);
                var h2 = split_at(a, &h1.right, hi - lo);
                #expect(valid(&h1.left)) catch |err| break :finish err;
                #expect(valid(&h2.left)) catch |err| break :finish err;
                #expect(valid(&h2.right)) catch |err| break :finish err;
                h2.left.deinit(a);
                tree = IntTree.join(a, IntTree.join(a, h1.left, IntTree.from_items(a, null, with)), h2.right);
                replace(a, &ref, lo, hi, with) catch break :finish error.out_of_memory;
            } else if (kind == 1) { // 就地改叶子：只在不跨叶子、不越界时成功
                const n = hi - lo;
                const ok = tree.replace_in_leaf(a, |s| => s.count > lo, |before, items| => {
                    if (before.count > lo or lo - before.count + n > items.len) return null;
                    const i = lo - before.count;
                    return IntTree.LeafEdit{ .begin = i as usize, .end = (i + n) as usize, .with };
                });
                if (ok) replace(a, &ref, lo, hi, with) catch break :finish error.out_of_memory;
            } else if (snaps.len() < 20) { // 拍快照（以后查它没被改）
                snaps.push(a, .{ .tree = tree.clone(), .items = mem.dupe(a, u32, ref.items) catch |err| break :finish err }) catch |err| break :finish err;
            }
            #expect(valid(&tree)) catch |err| break :finish err;
            #expect(tree.summary().count == ref.len() as u64) catch |err| break :finish err;
            if (round % 50 == 0) (#expect(equals(&tree, ref.items)) catch |err| break :finish err);
        }
        #expect(equals(&tree, ref.items)) catch |err| break :finish err;
        for (snaps.items) |*sn| {
            #expect(valid(&sn.tree)) catch |err| break :finish err;
            #expect(equals(&sn.tree, sn.items)) catch |err| break :finish err;
        }
        // seek 按前缀和定位，游标前后走
        if (ref.len() > 0) {
            const half = ref.len() / 2;
            var before = CountSum{};
            var c = tree.seek(|s| => s.count > half, &before);
            #expect(c.valid()) catch |err| break :finish err;
            #expect(before.count == half as u64) catch |err| break :finish err;
            #expect(c.item().* == ref.items[half]) catch |err| break :finish err;
            c.prev();
            if (half > 0) (#expect(c.item().* == ref.items[half - 1]) catch |err| break :finish err);
            var back: usize = 0;
            var e = tree.last();
            while (e.valid()) : (e.prev()) {
                #expect(e.item().* == ref.items[ref.len() - 1 - back]) catch |err| break :finish err;
                back += 1;
            }
            #expect(back == ref.len()) catch |err| break :finish err;
        }
        break :finish null;
    };
    release(); snaps.deinit(a);
    tree.deinit(a);
    ref.deinit(a);
    if (failed_with) |failure| return failure;
}

// ref 里 [lo, hi) 换成 with
fn replace(a: mem.Allocator, ref: *List(u32), lo: usize, hi: usize, with: []const u32) anyerror!void {
    var out: List(u32) = .{};
    out.append_slice(a, ref.items[0..lo]) catch |err| return err;
    out.append_slice(a, with) catch |err| return err;
    out.append_slice(a, ref.items[hi..]) catch |err| return err;
    ref.deinit(a);
    ref.* = out;
}

test "大量项并行建树，高度是对数级" {
    const a = testing.allocator();
    const pool = tasks.Pool.init(a, .{ .threads = 3 }) catch |err| return err; // 真开线程：叶子分块在几个线程上建
    const ref = mem.alloc(a, u32, 100000) catch |err| { pool.deinit(); return err; };
    for (ref, 0..) |*x, i| x.* = (i * 3) as u32;
    var t = IntTree.from_items(a, pool, ref);
    const failed_with: ?anyerror = finish: {
        #expect(valid(&t)) catch |err| break :finish err;
        #expect(t.summary().count == ref.len as u64) catch |err| break :finish err;
        #expect(t.height() <= 9) catch |err| break :finish err; // 每个结点至少 2 个：log2(100000 / 2) ≈ 16 是上限，均匀建树应接近 log4
        #expect(equals(&t, ref)) catch |err| break :finish err;
        break :finish null;
    };
    t.deinit(a);
    mem.free(a, ref);
    pool.deinit();
    if (failed_with) |failure| return failure;
}
