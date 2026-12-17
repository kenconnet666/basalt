//*
持久化 B+ 树（移植自 C++ 引擎的 src/text/buffer/sum_tree.h；结构同 Zed 的 sum_tree）：叶子存项，每个结点存各个孩子的摘要；
按摘要的任意一维（字节、行、UTF-16……）二分下降，O(log n) 定位、切开、拼接。rope 是它的第一个用户，以后的显示映射（折叠、软换行）也用它。

- 结点引用计数、写时复制：clone 一棵树 = 根加一份引用（快照），O(1)；改的时候路径上被别人共享的结点先复制，
  独占的（引用计数 1）就地改——没有快照时连续编辑不分配。快照可以交给别的线程读（只读不加锁），引用计数是原子的。
- 每个非根结点至少半满（叶子 leaf_capacity / 2 项，内部结点 fanout / 2 个孩子），所有叶子同深：
  拼接在接缝处合并或匀开不满的结点，切开由每层的拼接收拾，任意次编辑后高度仍是 O(log n)。
- 项和摘要按值整块搬（不调 deinit）。摘要的 add 要满足结合律（不必交换：rope 的“最长行”就不交换）。

树的参数 T 要有（按名字找，同 collections 的写法）：

    pub const Item = …;  pub const Summary = …;    Summary 的 .{} 是零元，s.add(&t) 把 t 接在 s 后面
    pub const leaf_capacity: usize = …;  pub const fanout: usize = …;   每个叶子最多几项、每个内部结点最多几个孩子（4..255）
    pub fn summarize(x: *const Item) Summary;

    var t = Tree.from_items(a, null, items);
    // 用完后调用 t.deinit(a)，提前返回也要释放。
    const halves = t.split(a, |s| => s.count <= k);   // 消耗 t：前 k 项去左边
    t = Tree.join(a, halves.left, halves.right);

定位用“停止谓词”：stop(到这一项为止的前缀摘要) 对前面的项为假、从某一项起为真（单调），落在第一个为真的项上。
改了做法（自己定的）：分配失败直接 panic（C++ 版也是直接中止；结构改到一半的回滚不值得）；结点的内存走调用方给的分配器
（快照可能在别的线程放掉：要线程安全的，一般是 heap.gpa()）；建树的并行交给调用方给的任务池（null 就在这个线程建）。
*//

import std.core.mem;
import std.thread.tasks;

// 落在边界上时偏向哪一边（锚点、夹到字符边界）
pub const Bias = enum(u8) { left, right };

