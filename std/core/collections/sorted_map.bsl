//*
照键排好的表（docs/std.md 第 5 节）：B 树，同 Rust 的 BTreeMap、C++ 的 std::map、Java 的 TreeMap。要按次序走、要“第一个 / 最后一个”、
要“最近的那个”、要一段区间时用它；只按键找的用 HashMap（快两三倍）。键的先后照 sort.order_of：整数、字符串（按字节）、元组……
全 0（.{}）就是空的；要分配的方法收分配器。只给一个线程用；一边遍历一边增删 debug 档会 panic。SortedSet(K) 是只有键的。

    var temps: SortedMap(i64, f64) = .{};             // 时刻 → 温度
    // 用完后调用 temps.deinit(a)
    temps.put(a, 1000, 21.5);
    for e in temps { e.key; e.value; }                // 从小到大；for t, *v in temps 也行
    for e in temps.range(1000, 2000) { … }            // 键在 [1000, 2000) 里的；一头写 null 是不限
    for e in temps.range(null, null).backward() { … } // 从大到小
    if (temps.at_or_before(1500)) |e| …               // 1500 时读到的是哪一个
    while (temps.pop_first()) |e| …                   // 从最小的开始拿掉
    temps.nth(99)                                     // 排第 100 的那项（第一项是 0）；temps.rank(1500) 是比 1500 小的有几个

一个节点最多 11 项、最少 5 项（根除外），满了一分为二、把中间那项交给上一层；拿掉以后不够了问旁边的借，借不到就并起来。
每个节点记着上一层是谁、自己是第几个孩子：遍历不用栈，给出去的位置就是“哪个节点的第几项”。
有孩子的还记着底下一共几项：按名次取、问名次一层层往下就行，不用从头数（2027-01-01 加的；增删时顺着往上各改一个数，放慢约 5%、拿慢 7% 左右）。
*//

import std.core.mem;
import .hash_map.{Entry, Nothing};
import .list.{Looked, look};
import .sort.{order_of};
import builtin;

const most = 11; // 奇数：满了的一分为二，两边正好各是最少的那么多
const least = most / 2;
const tallest = 32; // 6 的 32 次方项，用不完

// 一个节点；不是叶子的外面包着 Inner，多一排孩子
fn Node(K: type, V: type) type {
    return struct {
        up: ?*Self,
        at: u16, // 是 up 的第几个孩子
        len: u16,
        leaf: bool,
        items: [most]Entry(K, V),
    };
}

fn Inner(K: type, V: type) type {
    // 孩子紧跟在节点后面：调试器照这个走（std/diag/debugger/containers.bsl）。total：连自己带底下一共几项
    return struct { node: Node(K, V), kids: [most + 1]*Node(K, V), total: usize };
}

// 树里的一处：第几项，或者（at == len）这个节点的末尾
fn Place(K: type, V: type) type {
    return struct { node: *Node(K, V), at: usize };
}

