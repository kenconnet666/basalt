//*
动态数组（docs/std.md 第 1、5 节），两种（用户 2026-12-17 定）：
- List(T)：记住自己的分配器，平常用这个；
- RawList(T)：不记分配器（少 16 字节），要分配的方法收分配器，给大量嵌在别的对象里的（语法树、HIR 的节点）。

items 是装着的那些（直接下标、for），cap 是分配了多少。分配失败直接停（mem.out_of_memory）；
真要接住的用 try_ 开头的那几个（返回 error.out_of_memory）。只给一个线程用。

    var xs = List(u32).init(a);
    defer xs.deinit();
    xs.push(5);
    for x in xs.items { … }
*//

import std.core.fmt;
import std.core.io;
import std.core.mem;

// print 写到哪：接在字节列表的末尾
const Appender = struct {
    items: *[]u8,
    cap: *usize,
    a: mem.Allocator,

    pub fn write(self: *Appender, bytes: []const u8) !void {
        const n = self.items.*.len + bytes.len;
        if (n > self.cap.*) try grow(u8, self.a, self.items, self.cap, n);
        put_all(u8, self.items, bytes);
    }
};

pub const List(T: type) = struct {
    items: []T = &.{},
    cap: usize = 0,
    a: mem.Allocator,

    pub fn init(a: mem.Allocator) Self {
        return .{ .a };
    }

    /// 拿一份现成的抄进来：List(u8).from(a, "abc")
    pub fn from(a: mem.Allocator, xs: []const T) Self {
        var self = Self.init_capacity(a, xs.len);
        self.append_slice(xs);
        return self;
    }

    // 先分配好 n 个的地方
    @also_called("with_capacity")
    pub fn init_capacity(a: mem.Allocator, n: usize) Self {
        var self = Self.init(a);
        self.ensure_capacity(n);
        return self;
    }

    /// 换成不记分配器的（交出去的那份还是同一段内存；之后这个是空的）
    @releases
    @also_called("to_unmanaged", "move_to_unmanaged", "raw")
    pub fn to_raw(self: *Self) RawList(T) {
        const out = RawList(T){ .items = self.items, .cap = self.cap };
        self.items = &.{};
        self.cap = 0;
        return out;
    }

    // 放掉分配的（之后又是空的，分配器还记着）
    pub fn deinit(self: *Self) void {
        mem.free(self.a, self.items.ptr[0..self.cap]);
        self.items = &.{};
        self.cap = 0;
    }

    pub fn len(self: *const Self) usize {
        return self.items.len;
    }

    pub fn is_empty(self: *const Self) bool {
        return self.items.len == 0;
    }

    // 交出装着的那些（按长度重新分配，调用方用同一个分配器 mem.free）；之后 List 是空的
    @releases
    @also_called("to_owned", "into_owned", "detach", "leak")
    pub fn to_owned_slice(self: *Self) []T {
        const out = mem.realloc(self.a, self.items.ptr[0..self.cap], self.items.len);
        self.items = &.{};
        self.cap = 0;
        return out;
    }

    // 不拷贝的视图（同 items）
    pub fn as_slice(self: *const Self) []T {
        return self.items;
    }

    // 头一个、最后一个；空的是 null
    pub fn first(self: *const Self) ?T {
        if (self.items.len == 0) return null;
        return self.items[0];
    }

    @also_called("get_last", "get_last_or_null")
    pub fn last(self: *const Self) ?T {
        if (self.items.len == 0) return null;
        return self.items[^1];
    }

    /// 指着头一个、最后一个：要改它的时候用（first、last 给的是拷贝）；空的是 null
    @also_called("first_mut", "front_mut")
    pub fn first_ptr(self: *const Self) ?*T {
        return if (self.items.len == 0) null else &self.items[0];
    }

    @also_called("last_mut", "back_mut")
    pub fn last_ptr(self: *const Self) ?*T {
        return if (self.items.len == 0) null else &self.items[^1];
    }

    // 至少能放 n 个（不够时按两倍长）
    pub fn ensure_capacity(self: *Self, n: usize) void {
        if (n > self.cap) grow(T, self.a, &self.items, &self.cap, n) catch mem.out_of_memory();
    }

    pub fn try_ensure_capacity(self: *Self, n: usize) !void {
        if (n > self.cap) try grow(T, self.a, &self.items, &self.cap, n);
    }

    // 放到最后
    @keeps
    @also_called("append_assume_capacity", "add_last", "push_last")
    pub fn push(self: *Self, x: T) void {
        const n = self.items.len;
        if (n == self.cap) grow(T, self.a, &self.items, &self.cap, n + 1) catch mem.out_of_memory();
        self.items = self.items.ptr[0 .. n + 1];
        self.items[n] = x;
    }

    pub fn try_push(self: *Self, x: T) !void {
        const n = self.items.len;
        if (n == self.cap) try grow(T, self.a, &self.items, &self.cap, n + 1);
        self.items = self.items.ptr[0 .. n + 1];
        self.items[n] = x;
    }

    // 一串都放到最后
    @keeps
    pub fn append_slice(self: *Self, xs: []const T) void {
        self.ensure_capacity(self.items.len + xs.len);
        put_all(T, &self.items, xs);
    }

    /// 当 io.Writer 交给别的函数写（只有 List(u8) 有）：写进来的接在最后
    pub fn writer(self: *Self) io.Writer {
        return self as io.Writer;
    }

    /// io.Writer 要的；自己接一段用 append_slice、print
    pub fn write(self: *Self, bytes: []const u8) !void {
        try self.try_append_slice(bytes);
    }

    /// 接一段带值的文字：out.print($"{name} = {n}\n");（只有 List(u8) 有）
    @also_called("printf", "write_fmt", "append_fmt", "format")
    pub fn print(self: *Self, s: fmt.Interp) void {
        if (comptime T != u8) #compile_error("only a List(u8) takes text");
        var w = Appender{ .items = &self.items, .cap = &self.cap, .a = self.a };
        #write(&w, s) catch mem.out_of_memory();
    }

    // 按 order 追加一个整数的 #bits(I) / 8 个字节（只对字节的列表：目标文件、调试信息、转储的写出；同 Zig 的 writer().writeInt）
    @also_called("write_int", "put_int", "push_int", "pack")
    pub fn append_int(self: *Self, I: type, v: I, comptime order: mem.Endian) void {
        const raw = mem.bytes_of(I, v, order);
        self.append_slice(&raw);
    }

    /// 长度变成 n：多出来的填 x，少了的截掉
    @also_called("grow_to")
    pub fn resize(self: *Self, n: usize, x: T) void {
        const from = self.items.len;
        if (n <= from) return self.truncate(n);
        self.add_many(n - from).fill(x);
    }

    /// 放 n 个一样的到最后
    @also_called(
        "append_n", "append_many", "append_times", "append_repeated", "push_many", "extend_with", "extend_n",
        "insert_n", "add_n", "append_n_times", "append_ntimes")
    @keeps
    pub fn push_n(self: *Self, x: T, n: usize) void {
        self.resize(self.items.len + n, x);
    }

    /// 末尾多出 n 个位置、给出那一段：里面的内容没定，交给别人填（C 函数、读文件）；填不满的用 truncate 截掉
    pub fn add_many(self: *Self, n: usize) []T {
        const from = self.items.len;
        self.ensure_capacity(from + n);
        self.items = self.items.ptr[0 .. from + n];
        return self.items[from..];
    }

    pub fn try_append_slice(self: *Self, xs: []const T) !void {
        try self.try_ensure_capacity(self.items.len + xs.len);
        put_all(T, &self.items, xs);
    }

    // 拿掉最后一个；空的是 null
    @discardable
    pub fn pop(self: *Self) ?T {
        return pop_last(T, &self.items);
    }

    // 插在第 i 个前面（i 可以等于长度：放到最后），后面的往后挪
    @keeps
    pub fn insert(self: *Self, i: usize, x: T) void {
        _ = self.items.ptr[0..self.items.len][i..]; // i ≤ 长度（debug 档查）
        self.ensure_capacity(self.items.len + 1);
        insert_at(T, &self.items, i, x);
    }

    // 把 [start, start + n) 换成 xs（长度可以不同，后面的跟着挪；同 Zig 的 replaceRange）
    pub fn replace_range(self: *Self, start: usize, n: usize, xs: []const T) void {
        _ = self.items[start .. start + n]; // 范围在里面（debug 档查）
        if (xs.len > n) self.ensure_capacity(self.items.len - n + xs.len);
        replace(T, &self.items, start, n, xs);
    }

    /// 拿掉从第 i 个起的 n 个，后面的往前挪（一次挪完，比一个个 remove 快）；收进来的字节处理掉前面一段就用它
    @also_called(
        "drain", "erase", "remove_many", "delete_range", "remove_n", "remove_slice", "consume", "drop_front", "discard",
        "advance"
    )
    pub fn remove_range(self: *Self, i: usize, n: usize) void {
        _ = self.items[i .. i + n]; // 范围在里面（debug 档查）
        replace(T, &self.items, i, n, &.{});
    }

    /// 在第 i 个前面插一段
    @also_called("insert_all", "insert_many", "insert_range", "splice")
    pub fn insert_slice(self: *Self, i: usize, xs: []const T) void {
        self.replace_range(i, 0, xs);
    }

    // 拿掉第 i 个，后面的往前挪（保序，O(n)）
    @discardable
    @also_called("remove_at", "delete_at", "erase_at", "ordered_remove")
    pub fn remove(self: *Self, i: usize) T {
        return remove_at(T, &self.items, i);
    }

    // 拿掉第 i 个，最后一个填过来（不保序，O(1)）
    @discardable
    pub fn swap_remove(self: *Self, i: usize) T {
        return swap_remove_at(T, &self.items, i);
    }

    // 只留 keep 说要的，先后不变（一遍走完；边走边 remove 是平方的）。有 deinit 的给的是指针，不要的在 keep 里放掉
    pub fn retain(self: *Self, keep: Fn(Looked(T)) bool) void {
        retain_in(T, &self.items, keep);
    }

    // 至多留前 n 个；本来就没这么多的不动
    @also_called("shrink", "shrink_retaining_capacity", "shrink_to", "set_len", "shorten")
    pub fn truncate(self: *Self, n: usize) void {
        self.items = self.items[0..#min(n, self.items.len)];
    }

    // 清空（留着分配的）
    pub fn clear(self: *Self) void {
        self.items = self.items[0..0];
    }

    // 拷一份（元素按值拷，用同一个分配器）
    pub fn clone(self: *const Self) Self {
        var out = Self.init_capacity(self.a, self.items.len);
        put_all(T, &out.items, self.items);
        return out;
    }
};

pub const RawList(T: type) = struct {
    items: []T = &.{},
    cap: usize = 0,

    /// 拿一份现成的抄进来
    pub fn from(a: mem.Allocator, xs: []const T) Self {
        var self = Self.init_capacity(a, xs.len);
        self.append_slice(a, xs);
        return self;
    }

    // 先分配好 n 个的地方
    pub fn init_capacity(a: mem.Allocator, n: usize) Self {
        var self: Self = .{};
        self.ensure_capacity(a, n);
        return self;
    }

    /// 换成记着分配器的（同一段内存，a 是当初分配它的那个）：seq.items(xs).filter(…).collect(a).with_allocator(a)
    @releases
    @also_called("to_managed", "managed")
    pub fn with_allocator(self: Self, a: mem.Allocator) List(T) {
        return .{ .items = self.items, .cap = self.cap, .a };
    }

    // 放掉分配的（之后又是空的）
    pub fn deinit(self: *Self, a: mem.Allocator) void {
        mem.free(a, self.items.ptr[0..self.cap]);
        self.* = .{};
    }

    pub fn len(self: *const Self) usize {
        return self.items.len;
    }

    pub fn is_empty(self: *const Self) bool {
        return self.items.len == 0;
    }

    // 交出装着的那些（按长度重新分配，调用方 mem.free）；之后是空的
    @releases
    @also_called("to_owned", "into_owned", "detach")
    pub fn to_owned_slice(self: *Self, a: mem.Allocator) []T {
        const out = mem.realloc(a, self.items.ptr[0..self.cap], self.items.len);
        self.* = .{};
        return out;
    }

    // 不拷贝的视图（同 items）
    pub fn as_slice(self: *const Self) []T {
        return self.items;
    }

    // 头一个、最后一个；空的是 null
    pub fn first(self: *const Self) ?T {
        if (self.items.len == 0) return null;
        return self.items[0];
    }

    pub fn last(self: *const Self) ?T {
        if (self.items.len == 0) return null;
        return self.items[^1];
    }

    /// 指着头一个、最后一个：要改它的时候用（first、last 给的是拷贝）；空的是 null
    @also_called("first_mut", "front_mut")
    pub fn first_ptr(self: *const Self) ?*T {
        return if (self.items.len == 0) null else &self.items[0];
    }

    @also_called("last_mut", "back_mut")
    pub fn last_ptr(self: *const Self) ?*T {
        return if (self.items.len == 0) null else &self.items[^1];
    }

    // 至少能放 n 个（不够时按两倍长）
    pub fn ensure_capacity(self: *Self, a: mem.Allocator, n: usize) void {
        if (n > self.cap) grow(T, a, &self.items, &self.cap, n) catch mem.out_of_memory();
    }

    pub fn try_ensure_capacity(self: *Self, a: mem.Allocator, n: usize) !void {
        if (n > self.cap) try grow(T, a, &self.items, &self.cap, n);
    }

    // 放到最后
    @keeps
    pub fn push(self: *Self, a: mem.Allocator, x: T) void {
        const n = self.items.len;
        if (n == self.cap) grow(T, a, &self.items, &self.cap, n + 1) catch mem.out_of_memory();
        self.items = self.items.ptr[0 .. n + 1];
        self.items[n] = x;
    }

    pub fn try_push(self: *Self, a: mem.Allocator, x: T) !void {
        const n = self.items.len;
        if (n == self.cap) try grow(T, a, &self.items, &self.cap, n + 1);
        self.items = self.items.ptr[0 .. n + 1];
        self.items[n] = x;
    }

    // 一串都放到最后
    @keeps
    pub fn append_slice(self: *Self, a: mem.Allocator, xs: []const T) void {
        self.ensure_capacity(a, self.items.len + xs.len);
        put_all(T, &self.items, xs);
    }

    /// 接一段带值的文字：out.print(a, $"{name} = {n}\n");（只有 RawList(u8) 有）
    @also_called("printf", "write_fmt", "append_fmt", "format")
    pub fn print(self: *Self, a: mem.Allocator, s: fmt.Interp) void {
        if (comptime T != u8) #compile_error("only a RawList(u8) takes text");
        var w = Appender{ .items = &self.items, .cap = &self.cap, .a };
        #write(&w, s) catch mem.out_of_memory();
    }

    // 按 order 追加一个整数的 #bits(I) / 8 个字节（只对字节的列表：目标文件、调试信息、转储的写出；同 Zig 的 writer().writeInt）
    @also_called("write_int", "put_int", "push_int", "pack")
    pub fn append_int(self: *Self, a: mem.Allocator, I: type, v: I, comptime order: mem.Endian) void {
        const raw = mem.bytes_of(I, v, order);
        self.append_slice(a, &raw);
    }

    /// 长度变成 n：多出来的填 x，少了的截掉
    pub fn resize(self: *Self, a: mem.Allocator, n: usize, x: T) void {
        const from = self.items.len;
        if (n <= from) return self.truncate(n);
        self.add_many(a, n - from).fill(x);
    }

    /// 放 n 个一样的到最后
    @also_called(
        "append_n", "append_many", "append_times", "append_repeated", "push_many", "extend_with", "extend_n",
        "insert_n", "add_n"
    )
    @keeps
    pub fn push_n(self: *Self, a: mem.Allocator, x: T, n: usize) void {
        self.resize(a, self.items.len + n, x);
    }

    /// 末尾多出 n 个位置、给出那一段：里面的内容没定，交给别人填（C 函数、读文件）；填不满的用 truncate 截掉
    pub fn add_many(self: *Self, a: mem.Allocator, n: usize) []T {
        const from = self.items.len;
        self.ensure_capacity(a, from + n);
        self.items = self.items.ptr[0 .. from + n];
        return self.items[from..];
    }

    pub fn try_append_slice(self: *Self, a: mem.Allocator, xs: []const T) !void {
        try self.try_ensure_capacity(a, self.items.len + xs.len);
        put_all(T, &self.items, xs);
    }

    // 拿掉最后一个；空的是 null
    @discardable
    pub fn pop(self: *Self) ?T {
        return pop_last(T, &self.items);
    }

    // 插在第 i 个前面（i 可以等于长度：放到最后），后面的往后挪
    @keeps
    pub fn insert(self: *Self, a: mem.Allocator, i: usize, x: T) void {
        _ = self.items.ptr[0..self.items.len][i..]; // i ≤ 长度（debug 档查）
        self.ensure_capacity(a, self.items.len + 1);
        insert_at(T, &self.items, i, x);
    }

    // 把 [start, start + n) 换成 xs（长度可以不同，后面的跟着挪）
    pub fn replace_range(self: *Self, a: mem.Allocator, start: usize, n: usize, xs: []const T) void {
        _ = self.items[start .. start + n]; // 范围在里面（debug 档查）
        if (xs.len > n) self.ensure_capacity(a, self.items.len - n + xs.len);
        replace(T, &self.items, start, n, xs);
    }

    /// 拿掉从第 i 个起的 n 个，后面的往前挪（一次挪完，比一个个 remove 快）；收进来的字节处理掉前面一段就用它
    @also_called(
        "drain", "erase", "remove_many", "delete_range", "remove_n", "remove_slice", "consume", "drop_front", "discard",
        "advance"
    )
    pub fn remove_range(self: *Self, i: usize, n: usize) void {
        _ = self.items[i .. i + n]; // 范围在里面（debug 档查）
        replace(T, &self.items, i, n, &.{});
    }

    /// 在第 i 个前面插一段
    @also_called("insert_all", "insert_many", "insert_range", "splice")
    pub fn insert_slice(self: *Self, a: mem.Allocator, i: usize, xs: []const T) void {
        self.replace_range(a, i, 0, xs);
    }

    // 拿掉第 i 个，后面的往前挪（保序，O(n)）
    @discardable
    @also_called("remove_at", "delete_at", "erase_at")
    pub fn remove(self: *Self, i: usize) T {
        return remove_at(T, &self.items, i);
    }

    // 拿掉第 i 个，最后一个填过来（不保序，O(1)）
    @discardable
    pub fn swap_remove(self: *Self, i: usize) T {
        return swap_remove_at(T, &self.items, i);
    }

    // 只留 keep 说要的，先后不变（一遍走完；边走边 remove 是平方的）。有 deinit 的给的是指针，不要的在 keep 里放掉
    pub fn retain(self: *Self, keep: Fn(Looked(T)) bool) void {
        retain_in(T, &self.items, keep);
    }

    // 至多留前 n 个；本来就没这么多的不动
    @also_called("shrink", "shrink_retaining_capacity", "shrink_to", "set_len", "shorten")
    pub fn truncate(self: *Self, n: usize) void {
        self.items = self.items[0..#min(n, self.items.len)];
    }

    // 清空（留着分配的）
    pub fn clear(self: *Self) void {
        self.items = self.items[0..0];
    }

    // 拷一份（元素按值拷）
    pub fn clone(self: *const Self, a: mem.Allocator) Self {
        var out = Self.init_capacity(a, self.items.len);
        put_all(T, &out.items, self.items);
        return out;
    }
};

// ---- 两种共用的：只碰 items / cap，分配器由调用方给

// 扩容：少走的那条路（同 Rust 的 RawVec::grow_one 标 #[cold]）。调它的分支跟着当冷的，
// 不内联：push 这些热的内联进调用方时不把扩容的代码一起带进去
@inline(.always)
fn grow(T: type, a: mem.Allocator, items: *[]T, cap: *usize, n: usize) !void {
    const p = grow_bytes(a, items.*.ptr as [*]u8, cap, n, #size_of(T), #align_of(T)) ?? return error.out_of_memory;
    items.* = (p as [*]T)[0..items.*.len];
}

// 扩容的本体：容量翻倍（至少 8、至少 n）。只看元素的大小和对齐，各类型共用一份（以前每个 T 一份，自举的编译器里 248 份、97 KB）；少走的路，@cold
@cold
@inline(.never)
fn grow_bytes(a: mem.Allocator, p: [*]u8, cap: *usize, n: usize, elem: usize, align: usize) ?[*]u8 {
    var c = if (cap.* < 8) 8 else cap.* * 2;
    if (c < n) c = n;
    const q = mem.realloc_bytes(a, p, cap.*, c, elem, align) ?? return null;
    cap.* = c;
    return q;
}

// 容量够了：接上 xs。先把切片取到局部的再拷（2026-12-24）：以前每拷一个元素都经 items 重新取一遍切片——往字节的列表里写
// 可能改到切片自己，编译器不敢把这次读提到循环外面，整段拷贝认不出来，成了一个字节一个字节的循环（编译器检查 ORM 的
// 测试包时它自己占 5% 的时间：拼实例的键、格式化都走这里）
fn put_all(T: type, items: *[]T, xs: []const T) void {
    const n = items.*.len;
    const all = items.*.ptr[0 .. n + xs.len];
    mem.copy_disjoint(all[n..], xs); // 尾部的空位和 xs 不重叠（自己接自己的一段也一样：那一段在 n 以前）
    items.* = all;
}

fn pop_last(T: type, items: *[]T) ?T {
    const n = items.*.len;
    if (n == 0) return null;
    const x = items.*[n - 1];
    items.* = items.*[0 .. n - 1];
    return x;
}

// 容量够了：插在 i 前面
fn insert_at(T: type, items: *[]T, i: usize, x: T) void {
    const n = items.*.len;
    const all = items.*.ptr[0 .. n + 1];
    mem.copy_backwards(all[i + 1 ..], all[i..n]); // 后面的往后挪一格：从后往前拷
    all[i] = x;
    items.* = all;
}

// 容量够了（变长时调用方先扩好）：[start, start + n) 换成 xs
fn replace(T: type, items: *[]T, start: usize, n: usize, xs: []const T) void {
    const old = items.*.len;
    const end = start + n;
    const len = old - n + xs.len;
    if (xs.len > n) {
        items.* = items.*.ptr[0..len];
        mem.copy_backwards(items.*[start + xs.len .. len], items.*[end..old]);
    } else if (xs.len < n) {
        mem.copy_forwards(items.*[start + xs.len .. len], items.*[end..old]);
        items.* = items.*[0..len];
    }
    mem.copy_forwards(items.*[start .. start + xs.len], xs);
}

fn remove_at(T: type, items: *[]T, i: usize) T {
    const all = items.*;
    const x = all[i];
    const n = all.len;
    mem.copy_forwards(all[i .. n - 1], all[i + 1 .. n]); // 后面的往前挪一格
    items.* = all[0 .. n - 1];
    return x;
}

fn retain_in(T: type, items: *[]T, keep: Fn(Looked(T)) bool) void {
    var n: usize = 0;
    for *x in items.* {
        if (!keep(look(x))) continue;
        items.*[n] = x.*;
        n += 1;
    }
    items.* = items.*[0..n];
}

/// 容器把自己的一项交给回调看：有 deinit 的给指针（拷一份的话分不清归谁放，同 HashMap.get 不给拷），别的给值
pub fn Looked(T: type) type {
    return if (comptime #has_method(T, "deinit")) *T else T;
}

pub fn look(x: *$T) Looked(T) {
    return if (comptime #has_method(T, "deinit")) x else x.*;
}

fn swap_remove_at(T: type, items: *[]T, i: usize) T {
    const x = items.*[i];
    const n = items.*.len;
    items.*[i] = items.*[n - 1];
    items.* = items.*[0 .. n - 1];
    return x;
}

import std.core.testing;

test "replace_range：变长、变短、一样长、在末尾" {
    var xs = List(u8).init(testing.allocator());
    defer xs.deinit();
    xs.append_slice("hello world");
    xs.replace_range(6, 5, "basalt!");
    try #expect(xs.items == "hello basalt!");
    xs.replace_range(0, 6, "");
    try #expect(xs.items == "basalt!");
    xs.replace_range(0, 3, "BAS");
    try #expect(xs.items == "BASalt!");
    xs.replace_range(xs.items.len, 0, "?");
    try #expect(xs.items == "BASalt!?");
}

test "RawList 和 List 一样：插入、拿掉、拷一份、交出" {
    const a = testing.allocator();
    var xs: RawList(u32) = .{};
    defer xs.deinit(a);
    for i in [0..20) { xs.push(a, i as u32); }
    xs.insert(a, 0, 99);
    try #expect(xs.items.len == 21 and xs.items[0] == 99 and xs.remove(0) == 99);
    try #expect(xs.swap_remove(0) == 0 and xs.items[0] == 19);
    var ys = xs.clone(a);
    const owned = ys.to_owned_slice(a);
    defer mem.free(a, owned);
    try #expect(owned.len == 19 and owned[0] == 19 and ys.items.len == 0);
}

test "两种列表互换：同一段内存，不拷；交出去的那个空了" {
    const a = testing.allocator();
    var raw = RawList(u32).from(a, &.{ 1, 2, 3 });
    const at = raw.items.ptr;
    var xs = raw.with_allocator(a);
    defer xs.deinit(); // 交出去以后是空的：没事
    xs.push(4);
    var back = xs.to_raw();
    defer back.deinit(a);
    try #expect(back.items.len == 4 and xs.items.len == 0 and xs.cap == 0);
    try #expect(raw.cap < 4 or back.items.ptr == at);
}

test "resize：变长的那截填给的值，变短截掉" {
    var l = List(u8).from(testing.allocator(), "ab");
    defer l.deinit();
    l.resize(5, '.');
    try #expect(l.items == "ab...");
    l.resize(1, 'x');
    try #expect(l.items == "a");
    var r = RawList(i32){};
    defer r.deinit(testing.allocator());
    r.resize(testing.allocator(), 3, 7);
    try #expect(r.items.eql(&.{ 7, 7, 7 }));
}

test "add_many：末尾多出一段给别人填，填不满的截掉" {
    var xs = List(u8).init(testing.allocator());
    defer xs.deinit();
    xs.append_slice("ab");
    mem.copy(xs.add_many(5), "cdefg");
    xs.truncate(4);
    try #expect(xs.items == "abcd" and xs.add_many(0).len == 0);
    var raw = RawList(u32){};
    defer raw.deinit(testing.allocator());
    for *x, i in raw.add_many(testing.allocator(), 100), [0..) { x.* = i as u32; }
    try #expect(raw.items.len == 100 and raw.items[99] == 99);
}

test "retain：只留要的、先后不变；全要、全不要" {
    const a = testing.allocator();
    var xs = List(u32).init(a);
    defer xs.deinit();
    for i in [0..10) { xs.push(i as u32); }
    xs.retain(|x| => x % 3 != 0);
    try #expect(xs.items.eql(&.{ 1, 2, 4, 5, 7, 8 }));
    xs.retain(|_| => true);
    try #expect(xs.items.len == 6);
    xs.retain(|_| => false);
    try #expect(xs.items.len == 0);
}

test "try_ 版：固定大小的缓冲用完了交出 error.out_of_memory" {
    var bytes: [64]u8 = undefined;
    var buffer = mem.FixedBuffer.init(&bytes);
    var xs = List(u64).init(buffer.allocator());
    defer xs.deinit();
    try xs.try_push(1);
    const big = #zero([32]u64);
    try #expect_error(error.out_of_memory, xs.try_append_slice(&big));
    try #expect(xs.items.len == 1);
}

test "first_ptr、last_ptr 指着列表里的那一个：改得到；空的是 null" {
    var xs = List(u32).init(testing.allocator());
    defer xs.deinit();
    try #expect(xs.first_ptr() == null and xs.last_ptr() == null);
    xs.append_slice(&.{ 1, 2, 3 });
    xs.first_ptr().!.* = 10;
    if (xs.last_ptr()) |x| x.* += 1;
    try #expect(xs.items.eql(&.{ 10, 2, 4 }));
}