pub const SumTree(T: type) = struct {
    root: ?*Node = null,
    total: T.Summary = .{},

    const leaf_cap: usize = T.leaf_capacity;
    const fanout: usize = T.fanout;
    const leaf_min: usize = leaf_cap / 2;
    const inner_min: usize = fanout / 2;
    const max_depth: usize = 32; // fanout ≥ 4 时 2^32 项也不到 20 层

    // 结点的头：叶子、内部结点的第一个字段（*Node 和 *Leaf / *Inner 互转）
    const Node = struct { refs: u32, height: u8, count: u8 }; // height 0 是叶子
    const Leaf = struct { head: Node, sums: [leaf_cap]T.Summary, items: [leaf_cap]T.Item };
    const Inner = struct { head: Node, sums: [fanout]T.Summary, kids: [fanout]*Node };
    const Pair = struct { a: ?*Node, b: ?*Node }; // b：a 放不下时分出来的右半

    // split 的结果
    pub const Halves = struct { left: SumTree(T), right: SumTree(T) };

    // 就地改叶子的计划：把叶子里 [begin, end) 的项换成 with（with 由调用方持有到 replace_in_leaf 返回）
    pub const LeafEdit = struct { begin: usize, end: usize, with: []const T.Item };

    // 放掉这一份（快照共享的结点还在别的树里）
    pub fn deinit(self: *Self, a: mem.Allocator) void {
        release(a, self.root);
        self.* = .{};
    }

    // 快照：O(1)，以后哪边改都先复制共享的结点
    pub fn clone(self: *const Self) Self {
        retain(self.root);
        return .{ .root = self.root, .total = self.total };
    }

    pub fn is_empty(self: *const Self) bool {
        return self.root == null;
    }

    pub fn summary(self: *const Self) *const T.Summary {
        return &self.total;
    }

    // 叶子是 0 层；空树 -1
    pub fn height(self: *const Self) i32 {
        if (self.root) |r| return r.height as i32;
        return -1;
    }

    // 两棵树是不是同一份结点（快照还没分开）
    pub fn same_root(self: *const Self, o: *const Self) bool {
        return self.root == o.root;
    }

    // ------------------------------------------------------------ 建树

    // 从一串项建树：O(n)，结点尽量满且大小均匀（每个非根结点都过半）
    pub fn from_items(a: mem.Allocator, pool: ?*tasks.Pool, items: []const T.Item) Self {
        return from_fn(a, pool, items.len, |i, out| => {
            out.* = items[i];
        });
    }

    // 同上，第 i 项由 make(i, 叶子里的格子) 就地写（rope 读入大文件时直接在叶子里建块）；叶子多（≥ 256）又给了任务池时并行建
    pub fn from_fn(a: mem.Allocator, pool: ?*tasks.Pool, count: usize, make: Fn(usize, *T.Item) void) Self {
        if (count == 0) return .{};
        const leaves = (count + leaf_cap - 1) / leaf_cap;
        var level = mem.alloc(a, *Node, leaves).!;
        if (pool != null) {
            if (leaves >= 256) {
                tasks.parallel_for(pool, leaves, .{ .min_range = 64 }, |r| => build_leaves(a, count, level, make, r.start, r.end));
            } else {
                build_leaves(a, count, level, make, 0, leaves);
            }
        } else {
            build_leaves(a, count, level, make, 0, leaves);
        }
        while (level.len > 1) {
            const n = level.len;
            const parents = (n + fanout - 1) / fanout;
            const up = mem.alloc(a, *Node, parents).!;
            for k in [0..parents) {
                const first = split_point(n, parents, k);
                const last = split_point(n, parents, k + 1);
                const inr = new_inner(a, level[first].height + 1);
                for i in [first..last) { push_kid(inr, level[i]); }
                up[k] = &inr.head;
            }
            mem.free(a, level);
            level = up;
        }
        const root = level[0];
        mem.free(a, level);
        return from_root(root);
    }

    fn build_leaves(a: mem.Allocator, count: usize, level: []*Node, make: Fn(usize, *T.Item) void, begin: usize, end: usize) void {
        for k in [begin..end) {
            const first = split_point(count, level.len, k);
            const last = split_point(count, level.len, k + 1);
            const l = new_leaf(a);
            l.head.count = (last - first) as u8;
            for i in [first..last) {
                make(i, &l.items[i - first]);
                l.sums[i - first] = T.summarize(&l.items[i - first]);
            }
            level[k] = &l.head;
        }
    }

    // 把 count 个东西均匀分进 parts 份：第 k 份从哪开始
    fn split_point(count: usize, parts: usize, k: usize) usize {
        return count / parts * k + #min(k, count % parts);
    }

    fn from_root(r: ?*Node) Self {
        if (r != null) return .{ .root = r, .total = node_summary(r) };
        return .{};
    }

    // ------------------------------------------------------------ 拼接、切开

    // 把 y 接在 x 后面（消耗两者；共享的结点照样共享）。O(|高度差| + 1)
    pub fn join(a: mem.Allocator, x: Self, y: Self) Self {
        if (x.root == null) return y;
        if (y.root == null) return x;
        return from_root(join_nodes(a, x.root, y.root));
    }

    // 按单调谓词切成两棵（消耗这棵，之后它是空的）：goes_left(到这一项为止的前缀摘要) 为真的项（一段前缀）去左边，其余去右边。O(log² n)
    @releases
    pub fn split(self: *Self, a: mem.Allocator, goes_left: Fn(*const T.Summary) bool) Halves {
        const r = self.root;
        if (r == null) return .{ .left = .{}, .right = .{} };
        self.* = .{};
        var acc: T.Summary = .{};
        const p = split_node(a, r, &acc, goes_left);
        var left: ?*Node = null;
        var right: ?*Node = null;
        if (p.a) |x| left = collapse(a, x);
        if (p.b) |x| right = collapse(a, x);
        return .{ .left = from_root(left), .right = from_root(right) };
    }

    // ------------------------------------------------------------ 只读游标

    // 指向某一项；树（这个游标借用的那一份结点）在用的时候不能被就地改：要跨编辑用就先 clone 一份树（快照）
    pub const Cursor = struct {
        frames: [max_depth]Frame = undefined,
        depth: i32 = -1, // 叶子那一帧的下标；-1 是无效

        const Frame = struct { node: *Node, index: usize };

        pub fn valid(self: *const Cursor) bool {
            return self.depth >= 0;
        }

        fn at(self: *const Cursor) *const Frame {
            return &self.frames[self.depth as usize];
        }

        pub fn item(self: *const Cursor) *const T.Item {
            return &leaf_of(self.at().node).items[self.at().index];
        }

        pub fn item_summary(self: *const Cursor) *const T.Summary {
            return &leaf_of(self.at().node).sums[self.at().index];
        }

        // 这一项所在叶子的全部项和这一项在里面的下标（按块批量处理时用）
        pub fn leaf_items(self: *const Cursor) []const T.Item {
            const n = self.at().node;
            return leaf_of(n).items[0..count_of(n)];
        }

        pub fn leaf_index(self: *const Cursor) usize {
            return self.at().index;
        }

        // 下一项；走出头时游标变无效
        pub fn next(self: *Cursor) void {
            if (self.depth < 0) return;
            const top = self.depth as usize;
            self.frames[top].index += 1;
            if (self.frames[top].index < count_of(self.frames[top].node)) return;
            var d: i32 = self.depth - 1;
            while (d >= 0 and self.frames[d as usize].index + 1 >= count_of(self.frames[d as usize].node)) d -= 1;
            if (d < 0) {
                self.depth = -1;
                return;
            }
            self.frames[d as usize].index += 1;
            while (d < self.depth) : (d += 1) {
                const f = self.frames[d as usize];
                self.frames[(d + 1) as usize] = .{ .node = inner_of(f.node).kids[f.index], .index = 0 };
            }
        }

        // 上一项；走出头时游标变无效
        pub fn prev(self: *Cursor) void {
            if (self.depth < 0) return;
            const top = self.depth as usize;
            if (self.frames[top].index > 0) {
                self.frames[top].index -= 1;
                return;
            }
            var d: i32 = self.depth - 1;
            while (d >= 0 and self.frames[d as usize].index == 0) d -= 1;
            if (d < 0) {
                self.depth = -1;
                return;
            }
            self.frames[d as usize].index -= 1;
            while (d < self.depth) : (d += 1) {
                const f = self.frames[d as usize];
                const kid = inner_of(f.node).kids[f.index];
                self.frames[(d + 1) as usize] = .{ .node = kid, .index = count_of(kid) - 1 };
            }
        }
    };

    // 第一项 / 最后一项
    pub fn first(self: *const Self) Cursor {
        return self.edge(false);
    }

    pub fn last(self: *const Self) Cursor {
        return self.edge(true);
    }

    fn edge(self: *const Self, to_last: bool) Cursor {
        var c = Cursor{};
        var it = self.root;
        var d: usize = 0;
        while (it) |n| : (d += 1) {
            const k = if (to_last) count_of(n) - 1 else 0;
            c.frames[d] = .{ .node = n, .index = k };
            if (n.height == 0) {
                c.depth = d as i32;
                break;
            }
            it = inner_of(n).kids[k];
        }
        return c;
    }

    // 落在第一个 stop(前缀摘要) 为真的项上；before 收到这一项之前的前缀摘要。都不为真时游标无效（before 是全部）
    pub fn seek(self: *const Self, stop: Fn(*const T.Summary) bool, before: ?*T.Summary) Cursor {
        var c = Cursor{};
        var acc: T.Summary = .{};
        var it = self.root;
        var d: usize = 0;
        while (it) |n| : (d += 1) {
            const sums = sums_of(n);
            var k: usize = 0;
            while (k < sums.len) : (k += 1) {
                var e = acc;
                e.add(&sums[k]);
                if (stop(&e)) break;
                acc = e;
            }
            if (k == sums.len) break; // 都不为真
            c.frames[d] = .{ .node = n, .index = k };
            if (n.height == 0) {
                c.depth = d as i32;
                break;
            }
            it = inner_of(n).kids[k];
        }
        if (before != null) before.* = acc;
        return c;
    }

    // ------------------------------------------------------------ 就地改一个叶子（快路径）

    //*
    下降到第一个 stop 为真的项所在的叶子（都不为真就是最后一个叶子），plan(叶子之前的前缀摘要, 叶子的全部项) 给出要换的段；
    换完叶子仍然合规（非根叶子不少于半满、不超容量）才动手，路径上共享的结点先复制
    @return 没改（plan 给 null、换完不合规）是 false，调用方走切开拼接
    *//
    pub fn replace_in_leaf(self: *Self, a: mem.Allocator, stop: Fn(*const T.Summary) bool, plan: Fn(*const T.Summary, []const T.Item) ?LeafEdit) bool {
        const root = self.root;
        if (root == null) return false;
        var index: [max_depth]usize = undefined;
        var depth: usize = 0;
        var acc: T.Summary = .{}; // 结点 n 之前的前缀摘要
        var n = root;
        while (n.height > 0) : (depth += 1) {
            const inr = inner_of(n);
            var e_acc = acc;
            var k: usize = 0;
            while (k < count_of(n)) : (k += 1) {
                var e = e_acc;
                e.add(&inr.sums[k]);
                if (stop(&e)) break;
                e_acc = e;
            }
            if (k == count_of(n)) { // 都不为真：最后一个孩子
                k = count_of(n) - 1;
                e_acc = acc;
                for *s in inr.sums[0..k] { e_acc.add(s); }
            }
            acc = e_acc;
            index[depth] = k;
            n = inr.kids[k];
        }
        const l = leaf_of(n);
        const e = plan(&acc, l.items[0..count_of(n)]);
        if (e == null) return false;
        if (e.begin > e.end or e.end > count_of(n)) #panic("sum_tree: bad leaf edit");
        const count = count_of(n) - (e.end - e.begin) + e.with.len;
        if (count > leaf_cap or count < (if (depth == 0) 1 else leaf_min)) return false;
        // 动手：自顶向下让路径独占，再改叶子，自底向上更新摘要
        var path: [max_depth]*Node = undefined;
        const top = if (depth == 0) own_leaf(a, root) else &own_inner(a, root).head;
        self.root = top;
        path[0] = top;
        var d: usize = 0;
        while (d < depth) : (d += 1) {
            const slot = &inner_of(path[d]).kids[index[d]];
            slot.* = if (d + 1 == depth) own_leaf(a, slot.*) else &own_inner(a, slot.*).head;
            path[d + 1] = slot.*;
        }
        const lf = leaf_of(path[depth]);
        const old = count_of(path[depth]);
        const tail = old - e.end;
        const to = e.begin + e.with.len;
        if (to <= e.end) { // 尾巴往前挪还是往后挪
            mem.copy_forwards(lf.items[to .. to + tail], lf.items[e.end..old]);
            mem.copy_forwards(lf.sums[to .. to + tail], lf.sums[e.end..old]);
        } else {
            mem.copy_backwards(lf.items[to .. to + tail], lf.items[e.end..old]);
            mem.copy_backwards(lf.sums[to .. to + tail], lf.sums[e.end..old]);
        }
        for i in [0..e.with.len) {
            lf.items[e.begin + i] = e.with[i];
            lf.sums[e.begin + i] = T.summarize(&e.with[i]);
        }
        lf.head.count = count as u8;
        var up = depth;
        while (up > 0) {
            up -= 1;
            inner_of(path[up]).sums[index[up]] = node_summary(path[up + 1]);
        }
        self.total = node_summary(path[0]);
        return true;
    }

    // 检查结构（测试用）：叶子同深、非根结点过半、不超容量、摘要和孩子一致。eq(a, b) 比较两个摘要
    pub fn check(self: *const Self, eq: Fn(*const T.Summary, *const T.Summary) bool) bool {
        const r = self.root;
        if (r == null) return true;
        var leaf_depth: i32 = -1;
        var s: T.Summary = .{};
        if (!check_node(r, 0, true, &leaf_depth, &s, eq)) return false;
        return eq(&s, &self.total);
    }

    fn check_node(n: *Node, depth: i32, is_root: bool, leaf_depth: *i32, out: *T.Summary, eq: Fn(*const T.Summary, *const T.Summary) bool) bool {
        const lo: usize = if (is_root) (if (n.height > 0) 2 else 1) else minimum(n);
        if (count_of(n) > capacity(n) or count_of(n) < lo) return false;
        if (#atomic_load(&n.refs, .relaxed) == 0) return false;
        out.* = .{};
        if (n.height == 0) {
            if (leaf_depth.* >= 0 and leaf_depth.* != depth) return false;
            leaf_depth.* = depth;
            const l = leaf_of(n);
            for i in [0..count_of(n)) {
                const s = T.summarize(&l.items[i]);
                if (!eq(&s, &l.sums[i])) return false;
                out.add(&l.sums[i]);
            }
            return true;
        }
        const inr = inner_of(n);
        for i in [0..count_of(n)) {
            if (inr.kids[i].height + 1 != n.height) return false;
            var s: T.Summary = .{};
            if (!check_node(inr.kids[i], depth + 1, false, leaf_depth, &s, eq) or !eq(&s, &inr.sums[i])) return false;
            out.add(&inr.sums[i]);
        }
        return true;
    }

    // ------------------------------------------------------------ 结点：分配、引用计数、写时复制

    fn leaf_of(n: *Node) *Leaf {
        return n as *Leaf;
    }

    fn inner_of(n: *Node) *Inner {
        return n as *Inner;
    }

    fn count_of(n: *Node) usize {
        return n.count as usize;
    }

    fn sums_of(n: *Node) []T.Summary {
        if (n.height == 0) return leaf_of(n).sums[0..count_of(n)];
        return inner_of(n).sums[0..count_of(n)];
    }

    fn capacity(n: *Node) usize {
        return if (n.height > 0) fanout else leaf_cap;
    }

    fn minimum(n: *Node) usize {
        return if (n.height > 0) inner_min else leaf_min;
    }

    fn new_leaf(a: mem.Allocator) *Leaf {
        const l = mem.create(a, Leaf).!;
        l.head = .{ .refs = 1, .height = 0, .count = 0 };
        return l;
    }

    fn new_inner(a: mem.Allocator, h: u8) *Inner {
        const inr = mem.create(a, Inner).!;
        inr.head = .{ .refs = 1, .height = h, .count = 0 };
        return inr;
    }

    fn free_node(a: mem.Allocator, n: *Node) void {
        if (n.height == 0) mem.destroy(a, leaf_of(n)) else mem.destroy(a, inner_of(n));
    }

    fn retain(n: ?*Node) void {
        if (n != null) _ = #atomic_rmw(&n.refs, .add, 1, .relaxed);
    }

    fn release(a: mem.Allocator, n: ?*Node) void {
        const x = n;
        if (x == null) return;
        if (#atomic_rmw(&x.refs, .sub, 1, .acq_rel) != 1) return;
        if (x.height > 0) {
            for k in inner_of(x).kids[0..count_of(x)] { release(a, k); }
        }
        free_node(a, x);
    }

    fn unique(n: *Node) bool {
        return #atomic_load(&n.refs, .acquire) == 1;
    }

    // 独占的直接用；共享的复制一份（孩子加引用），放掉原来的那份引用
    fn own_leaf(a: mem.Allocator, n: *Node) *Node {
        if (unique(n)) return n;
        const src = leaf_of(n);
        const c = new_leaf(a);
        c.head.count = n.count;
        for i in [0..count_of(n)) {
            c.sums[i] = src.sums[i];
            c.items[i] = src.items[i];
        }
        release(a, n);
        return &c.head;
    }

    fn own_inner(a: mem.Allocator, n: *Node) *Inner {
        if (unique(n)) return inner_of(n);
        const src = inner_of(n);
        const c = new_inner(a, n.height);
        c.head.count = n.count;
        for i in [0..count_of(n)) {
            c.sums[i] = src.sums[i];
            c.kids[i] = src.kids[i];
            retain(src.kids[i]);
        }
        release(a, n);
        return c;
    }

    fn own(a: mem.Allocator, n: *Node) *Node {
        return if (n.height > 0) &own_inner(a, n).head else own_leaf(a, n);
    }

    fn node_summary(n: *Node) T.Summary {
        var s: T.Summary = .{};
        for *x in sums_of(n) { s.add(x); }
        return s;
    }

    fn push_kid(inr: *Inner, kid: *Node) void {
        const k = count_of(&inr.head);
        inr.sums[k] = node_summary(kid);
        inr.kids[k] = kid;
        inr.head.count += 1;
    }

    // 同高的两个独占结点之间搬“槽”（叶子是项 + 摘要，内部结点是孩子 + 摘要；引用随指针转移）。
    // 同一个结点里往后挪（腾出前面）时 back 是 true：从后往前拷；别的从前往后
    fn move_slots(dst: *Node, dst_at: usize, src: *Node, src_at: usize, n: usize, back: bool) void {
        if (dst.height > 0) {
            const d = inner_of(dst);
            const s = inner_of(src);
            move(d.sums[dst_at .. dst_at + n], s.sums[src_at .. src_at + n], back);
            move(d.kids[dst_at .. dst_at + n], s.kids[src_at .. src_at + n], back);
        } else {
            const d = leaf_of(dst);
            const s = leaf_of(src);
            move(d.sums[dst_at .. dst_at + n], s.sums[src_at .. src_at + n], back);
            move(d.items[dst_at .. dst_at + n], s.items[src_at .. src_at + n], back);
        }
    }

    // 同高的两个结点（各持有一份引用）：放得下就合成一个；有一个不到半满就匀开；否则原样
    fn merge_nodes(a: mem.Allocator, l0: *Node, r0: *Node) Pair {
        const cap = capacity(l0);
        const lc = count_of(l0);
        const rc = count_of(r0);
        if (lc + rc <= cap) {
            const l = own(a, l0);
            const r = own(a, r0);
            move_slots(l, lc, r, 0, rc, false);
            l.count = (lc + rc) as u8;
            r.count = 0; // 孩子的引用已经搬给 l
            free_node(a, r);
            return .{ .a = l, .b = null };
        }
        if (lc >= minimum(l0) and rc >= minimum(l0)) return .{ .a = l0, .b = r0 };
        const l = own(a, l0);
        const r = own(a, r0);
        const left = (lc + rc) / 2;
        if (lc > left) { // l 的尾巴挪到 r 前面
            const n = lc - left;
            move_slots(r, n, r, 0, rc, true);
            move_slots(r, 0, l, left, n, false);
        } else { // r 的开头挪到 l 后面
            const n = left - lc;
            move_slots(l, lc, r, 0, n, false);
            move_slots(r, 0, r, n, rc - n, false);
        }
        r.count = (lc + rc - left) as u8;
        l.count = left as u8;
        return .{ .a = l, .b = r };
    }

    // 在独占的内部结点 in 的 at 处插一个孩子；满了就分成两半
    fn insert_kid(a: mem.Allocator, inr: *Inner, at: usize, kid: *Node) Pair {
        const cnt = count_of(&inr.head);
        if (cnt < fanout) {
            mem.copy_backwards(inr.sums[at + 1 .. cnt + 1], inr.sums[at..cnt]);
            mem.copy_backwards(inr.kids[at + 1 .. cnt + 1], inr.kids[at..cnt]);
            inr.sums[at] = node_summary(kid);
            inr.kids[at] = kid;
            inr.head.count += 1;
            return .{ .a = &inr.head, .b = null };
        }
        // 满了：分成两半，左边 left 个、右边 fanout + 1 - left 个；新的孩子落在哪半就往哪半插（不经临时的数组）
        const left = (fanout + 1) / 2;
        const r = new_inner(a, inr.head.height);
        if (at < left) { // 在左半：右半是原来的 [left - 1, fanout)，左半剩下的里面插
            move_slots(&r.head, 0, &inr.head, left - 1, fanout + 1 - left, false);
            mem.copy_backwards(inr.sums[at + 1 .. left], inr.sums[at .. left - 1]);
            mem.copy_backwards(inr.kids[at + 1 .. left], inr.kids[at .. left - 1]);
            inr.sums[at] = node_summary(kid);
            inr.kids[at] = kid;
        } else { // 在右半：右半是原来的 [left, at)、新的、原来的 [at, fanout)
            const k = at - left;
            move_slots(&r.head, 0, &inr.head, left, k, false);
            r.sums[k] = node_summary(kid);
            r.kids[k] = kid;
            move_slots(&r.head, k + 1, &inr.head, at, fanout - at, false);
        }
        inr.head.count = left as u8;
        r.head.count = (fanout + 1 - left) as u8;
        return .{ .a = &inr.head, .b = &r.head };
    }

    // l 不比 r 矮：把 r 挂到 l 的右脊上同高的地方；结果和 l 同高（可能分成两个）
    fn push_right(a: mem.Allocator, l: *Node, r: *Node) Pair {
        if (l.height == r.height) return merge_nodes(a, l, r);
        const inr = own_inner(a, l);
        const last = count_of(&inr.head) - 1;
        const p = push_right(a, inr.kids[last], r);
        inr.kids[last] = p.a.!;
        inr.sums[last] = node_summary(p.a.!);
        if (p.b) |b| return insert_kid(a, inr, last + 1, b);
        return .{ .a = &inr.head, .b = null };
    }

    // r 比 l 高：把 l 挂到 r 的左脊上同高的地方
    fn push_left(a: mem.Allocator, l: *Node, r: *Node) Pair {
        if (l.height == r.height) return merge_nodes(a, l, r);
        const inr = own_inner(a, r);
        const p = push_left(a, l, inr.kids[0]);
        inr.kids[0] = p.a.!;
        inr.sums[0] = node_summary(p.a.!);
        if (p.b) |b| return insert_kid(a, inr, 1, b);
        return .{ .a = &inr.head, .b = null };
    }

    // 两棵树的根（都可空，各持有一份引用）拼起来，返回新根
    fn join_nodes(a: mem.Allocator, l0: ?*Node, r0: ?*Node) ?*Node {
        const l = l0;
        if (l == null) return r0;
        const r = r0;
        if (r == null) return l0;
        const p = if (l.height >= r.height) push_right(a, l, r) else push_left(a, l, r);
        const pa = p.a.!;
        const pb = p.b;
        if (pb == null) return collapse(a, pa);
        const root = new_inner(a, pa.height + 1);
        push_kid(root, pa);
        push_kid(root, pb);
        return &root.head;
    }

    // 只有一个孩子的内部根换成那个孩子
    fn collapse(a: mem.Allocator, n0: *Node) *Node {
        var n = n0;
        while (n.height > 0 and n.count == 1) {
            const kid = inner_of(n).kids[0];
            if (unique(n)) {
                n.count = 0;
                free_node(a, n);
            } else {
                retain(kid);
                release(a, n);
            }
            n = kid;
        }
        return n;
    }

    // 内部结点 n（独占）里 [lo, hi) 的孩子做成一棵树的根：0 个是空，1 个就是那个孩子，否则新的内部结点（可以不满：它是根）
    fn take_kids(a: mem.Allocator, n: *Inner, lo: usize, hi: usize) ?*Node {
        if (lo == hi) return null;
        if (hi - lo == 1) return n.kids[lo];
        const inr = new_inner(a, n.head.height);
        for i in [lo..hi) {
            inr.sums[i - lo] = n.sums[i];
            inr.kids[i - lo] = n.kids[i];
        }
        inr.head.count = (hi - lo) as u8;
        return &inr.head;
    }

    fn split_node(a: mem.Allocator, n: *Node, acc: *T.Summary, goes_left: Fn(*const T.Summary) bool) Pair {
        const sums = sums_of(n);
        var k: usize = 0;
        while (k < sums.len) : (k += 1) {
            var e = acc.*;
            e.add(&sums[k]);
            if (!goes_left(&e)) break;
            acc.* = e;
        }
        if (k == sums.len) return .{ .a = n, .b = null };
        if (n.height == 0) {
            if (k == 0) return .{ .a = null, .b = n };
            const l = own_leaf(a, n);
            const r = new_leaf(a);
            const cnt = count_of(l);
            move_slots(&r.head, 0, l, k, cnt - k, false);
            r.head.count = (cnt - k) as u8;
            l.count = k as u8;
            return .{ .a = l, .b = &r.head };
        }
        const inr = own_inner(a, n);
        const left = take_kids(a, inr, 0, k);
        const right = take_kids(a, inr, k + 1, count_of(&inr.head));
        const mid = inr.kids[k];
        inr.head.count = 0; // 孩子的引用都已转交
        free_node(a, &inr.head);
        const c = split_node(a, mid, acc, goes_left);
        return .{ .a = join_nodes(a, left, c.a), .b = join_nodes(a, c.b, right) };
    }
};

// 一串搬到另一串（可以重叠）：back 时从后往前
fn move(dst: []$X, src: []const X, back: bool) void {
    if (back) mem.copy_backwards(dst, src) else mem.copy_forwards(dst, src);
}
