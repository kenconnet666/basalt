//*
选区集合（移植自 C++ 引擎的 src/text/buffer/selection.{h,cpp}）：多光标是一等公民。按起点排好、互不重叠，
重叠或相接的自动合并；每个编辑命令对所有选区执行，编辑后经补丁变换。位置是字节偏移。

    var s = try SelectionSet.of(a, &.{ Selection.cursor(2), Selection.cursor(5) }); // 最后一个是主选区
    // 用完后调用 s.deinit(a)，提前返回也要释放。
    try s.transform(a, &patch, .right);                                         // 打字以后跟着补丁走

和 C++ 不同的（自己定的）：集合拥有一块列表，要分配器（init / of / clone / deinit）；默认构造（一个在 0 的光标）写成 init。
*//

import std.core.mem;
import std.core.sort;
import std.core.{List};
import engine.text.sum_tree.{Bias};
import engine.text.patch.{Patch};

@derive(.eq)
pub const Selection = struct {
    anchor: usize = 0, // 不动的一端
    head: usize = 0, // 光标所在的一端

    pub fn start(self: Selection) usize {
        return #min(self.anchor, self.head);
    }

    pub fn end(self: Selection) usize {
        return #max(self.anchor, self.head);
    }

    pub fn is_empty(self: Selection) bool {
        return self.anchor == self.head;
    }

    pub fn reversed(self: Selection) bool {
        return self.head < self.anchor;
    }

    pub fn cursor(at: usize) Selection {
        return .{ .anchor = at, .head = at };
    }
};

pub const SelectionSet = struct {
    list: List(Selection) = .{}, // 不为空
    primary: usize = 0, // 主选区的下标（最后加的那个；合并时跟着合进去的那个走）

    // 一个在 0 的光标
    pub fn init(a: mem.Allocator) mem.Error!SelectionSet {
        return one(a, .{});
    }

    pub fn one(a: mem.Allocator, s: Selection) mem.Error!SelectionSet {
        var set = SelectionSet{};
        set.list.push(a, s) catch |err| return err;
        return set;
    }

    // 一组选区，最后一个是主选区（排好、合并；空的给一个在 0 的光标）
    pub fn of(a: mem.Allocator, sels: []const Selection) mem.Error!SelectionSet {
        if (sels.len == 0) return init(a);
        var set = SelectionSet{ .primary = sels.len - 1 };
        const outcome: mem.Error!SelectionSet = finish: {
            set.list.append_slice(a, sels) catch |err| break :finish err;
            set.normalize(a) catch |err| break :finish err;
            break :finish set;
        };
        if (outcome) |_| {} else |_| { set.deinit(a); }
        return outcome;
    }

    pub fn clone(self: *const SelectionSet, a: mem.Allocator) mem.Error!SelectionSet {
        return .{ .list = self.list.clone(a) catch |err| return err, .primary = self.primary };
    }

    pub fn deinit(self: *SelectionSet, a: mem.Allocator) void {
        self.list.deinit(a);
    }

    pub fn all(self: *const SelectionSet) []const Selection {
        return self.list.items;
    }

    pub fn len(self: *const SelectionSet) usize {
        return self.list.items.len;
    }

    pub fn at(self: *const SelectionSet, i: usize) Selection {
        return self.list.items[i];
    }

    pub fn primary_selection(self: *const SelectionSet) Selection {
        return self.list.items[self.primary];
    }

    // 两个集合一样（选区一个个相等、主选区一样）
    pub fn eql(self: *const SelectionSet, other: *const SelectionSet) bool {
        if (self.primary != other.primary or self.len() != other.len()) return false;
        for (self.list.items, 0..) |s, i| {
            if (s != other.list.items[i]) return false;
        }
        return true;
    }

    // 加一个选区并设为主选区（和已有的重叠就合并）
    pub fn add(self: *SelectionSet, a: mem.Allocator, s: Selection) mem.Error!void {
        self.list.push(a, s) catch |err| return err;
        self.primary = self.list.items.len - 1;
        self.normalize(a) catch |err| return err;
    }

    // 换成一个选区
    pub fn set(self: *SelectionSet, s: Selection) void {
        self.list.items = self.list.items[0..1]; // 不为空：留第一个的位置
        self.list.items[0] = s;
        self.primary = 0;
    }

    // 改第 i 个（改完重新排序合并）
    pub fn replace(self: *SelectionSet, a: mem.Allocator, i: usize, s: Selection) mem.Error!void {
        self.list.items[i] = s;
        self.normalize(a) catch |err| return err;
    }

    // 经补丁变换：两端都按 bias 映射（right：在光标处打的字跑到光标前面，被替换的选区缩成替换文字之后的光标）
    pub fn transform(self: *SelectionSet, a: mem.Allocator, patch: *const Patch, bias: Bias) mem.Error!void {
        if (patch.is_empty()) return;
        for (self.list.items) |*s| {
            s.anchor = patch.map(s.anchor, bias);
            s.head = patch.map(s.head, bias);
        }
        self.normalize(a) catch |err| return err;
    }

    // 夹到 [0, size]
    pub fn clamp(self: *SelectionSet, a: mem.Allocator, size: usize) mem.Error!void {
        for (self.list.items) |*s| {
            s.anchor = #min(s.anchor, size);
            s.head = #min(s.head, size);
        }
        self.normalize(a) catch |err| return err;
    }

    // 按起点排好（稳定），重叠或相接的就地合并：方向跟着主选区（主选区不在里面就跟着前一个），主选区跟着合进去的那个走
    fn normalize(self: *SelectionSet, a: mem.Allocator) mem.Error!void {
        self.primary = #min(self.primary, self.list.items.len - 1);
        const p = self.list.items[self.primary];
        sort.sort_by(a, self.list.items, by_range) catch |err| return err;
        const xs = self.list.items;
        var n: usize = 0;
        for (xs) |s| {
            if (n == 0 or s.start() > xs[n - 1].end()) {
                xs[n] = s;
                n += 1;
                continue;
            }
            const m = xs[n - 1];
            const lo = m.start();
            const hi = #max(m.end(), s.end());
            const back = if (s == p) s.reversed() else m.reversed();
            xs[n - 1] = if (back) Selection{ .anchor = hi, .head = lo } else Selection{ .anchor = lo, .head = hi };
        }
        self.list.items = xs[0..n];
        self.primary = 0;
        for (self.list.items, 0..) |s, i| {
            if (p.start() >= s.start() and p.end() <= s.end()) {
                self.primary = i;
                break;
            }
        }
    }
};

fn by_range(x: *const Selection, y: *const Selection) bool {
    return if (x.start() != y.start()) x.start() < y.start() else x.end() < y.end();
}