pub const SortedMap(K: type, V: type) = struct {
    /// 键、值是什么类型（同 HashMap）
    pub const Key = K;
    pub const Value = V;

    root: ?*Node(K, V) = null,
    count: usize = 0,
    version: u32 = 0, // 增删一次加一（遍历时查）

    pub fn deinit(self: *Self, a: mem.Allocator) void {
        if (self.root) |r| free_tree(a, r);
        self.* = .{};
    }

    pub fn len(self: *const Self) usize {
        return self.count;
    }

    pub fn is_empty(self: *const Self) bool {
        return self.count == 0;
    }

    /// 键对应的值（拷一份；有 deinit 的值不给拷，用 get_ptr）；没有是 null
    pub fn get(self: *const Self, k: K) ?V {
        if (comptime #has_method(V, "deinit"))
            #compile_error($"SortedMap.get gives a copy, and {#type_name(V)} has a 'deinit' (the copy still belongs to the container): use get_ptr");
        const p = self.find(k) ?? return null;
        return p.node.items[p.at].value;
    }

    /// 键对应的值的指针（能改）；没有是 null。增删以后不能再用
    pub fn get_ptr(self: *const Self, k: K) ?*V {
        const p = self.find(k) ?? return null;
        return &p.node.items[p.at].value;
    }

    pub fn contains(self: *const Self, k: K) bool {
        return self.find(k) != null;
    }

    /// 放进去；已经有这个键就换掉值（分配失败停下，要接住用 try_put）
    @keeps
    pub fn put(self: *Self, a: mem.Allocator, k: K, v: V) void {
        self.try_put(a, k, v) catch mem.out_of_memory();
    }

    pub fn try_put(self: *Self, a: mem.Allocator, k: K, v: V) !void {
        const p = self.seek(k);
        if (p) |x| if (x.found) {
            x.place.node.items[x.place.at].value = v;
            return;
        };
        _ = try self.insert(a, if (p) |x| x.place else null, .{ .key = k, .value = v });
    }

    /// 键对应的值的指针；没有就先放进 v。只找一遍：m.get_or_put(a, k, 0).* += 1。增删以后指针不能再用
    @keeps
    pub fn get_or_put(self: *Self, a: mem.Allocator, k: K, v: V) *V {
        return self.try_get_or_put(a, k, v) catch mem.out_of_memory();
    }

    pub fn try_get_or_put(self: *Self, a: mem.Allocator, k: K, v: V) !*V {
        const p = self.seek(k);
        if (p) |x| if (x.found) return &x.place.node.items[x.place.at].value;
        const at = try self.insert(a, if (p) |x| x.place else null, .{ .key = k, .value = v });
        return &at.node.items[at.at].value;
    }

    /// 拿掉键，返回它的值；没有是 null
    @discardable
    pub fn remove(self: *Self, a: mem.Allocator, k: K) ?V {
        const e = self.remove_entry(a, k) ?? return null;
        return e.value;
    }

    /// 拿掉键，返回表里存的键和值（键是表自己的一份时用它放掉）；没有是 null
    @also_called("fetch_remove", "remove_fetch")
    @discardable
    pub fn remove_entry(self: *Self, a: mem.Allocator, k: K) ?Entry(K, V) {
        return self.take_out(a, self.find(k) ?? return null);
    }

    /// 最小的一项；空的是 null。给的指针能改值，别改键
    @also_called("min", "front", "first_entry", "first_key_value", "peek")
    pub fn first(self: *const Self) ?*Entry(K, V) {
        if (self.count == 0) return null;
        const n = leftmost(self.root.!);
        return &n.items[0];
    }

    /// 最大的一项；空的是 null
    @also_called("max", "back", "last_entry", "last_key_value")
    pub fn last(self: *const Self) ?*Entry(K, V) {
        if (self.count == 0) return null;
        const n = rightmost(self.root.!);
        return &n.items[n.len - 1];
    }

    /// 拿掉最小的一项；空的是 null
    @also_called("poll_first_entry", "pop_min", "pop_front")
    pub fn pop_first(self: *Self, a: mem.Allocator) ?Entry(K, V) {
        if (self.count == 0) return null;
        return self.take_out(a, .{ .node = leftmost(self.root.!), .at = 0 });
    }

    /// 拿掉最大的一项；空的是 null
    @also_called("poll_last_entry", "pop_max", "pop_back")
    pub fn pop_last(self: *Self, a: mem.Allocator) ?Entry(K, V) {
        if (self.count == 0) return null;
        const n = rightmost(self.root.!);
        return self.take_out(a, .{ .node = n, .at = n.len - 1 });
    }

    /// 键 <= k 的里面最大的一项（这个时刻正生效的是哪一条）；没有是 null
    @also_called("floor", "floor_entry", "floor_key")
    pub fn at_or_before(self: *const Self, k: K) ?*Entry(K, V) {
        return item(back(self.bound(k, true)));
    }

    /// 键 >= k 的里面最小的一项；没有是 null
    @also_called("ceiling", "ceil", "ceiling_entry", "ceiling_key", "lower_bound")
    pub fn at_or_after(self: *const Self, k: K) ?*Entry(K, V) {
        return item(settle(self.bound(k, false)));
    }

    /// 键 < k 的里面最大的一项；没有是 null
    @also_called("lower", "lower_entry", "lower_key", "prev")
    pub fn before(self: *const Self, k: K) ?*Entry(K, V) {
        return item(back(self.bound(k, false)));
    }

    /// 键 > k 的里面最小的一项；没有是 null
    @also_called("higher", "higher_entry", "higher_key", "upper_bound", "next_after")
    pub fn after(self: *const Self, k: K) ?*Entry(K, V) {
        return item(settle(self.bound(k, true)));
    }

    /// 从小到大排第 i 的那项，第一项是 0；没有这么多项是 null。中位数 m.nth(m.len() / 2)，第三页从 m.nth(40) 起
    @also_called("select", "get_by_index", "element_at", "at_index", "get_index", "kth", "find_by_order", "peekitem")
    pub fn nth(self: *const Self, i: usize) ?*Entry(K, V) {
        if (i >= self.count) return null;
        var n = self.root.!;
        var left = i;
        while (!n.leaf) {
            var at: usize = 0;
            while (true) : (at += 1) { // 第 at 个孩子底下的、第 at 项、下一个孩子……
                const below = total_of(kids(n)[at]);
                if (left < below) break;
                left -= below;
                if (left == 0) return &n.items[at];
                left -= 1;
            }
            n = kids(n)[at];
        }
        return &n.items[left];
    }

    /// 键比 k 小的有几项，也就是 k（在不在里面都行）从小到大排第几：排行榜的名次、分数在百分之几、[from, to) 里有几项
    /// 是 m.rank(to) - m.rank(from)
    @also_called(
        "index_of_key", "order_of_key", "bisect_left", "bisect", "zrank", "position", "count_less", "head_count"
    )
    pub fn rank(self: *const Self, k: K) usize {
        var n = self.root ?? return 0;
        var less: usize = 0;
        while (true) {
            var i: usize = 0;
            var same = false;
            while (i < n.len) : (i += 1) {
                const o = order_of(K, k, n.items[i].key);
                if (o <= 0) { same = o == 0; break; }
            }
            less += i;
            if (n.leaf) return less;
            for j in [0..i) { less += total_of(kids(n)[j]); }
            if (same) return less + total_of(kids(n)[i]);
            n = kids(n)[i];
        }
    }

    /// 从小到大走一遍；遍历时增删会 panic
    pub fn iter(self: *const Self) SortedIter(K, V) {
        return self.range(null, null);
    }

    /// 键在 [from, to) 里的，从小到大；一头写 null 是不限。从大到小接着 .backward()
    @also_called("between", "sub_map", "head_map", "tail_map", "scan")
    pub fn range(self: *const Self, from: ?K, to: ?K) SortedIter(K, V) {
        var it = SortedIter(K, V){ .map = self, .version = self.version, .next_at = null, .last_at = null };
        if (self.count == 0) return it;
        const start = if (from) |k| settle(self.bound(k, false)) else .{ .node = leftmost(self.root.!), .at = 0 };
        const end = if (to) |k| back(self.bound(k, false)) else back(.{ .node = self.root.!, .at = self.root.!.len });
        const s = start ?? return it;
        const e = end ?? return it;
        if (order_of(K, s.node.items[s.at].key, e.node.items[e.at].key) > 0) return it; // 一项也没有
        it.next_at = s;
        it.last_at = e;
        return it;
    }

    /// 清空，节点都放掉
    pub fn clear(self: *Self, a: mem.Allocator) void {
        if (self.root) |r| free_tree(a, r);
        self.* = .{ .version = self.version +% 1 };
    }

    /// 只留 keep 说要的：m.retain(a, |k, v| => v.used)。键、值是表自己的一份时，在 keep 里放掉不要的那份再给 false；
    /// 值有 deinit 的给的是指针（同 HashMap.retain）
    @also_called("filter_in_place", "keep_if")
    pub fn retain(self: *Self, a: mem.Allocator, keep: Fn(K, Looked(V)) bool) void {
        var p = if (self.count == 0) null else settle(.{ .node = leftmost(self.root.!), .at = 0 });
        while (p) |x| {
            const e = &x.node.items[x.at];
            const k = e.key;
            if (keep(k, look(&e.value))) {
                p = after_place(x);
                continue;
            }
            const next = if (after_place(x)) |n| n.node.items[n.at].key else {
                _ = self.take_out(a, x);
                return;
            };
            _ = self.take_out(a, x);
            p = self.find(next);
        }
    }

    /// 每一项抄成一个切片，从小到大，从 a 分配
    pub fn to_slice(self: *const Self, a: mem.Allocator) []Entry(K, V) {
        const out = mem.alloc(a, Entry(K, V), self.count);
        var i: usize = 0;
        for e in self.* {
            out[i] = e.*;
            i += 1;
        }
        return out;
    }

    /// 键抄成一个切片，从小到大，从 a 分配
    pub fn keys(self: *const Self, a: mem.Allocator) []K {
        const out = mem.alloc(a, K, self.count);
        var i: usize = 0;
        for e in self.* {
            out[i] = e.key;
            i += 1;
        }
        return out;
    }

    /// 值抄成一个切片，照键的次序，从 a 分配
    pub fn values(self: *const Self, a: mem.Allocator) []V {
        const out = mem.alloc(a, V, self.count);
        var i: usize = 0;
        for e in self.* {
            out[i] = e.value;
            i += 1;
        }
        return out;
    }

    /// 拷一份，从 a 分配。键、值按值拷：键是字符串时两份指着同样的字
    @also_called("copy", "duplicate", "dupe")
    pub fn clone(self: *const Self, a: mem.Allocator) Self {
        return .{ .root = if (self.root) |r| copy_tree(a, r) else null, .count = self.count };
    }

    /// other 里的都放进来；键一样的换成 other 的值
    @also_called("merge", "update", "extend", "add_all", "insert_all")
    pub fn put_all(self: *Self, a: mem.Allocator, other: *const Self) void {
        for e in other.* { self.put(a, e.key, e.value); }
    }

    // ------------------------------------------------------------ 树

    const N = Node(K, V);
    const P = Place(K, V);
    const Sought = struct { place: P, found: bool };

    // k 在哪；没有时是该放进去的那个叶子里的位置。空树是 null
    fn seek(self: *const Self, k: K) ?Sought {
        var n = self.root ?? return null;
        while (true) {
            var i: usize = 0;
            while (i < n.len) : (i += 1) {
                const o = order_of(K, k, n.items[i].key);
                if (o > 0) continue;
                if (o == 0) return .{ .place = .{ .node = n, .at = i }, .found = true };
                break;
            }
            if (n.leaf) return .{ .place = .{ .node = n, .at = i }, .found = false };
            n = kids(n)[i];
        }
    }

    fn find(self: *const Self, k: K) ?P {
        const s = self.seek(k) ?? return null;
        return if (s.found) s.place else null;
    }

    // 叶子里（或者正好对上时在中间）第一个 >= k 的位置；past 是第一个 > k 的。可能是叶子的末尾
    fn bound(self: *const Self, k: K, past: bool) ?P {
        var n = self.root ?? return null;
        while (true) {
            var i: usize = 0;
            while (i < n.len) : (i += 1) {
                const o = order_of(K, k, n.items[i].key);
                if (o > 0 or past and o == 0) continue;
                if (o == 0) return .{ .node = n, .at = i };
                break;
            }
            if (n.leaf) return .{ .node = n, .at = i };
            n = kids(n)[i];
        }
    }

    // 位置在节点末尾的：下一项在上面
    fn settle(p: ?P) ?P {
        var x = p ?? return null;
        while (x.at == x.node.len) x = .{ .at = x.node.at, .node = x.node.up ?? return null };
        return x;
    }

    // 前面一项
    fn back(p: ?P) ?P {
        var x = p ?? return null;
        if (!x.node.leaf) {
            const n = rightmost(kids(x.node)[x.at]);
            return .{ .node = n, .at = n.len - 1 };
        }
        while (x.at == 0) x = .{ .at = x.node.at, .node = x.node.up ?? return null };
        return .{ .node = x.node, .at = x.at - 1 };
    }

    // 后面一项
    fn after_place(x: P) ?P {
        if (!x.node.leaf) return .{ .node = leftmost(kids(x.node)[x.at + 1]), .at = 0 };
        return settle(.{ .node = x.node, .at = x.at + 1 });
    }

    fn item(p: ?P) ?*Entry(K, V) {
        const x = p ?? return null;
        return &x.node.items[x.at];
    }

    fn leftmost(from: *N) *N {
        var n = from;
        while (!n.leaf) n = kids(n)[0];
        return n;
    }

    fn rightmost(from: *N) *N {
        var n = from;
        while (!n.leaf) n = kids(n)[n.len];
        return n;
    }

    // 放进叶子的 at 处；返回落在哪。要几个新节点先都分配好，分配失败时树一点没动
    fn insert(self: *Self, a: mem.Allocator, at: ?P, e: Entry(K, V)) !P {
        const p = at ?? {
            const n = try make(a, true);
            n.items[0] = e;
            n.len = 1;
            self.root = n;
            self.count = 1;
            self.version +%= 1;
            return .{ .node = n, .at = 0 };
        };
        var spare: [tallest]*N = undefined;
        var have: usize = 0;
        errdefer { for n in spare[0..have] { drop(a, n); } }
        var up: ?*N = p.node;
        while (up) |n| {
            if (n.len < most) break;
            spare[have] = try make(a, n.leaf);
            have += 1;
            up = n.up;
        }
        if (up == null) { // 根也满了：长高一层
            spare[have] = try make(a, false);
            have += 1;
        }
        self.count += 1;
        self.version +%= 1;
        grow(p.node, 1);
        var landed: ?P = null;
        var n = p.node;
        var i = p.at;
        var x = e;
        var right: ?*N = null; // 下面分出来的那一半，放在 x 右边
        var used: usize = 0;
        while (true) {
            if (n.len < most) {
                place_in(n, i, x, right);
                return landed ?? P{ .node = n, .at = i };
            }
            // 一分为二：前 least 项留下，中间的交上去，后 least 项归 half。新的一项先看该在哪边
            const half = spare[used];
            used += 1;
            const cut: usize = if (i <= least) least - 1 else least; // 放进新的那项以前从哪里切
            const middle = if (i == least) x else n.items[cut];
            const from = if (i == least) least else cut + 1; // half 从 n 的第几项起
            half.len = (n.len - from) as u16;
            for j in [0..half.len) { half.items[j] = n.items[from + j]; }
            if (!n.leaf) {
                if (i == least) adopt(half, 0, right.!) else adopt(half, 0, kids(n)[from]);
                for j in [0..half.len) { adopt(half, j + 1, kids(n)[from + j + 1]); }
            }
            n.len = if (i == least) least as u16 else cut as u16;
            if (i < least) {
                place_in(n, i, x, right);
                if (landed == null) landed = P{ .node = n, .at = i };
            } else if (i > least) {
                place_in(half, i - from, x, right);
                if (landed == null) landed = P{ .node = half, .at = i - from };
            }
            if (!n.leaf) { // 一共几项：新的那一半数一遍，剩下的是减出来的（中间那项交上去了）
                const whole = &(half as *Inner(K, V)).total;
                whole.* = half.len;
                for j in [0 .. half.len as usize + 1) { whole.* += total_of(kids(half)[j]); }
                (n as *Inner(K, V)).total -= whole.* + 1;
            }
            x = middle;
            right = half;
            if (n.up) |u| { // 新的那项正好是中间的（landed 还空着）：落在上面哪一层
                i = n.at;
                n = u;
                continue;
            }
            const top = spare[used];
            top.items[0] = x;
            top.len = 1;
            (top as *Inner(K, V)).total = self.count;
            adopt(top, 0, n);
            adopt(top, 1, half);
            self.root = top;
            return landed ?? P{ .node = top, .at = 0 };
        }
    }

    // 节点有空：x 放在第 i 项，right 是它右边的孩子
    fn place_in(n: *N, i: usize, x: Entry(K, V), right: ?*N) void {
        var j: usize = n.len;
        while (j > i) : (j -= 1) n.items[j] = n.items[j - 1];
        n.items[i] = x;
        if (right) |r| {
            j = n.len as usize + 1;
            while (j > i + 1) : (j -= 1) adopt(n, j, kids(n)[j - 1]);
            adopt(n, i + 1, r);
        }
        n.len += 1;
    }

    fn adopt(n: *N, i: usize, kid: *N) void {
        kids(n)[i] = kid;
        kid.up = n;
        kid.at = i as u16;
    }

    fn take_out(self: *Self, a: mem.Allocator, p: P) Entry(K, V) {
        self.count -= 1;
        self.version +%= 1;
        const e = p.node.items[p.at];
        var n = p.node;
        if (n.leaf) {
            for j in [p.at + 1 .. n.len) { n.items[j - 1] = n.items[j]; }
        } else { // 中间的：拿前面一项（一定在叶子的末尾）来顶
            n = rightmost(kids(n)[p.at]);
            p.node.items[p.at] = n.items[n.len - 1];
        }
        n.len -= 1;
        grow(n, -1);
        while (n.len < least) {
            const u = n.up ?? {
                if (n.len > 0) return e;
                self.root = if (n.leaf) null else kids(n)[0]; // 根空了：矮一层
                if (self.root) |r| r.up = null;
                drop(a, n);
                return e;
            };
            const i: usize = n.at;
            if (i > 0 and kids(u)[i - 1].len > least) { // 左边的有富余：经上一层借一项
                const l = kids(u)[i - 1];
                l.len -= 1;
                if (!n.leaf) lend(l, n, kids(l)[l.len as usize + 1]);
                place_first(n, u.items[i - 1], if (n.leaf) null else kids(l)[l.len as usize + 1]);
                u.items[i - 1] = l.items[l.len];
                return e;
            }
            if (i < u.len and kids(u)[i + 1].len > least) {
                const r = kids(u)[i + 1];
                n.items[n.len] = u.items[i];
                n.len += 1;
                if (!n.leaf) { lend(r, n, kids(r)[0]); adopt(n, n.len, kids(r)[0]); }
                u.items[i] = r.items[0];
                for j in [1..r.len) { r.items[j - 1] = r.items[j]; }
                if (!r.leaf) for j in [1 .. r.len as usize + 1) { adopt(r, j - 1, kids(r)[j]); }
                r.len -= 1;
                return e;
            }
            merge(a, u, if (i > 0) i - 1 else i);
            n = u;
        }
        return e;
    }

    fn place_first(n: *N, x: Entry(K, V), kid: ?*N) void {
        var j: usize = n.len;
        while (j > 0) : (j -= 1) n.items[j] = n.items[j - 1];
        n.items[0] = x;
        if (kid) |k| {
            j = n.len as usize + 1;
            while (j > 0) : (j -= 1) adopt(n, j, kids(n)[j - 1]);
            adopt(n, 0, k);
        }
        n.len += 1;
    }

    // 连自己带底下一共几项
    fn total_of(n: *const N) usize {
        return if (n.leaf) n.len else (n as *const Inner(K, V)).total;
    }

    // 叶子 n 多了（少了）一项：上面每一层的总数跟着变
    fn grow(n: *N, by: isize) void {
        var up = n.up;
        while (up) |u| { (u as *Inner(K, V)).total +%= #bit_cast(usize, by); up = u.up; }
    }

    // from 把一项和孩子 kid 让给旁边的 to（经上一层换了一项，数目不变）
    fn lend(from: *N, to: *N, kid: *const N) void {
        const n = total_of(kid) + 1;
        (from as *Inner(K, V)).total -= n;
        (to as *Inner(K, V)).total += n;
    }

    // u 的第 i 个孩子、第 i 项、第 i + 1 个孩子并成一个
    fn merge(a: mem.Allocator, u: *N, i: usize) void {
        const l = kids(u)[i];
        const r = kids(u)[i + 1];
        const base = l.len as usize + 1;
        l.items[base - 1] = u.items[i];
        for j in [0..r.len) { l.items[base + j] = r.items[j]; }
        if (!l.leaf) {
            (l as *Inner(K, V)).total += (r as *Inner(K, V)).total + 1;
            for j in [0 .. r.len as usize + 1) { adopt(l, base + j, kids(r)[j]); }
        }
        l.len = (base + r.len) as u16;
        for j in [i + 1 .. u.len) {
            u.items[j - 1] = u.items[j];
            adopt(u, j, kids(u)[j + 1]);
        }
        u.len -= 1;
        drop(a, r);
    }

    fn make(a: mem.Allocator, leaf: bool) !*N {
        const n = if (leaf) try mem.try_create(a, N) else &(try mem.try_create(a, Inner(K, V))).node;
        n.up = null;
        n.at = 0;
        n.len = 0;
        n.leaf = leaf;
        return n;
    }

    fn drop(a: mem.Allocator, n: *N) void {
        if (n.leaf) mem.destroy(a, n) else mem.destroy(a, n as *Inner(K, V));
    }

    // 不是叶子的那一排孩子
    fn kids(n: *N) [*]*N {
        return &(n as *Inner(K, V)).kids;
    }

    fn free_tree(a: mem.Allocator, n: *N) void {
        if (!n.leaf) for i in [0 .. n.len as usize + 1) { free_tree(a, kids(n)[i]); }
        drop(a, n);
    }

    fn copy_tree(a: mem.Allocator, n: *N) *N {
        const to = make(a, n.leaf) catch mem.out_of_memory();
        to.len = n.len;
        for i in [0..n.len) { to.items[i] = n.items[i]; }
        if (!n.leaf) {
            (to as *Inner(K, V)).total = (n as *Inner(K, V)).total;
            for i in [0 .. n.len as usize + 1) { adopt(to, i, copy_tree(a, kids(n)[i])); }
        }
        return to;
    }
};

/// 一段，从小到大；两头都能取
pub const SortedIter(K: type, V: type) = struct {
    map: *const SortedMap(K, V),
    version: u32,
    next_at: ?Place(K, V), // 下一个给的；完了是 null
    last_at: ?Place(K, V), // 最后一个

    /// 下一个（键别改）；完了是 null
    pub fn next(self: *Self) ?*Entry(K, V) {
        const p = self.next_at ?? return null;
        self.check();
        self.next_at = if (self.at_end()) null else SortedMap(K, V).after_place(p);
        return &p.node.items[p.at];
    }

    /// 从后面取一个
    pub fn next_back(self: *Self) ?*Entry(K, V) {
        if (self.next_at == null) return null;
        self.check();
        const p = self.last_at.!;
        if (self.at_end()) self.next_at = null else self.last_at = SortedMap(K, V).back(p);
        return &p.node.items[p.at];
    }

    /// 同一段，从大到小
    @also_called("reversed", "rev", "reverse", "descending", "desc")
    pub fn backward(self: Self) SortedBack(K, V) {
        return .{ .inner = self };
    }

    fn at_end(self: *const Self) bool {
        const x = self.next_at.!;
        const y = self.last_at.!;
        return x.node == y.node and x.at == y.at;
    }

    fn check(self: *const Self) void {
        if (builtin.mode == .debug) if (self.version != self.map.version) #panic("the map changed while iterating it");
    }
};

pub const SortedBack(K: type, V: type) = struct {
    inner: SortedIter(K, V),

    pub fn next(self: *Self) ?*Entry(K, V) {
        return self.inner.next_back();
    }
};

/// 照次序排好的集合：只有键的 SortedMap
pub const SortedSet(K: type) = struct {
    map: SortedMap(K, Nothing) = .{},

    pub fn deinit(self: *Self, a: mem.Allocator) void {
        self.map.deinit(a);
    }

    pub fn len(self: *const Self) usize {
        return self.map.count;
    }

    pub fn is_empty(self: *const Self) bool {
        return self.map.count == 0;
    }

    pub fn contains(self: *const Self, k: K) bool {
        return self.map.contains(k);
    }

    /// 放进去；是新放的给 true，本来就有是 false（同 Set；分配失败停下，要接住用 try_put）
    @also_called("add", "insert", "append", "push", "add_if_absent")
    @discardable
    @keeps
    pub fn put(self: *Self, a: mem.Allocator, k: K) bool {
        return self.try_put(a, k) catch mem.out_of_memory();
    }

    pub fn try_put(self: *Self, a: mem.Allocator, k: K) !bool {
        const before_len = self.map.count;
        _ = try self.map.try_get_or_put(a, k, .{});
        return self.map.count != before_len;
    }

    /// 拿掉；返回原来有没有
    @discardable
    pub fn remove(self: *Self, a: mem.Allocator, k: K) bool {
        return self.map.remove_entry(a, k) != null;
    }

    /// 拿掉，返回集合里存的那个键（键是集合自己的一份时用它放掉）；没有是 null
    pub fn take(self: *Self, a: mem.Allocator, k: K) ?K {
        return key_of(self.map.remove_entry(a, k));
    }

    /// 最小的；空的是 null
    @also_called("min", "front")
    pub fn first(self: *const Self) ?K {
        return looked_at(self.map.first());
    }

    /// 最大的；空的是 null
    @also_called("max", "back")
    pub fn last(self: *const Self) ?K {
        return looked_at(self.map.last());
    }

    @also_called("poll_first", "pop_min")
    pub fn pop_first(self: *Self, a: mem.Allocator) ?K {
        return key_of(self.map.pop_first(a));
    }

    @also_called("poll_last", "pop_max")
    pub fn pop_last(self: *Self, a: mem.Allocator) ?K {
        return key_of(self.map.pop_last(a));
    }

    /// <= k 的里面最大的；没有是 null。at_or_after、before、after 同理（SortedMap 上写着）
    @also_called("floor")
    pub fn at_or_before(self: *const Self, k: K) ?K {
        return looked_at(self.map.at_or_before(k));
    }

    @also_called("ceiling", "ceil", "lower_bound")
    pub fn at_or_after(self: *const Self, k: K) ?K {
        return looked_at(self.map.at_or_after(k));
    }

    @also_called("lower")
    pub fn before(self: *const Self, k: K) ?K {
        return looked_at(self.map.before(k));
    }

    @also_called("higher", "upper_bound")
    pub fn after(self: *const Self, k: K) ?K {
        return looked_at(self.map.after(k));
    }

    /// 从小到大排第 i 的，第一个是 0；没有这么多是 null
    @also_called("select", "get_by_index", "element_at", "at_index", "get_index", "kth", "find_by_order")
    pub fn nth(self: *const Self, i: usize) ?K { return looked_at(self.map.nth(i)); }

    /// 比 k 小的有几个，也就是 k 排第几（见 SortedMap.rank）
    @also_called("index_of_key", "order_of_key", "bisect_left", "bisect", "zrank", "position", "count_less")
    pub fn rank(self: *const Self, k: K) usize { return self.map.rank(k); }

    pub fn clear(self: *Self, a: mem.Allocator) void {
        self.map.clear(a);
    }

    /// 只留 keep 说要的
    @also_called("filter_in_place", "keep_if")
    pub fn retain(self: *Self, a: mem.Allocator, keep: Fn(K) bool) void {
        self.map.retain(a, |k, _| => keep(k));
    }

    /// 每一个抄成一个切片，从小到大，从 a 分配
    pub fn to_slice(self: *const Self, a: mem.Allocator) []K {
        return self.map.keys(a);
    }

    @also_called("copy", "duplicate", "dupe")
    pub fn clone(self: *const Self, a: mem.Allocator) Self {
        return .{ .map = self.map.clone(a) };
    }

    /// other 里的都放进来（并集）
    @also_called("merge", "update", "extend", "add_all", "insert_all", "union", "union_with")
    pub fn put_all(self: *Self, a: mem.Allocator, other: *const Self) void {
        self.map.put_all(a, &other.map);
    }

    /// other 里的每一个这里都有（other 是它的子集；两个一样也算）
    @also_called("is_superset", "is_superset_of", "issuperset", "includes_all", "has_all")
    pub fn contains_all(self: *const Self, other: *const Self) bool {
        if (other.len() > self.len()) return false;
        for x in other.* { if (!self.contains(x)) return false; }
        return true;
    }

    /// 两边有没有共同的；没有就是不相交
    @also_called("intersects", "overlaps", "has_any", "shares")
    pub fn contains_any(self: *const Self, other: *const Self) bool {
        const few = if (self.len() < other.len()) self else other;
        const many = if (self.len() < other.len()) other else self;
        for x in few.* { if (many.contains(x)) return true; }
        return false;
    }

    /// other 里的都拿掉（差集）：要原来的留着，先 clone
    @also_called("difference_update", "except_with", "subtract", "exclude", "discard_all", "minus")
    pub fn remove_all(self: *Self, a: mem.Allocator, other: *const Self) void {
        if (self == other) return self.clear(a);
        for x in other.* { _ = self.remove(a, x); }
    }

    /// 只留 other 里也有的（交集）：要原来的留着，先 clone
    @also_called("intersection_update", "intersect_with", "retain_all", "intersect")
    pub fn keep_all(self: *Self, a: mem.Allocator, other: *const Self) void {
        self.retain(a, |x| => other.contains(x));
    }

    pub fn iter(self: *const Self) SortedSetIter(K) {
        return .{ .inner = self.map.iter() };
    }

    /// [from, to) 里的，从小到大；一头写 null 是不限
    @also_called("between", "sub_set", "head_set", "tail_set")
    pub fn range(self: *const Self, from: ?K, to: ?K) SortedSetIter(K) {
        return .{ .inner = self.map.range(from, to) };
    }

    fn key_of(e: ?Entry(K, Nothing)) ?K {
        return if (e) |x| x.key else null;
    }

    fn looked_at(e: ?*Entry(K, Nothing)) ?K {
        return if (e) |x| x.key else null;
    }
};

pub const SortedSetIter(K: type) = struct {
    inner: SortedIter(K, Nothing),
    down: bool = false,

    pub fn next(self: *Self) ?K {
        const e = (if (self.down) self.inner.next_back() else self.inner.next()) ?? return null;
        return e.key;
    }

    /// 从大到小
    @also_called("reversed", "rev", "reverse", "descending", "desc")
    pub fn backward(self: Self) Self {
        return .{ .inner = self.inner, .down = !self.down };
    }
};

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.core.math.random.{Random};
import .hash_map.{HashMap};

// 每个节点的项数够、次序对、孩子认得上一层；返回一共几项
test fn sound(n: *Node(u32, u32), height: *usize) !usize {
    try #expect(n.len <= most and (n.up == null or n.len >= least));
    for i in [1..#max(n.len, 1)) { try #expect(n.items[i - 1].key < n.items[i].key); }
    if (n.leaf) { height.* = 1; return n.len; }
    var total: usize = n.len;
    var tall: ?usize = null;
    for i in [0 .. n.len as usize + 1) {
        const k = SortedMap(u32, u32).kids(n)[i];
        try #expect(k.up == n and k.at == i);
        if (i > 0) try #expect(n.items[i - 1].key < k.items[0].key);
        if (i < n.len) try #expect(k.items[k.len - 1].key < n.items[i].key);
        var h: usize = 0;
        total += try sound(k, &h);
        try #expect(tall == null or tall == h);
        tall = h;
    }
    height.* = tall.! + 1;
    try #expect(SortedMap(u32, u32).total_of(n) == total);
    return total;
}

test "随便放、随便拿：和哈希表对得上，树一直是整齐的，走出来是排好的" {
    const a = testing.allocator();
    for seed in [1 as u64 .. 5) {
        var r = Random.init(seed);
        var m: SortedMap(u32, u32) = .{};
        defer m.deinit(a);
        var truth: HashMap(u32, u32) = .{};
        defer truth.deinit(a);
        const span: u32 = if (seed % 2 == 0) 300 else 5000;
        for step in [0..6000) {
            const k = r.below(span) as u32;
            const more: u32 = if (step < 3000) 65 else 35; // 先长大、再缩回去
            if (r.below(100) < more) {
                if (r.below(2) == 0) m.put(a, k, step as u32) else m.get_or_put(a, k, 0).* = step as u32;
                truth.put(a, k, step as u32);
            } else {
                const had = truth.remove(k);
                try #expect(m.remove(a, k) == had);
            }
            if (step % 97 != 0) continue;
            var h: usize = 0;
            if (m.root) |root| try #expect((try sound(root, &h)) == m.len());
            for e, i in m, [0..) { // 名次和从头数的一样
                try #expect(m.nth(i) == e and m.rank(e.key) == i);
                if (!m.contains(e.key + 1)) try #expect(m.rank(e.key + 1) == i + 1);
            }
            try #expect(m.nth(m.len()) == null and m.rank(span) == m.len());
            try #expect(m.len() == truth.len());
        }
        var last: ?u32 = null;
        var n: usize = 0;
        for k, *v in m {
            try #expect((last == null or last < k) and truth.get(k).! == v.*);
            last = k;
            n += 1;
        }
        try #expect(n == truth.len());
        while (m.pop_first(a)) |x| {
            if (m.first()) |y| try #expect(x.key < y.key);
        }
        try #expect(m.root == null and m.len() == 0);
    }
}

test "名次：排第几的是谁、一段里有几个、拷一份也对" {
    const a = testing.allocator();
    var m: SortedMap(u32, u32) = .{};
    defer m.deinit(a);
    try #expect(m.nth(0) == null and m.rank(5) == 0);
    for i in [0 as u32 .. 1000) { m.put(a, i * 7 % 1000 * 2, i); } // 0、2、4 …… 1998
    try #expect(m.nth(500).!.key == 1000 and m.rank(1000) == 500 and m.rank(1001) == 501 and m.rank(9999) == 1000);
    try #expect(m.rank(300) - m.rank(100) == 100); // [100, 300) 里
    var two = m.clone(a);
    defer two.deinit(a);
    for _ in [0..400) { _ = two.pop_first(a); _ = two.remove(a, two.nth(two.len() / 2).!.key); }
    try #expect(two.len() == 200 and two.nth(199).!.key == 1998 and m.len() == 1000);
    for e, i in two, [0..) { try #expect(two.rank(e.key) == i); }
    var set: SortedSet([]const u8) = .{};
    defer set.deinit(a);
    for w in .{ "pear", "fig", "apple", "kiwi" } { _ = set.put(a, w); }
    try #expect(set.nth(1).! == "fig" and set.rank("kiwi") == 2 and set.rank("grape") == 2 and set.nth(4) == null);
    var few: SortedSet([]const u8) = .{};
    defer few.deinit(a);
    for w in .{ "fig", "plum" } { _ = few.put(a, w); }
    try #expect(!set.contains_all(&few) and set.contains_any(&few));
    few.keep_all(a, &set);
    try #expect(few.len() == 1 and set.contains_all(&few));
    set.remove_all(a, &few);
    try #expect(set.len() == 3 and !set.contains_any(&few));
}

test "最近的那个、一段、倒着走：和一个个数出来的一样" {
    const a = testing.allocator();
    var m: SortedMap(u32, u32) = .{};
    defer m.deinit(a);
    for i in [1 as u32 .. 200) { m.put(a, i * 10, i); }
    for k in [0 as u32 .. 2020) {
        const low: ?u32 = if (k < 10) null else #min(k / 10 * 10, 1990);
        const high: ?u32 = if (k > 1990) null else #max((k + 9) / 10 * 10, 10);
        const under: ?u32 = if (k <= 10) null else #min((k - 1) / 10 * 10, 1990);
        const over: ?u32 = if (k >= 1990) null else k / 10 * 10 + 10;
        try #expect((if (m.at_or_before(k)) |e| e.key else null) == low);
        try #expect((if (m.at_or_after(k)) |e| e.key else null) == high);
        try #expect((if (m.before(k)) |e| e.key else null) == under);
        try #expect((if (m.after(k)) |e| e.key else null) == over);
    }
    var r = Random.init(8);
    for _ in [0..500) {
        const from = r.below(2100) as u32;
        const to = r.below(2100) as u32;
        var want: u32 = #max((from + 9) / 10 * 10, 10);
        var seen: u32 = 0;
        for e in m.range(from, to) {
            try #expect(e.key == want and e.key < to);
            want += 10;
            seen += 1;
        }
        try #expect(want >= to or want == 2000);
        var down: u32 = 0;
        var above: u32 = 100000;
        for e in m.range(from, to).backward() {
            try #expect(e.key < above and e.key >= from and e.key < to);
            above = e.key;
            down += 1;
        }
        try #expect(down == seen);
    }
    try #expect(m.first().!.key == 10 and m.last().!.key == 1990);
    try #expect(m.pop_last(a).!.value == 199 and m.last().!.key == 1980);
}

test "键是字符串、元组；拷一份、只留一些、集合" {
    const a = testing.allocator();
    var words: SortedMap([]const u8, usize) = .{};
    defer words.deinit(a);
    for w, i in ([_][]const u8{ "pear", "apple", "fig", "applet", "" }), [0..) { words.put(a, w, i); }
    const keys = words.keys(a);
    defer mem.free(a, keys);
    try #expect(keys.eql(&.{ "", "apple", "applet", "fig", "pear" }));
    var days: SortedMap(.{ u16, u8 }, u32) = .{};
    defer days.deinit(a);
    for m in [1 as u8 .. 13) { days.put(a, .{ 2026, m }, m); days.put(a, .{ 2025, m }, 0); }
    try #expect(days.at_or_after(.{ 2025, 13 }).!.value == 1);
    var some: SortedSet(u32) = .{};
    defer some.deinit(a);
    for i in [0 as u32 .. 1000) { _ = some.put(a, i * 7 % 1000); }
    try #expect(some.len() == 1000 and !some.put(a, 5) and some.remove(a, 5) and !some.contains(5));
    var fewer = some.clone(a);
    defer fewer.deinit(a);
    fewer.retain(a, |k| => k % 10 == 3);
    try #expect(fewer.len() == 100 and fewer.first().! == 3 and fewer.last().! == 993 and some.len() == 999);
    var it = fewer.range(500, null).backward();
    try #expect(it.next().! == 993 and it.next().! == 983);
}

test const Few = struct { // 给两个就没有了
    left: u32 = 2,
    pub fn alloc(self: *Few, size: usize, align: usize) ?[*]u8 {
        if (self.left == 0) return null;
        self.left -= 1;
        return testing.allocator().alloc(size, align);
    }
    pub fn resize(_: *Few, _: [*]u8, _: usize, _: usize, _: usize) bool { return false; }
    pub fn free(_: *Few, p: [*]u8, size: usize, align: usize) void { testing.allocator().free(p, size, align); }
};

test "分配失败：表还是原来的样子" {
    var few = Few{};
    var m: SortedMap(u32, u32) = .{};
    defer m.deinit(testing.allocator());
    for i in [0 as u32 .. 400) { m.put(testing.allocator(), i * 2, i); }
    const n = m.len();
    for i in [0 as u32 .. 60) {
        const k = i * 13 | 1;
        few.left = i % 3;
        m.try_put((&few as mem.Allocator), k, 0) catch {
            try #expect(!m.contains(k) and m.len() == n);
            var h: usize = 0;
            try #expect((try sound(m.root.!, &h)) == n);
            continue;
        };
        _ = m.remove(testing.allocator(), k);
    }
}
