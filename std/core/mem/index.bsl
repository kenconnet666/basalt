//*
内存（docs/std.md 第 5 节）：分配器接口、按类型的分配、按字节的操作。
Allocator 是接口，C 里就是运行时的 bs_Allocator（{ ctx, vt }，syntax.md 第 12.1、17.7 节，编译器认），C 库的 *_bs 入口直接收它。
分配器：通用的 Gpa（gpa.bsl，线程安全、每个线程自己的堆）、Arena（arena.bsl）、FixedBuffer（fixed_buffer.bsl）；按类型的对象池 Pool(T)（pool.bsl）；
系统的（c_allocator）、测试的在运行时里。
*//

pub import .arena.{Arena};
pub import .fixed_buffer.{FixedBuffer};
pub import .pool.{Pool};
pub import .gpa.{Gpa, gpa, gpa_thread_exit, gpa_stats, GpaStats};

pub const Error = error{out_of_memory};

// 分配器：有这三个方法的类型都算（按结构满足），`&x as Allocator` 转成接口值。按字节、给回大小和对齐（调试分配器拿它查对不对）。
// 平常用下面按类型的 alloc / free / create / destroy / dupe / realloc，不直接调这三个。
// 放进 Allocator 的 alloc / free 编译器当分配函数看（llvm.md 第 6 节）：给的内存当没初始化的，release 档没用上的一对 alloc / free
// 可能整个删掉——不能靠分配真的发生（同 C++ 的 new 省略、Rust 的 GlobalAlloc），数分配次数、到第几次故意失败的分配器在 release 档可能数不到
pub const Allocator = interface {
    // size 个字节（size > 0）、按 align 对齐；失败是 null
    fn alloc(self: *Self, size: usize, align: usize) ?[*]u8;
    // 原地改大小（p 是 alloc 给的，old 是它现在的大小）；改不了返回 false，由调用方决定要不要拷
    fn resize(self: *Self, p: [*]u8, old: usize, new: usize, align: usize) bool;
    // 放掉 alloc 给的（大小、对齐同分配时）
    fn free(self: *Self, p: [*]u8, size: usize, align: usize) void;
};

extern fn bs_sys_alloc(size: usize, align: usize) ?[*]u8;
extern fn bs_sys_free(p: [*]u8, size: usize, align: usize) void;

// 系统的分配器：调运行时的 bs_sys_*（原地改不了大小：_aligned_realloc 会挪地方）
const CAllocator = struct {
    pub fn alloc(self: *CAllocator, size: usize, align: usize) ?[*]u8 {
        _ = self;
        return bs_sys_alloc(size, align);
    }
    pub fn resize(self: *CAllocator, p: [*]u8, old: usize, new: usize, align: usize) bool {
        _ = self;
        _ = p;
        _ = align;
        return new <= old;
    }
    pub fn free(self: *CAllocator, p: [*]u8, size: usize, align: usize) void {
        _ = self;
        bs_sys_free(p, size, align);
    }
};

var c_state: CAllocator = .{};

// 系统的分配器（以后换成 mimalloc，线程安全）
pub fn c_allocator() Allocator {
    return &c_state as Allocator;
}

// 0 个字节的分配：不调分配器，给一个按 align 对齐、不能解引用的非空指针（std.md 第 5 节的边界）
fn empty(comptime T: type) [*]T {
    return #ptr_from_int([*]T, #align_of(T));
}

// n 个 T（没初始化）；用完 free
pub fn alloc(a: Allocator, comptime T: type, n: usize) Error![]T {
    const size = #checked_mul(n, #size_of(T)) orelse return error.out_of_memory;
    if (size == 0) return empty(T)[0..n];
    const p = a.alloc(size, #align_of(T)) orelse return error.out_of_memory;
    return (p as [*]T)[0..n];
}

// 放掉 alloc / dupe / realloc 拿到的（整段，长度不能变）
pub fn free(a: Allocator, s: []const $T) void {
    const size = s.len * #size_of(T);
    if (size == 0) return;
    a.free(#const_cast(s.ptr) as [*]u8, size, #align_of(T));
}

// 一个 T（没初始化）；用完 destroy
pub fn create(a: Allocator, comptime T: type) Error!*T {
    if (#size_of(T) == 0) return #ptr_from_int(*T, #align_of(T));
    const p = a.alloc(#size_of(T), #align_of(T)) orelse return error.out_of_memory;
    return p as *T;
}

// 放掉 create 拿到的
pub fn destroy(a: Allocator, p: *const $T) void {
    if (#size_of(T) == 0) return;
    a.free(#const_cast(p) as [*]u8, #size_of(T), #align_of(T));
}

// 拷一份到分配器里
pub fn dupe(a: Allocator, comptime T: type, s: []const T) Error![]T {
    const out = try alloc(a, T, s.len);
    for (s, 0..) |x, i| out[i] = x;
    return out;
}

// 改成 n 个：原地改得了就原地改，不然新分配、拷过去、放掉旧的（新加的那些没初始化）
pub fn realloc(a: Allocator, s: []$T, n: usize) Error![]T {
    if (s.len == 0) return alloc(a, T, n);
    if (n == 0) {
        free(a, s);
        return empty(T)[0..0];
    }
    const size = #checked_mul(n, #size_of(T)) orelse return error.out_of_memory;
    if (a.resize(s.ptr as [*]u8, s.len * #size_of(T), size, #align_of(T))) return s.ptr[0..n];
    const out = try alloc(a, T, n);
    const keep = if (n < s.len) n else s.len;
    for (0..keep) |i| out[i] = s[i];
    free(a, s);
    return out;
}

// 把 src 拷进 dest 的开头（dest 要放得下：debug 档查）
pub fn copy(dest: []u8, src: []const u8) void {
    _ = dest[0..src.len];
    for (src, 0..) |b, i| dest[i] = b;
}

// 一串元素拷到另一串（一样长，debug 档查）：能重叠，只要 dest 在 src 前面（同一个数组里往前挪），从前往后拷（同 Zig 的 copyForwards）
pub fn copy_forwards(dest: []$T, src: []const T) void {
    _ = dest[0..src.len];
    for (src, 0..) |x, i| dest[i] = x;
}

// 同上，dest 在 src 后面（同一个数组里往后挪，比如腾出一格插入）：从后往前拷
pub fn copy_backwards(dest: []$T, src: []const T) void {
    _ = dest[0..src.len];
    var i = src.len;
    while (i > 0) {
        i -= 1;
        dest[i] = src[i];
    }
}

// 两段字节一样
pub fn eql(a: []const u8, b: []const u8) bool {
    return a == b;
}

// 按字节比（字典序）：a 排在 b 前面（查询写法的 orderby 比字符串用它）
pub fn less(a: []const u8, b: []const u8) bool {
    const n = if (a.len < b.len) a.len else b.len;
    for (0..n) |i| {
        if (a[i] != b[i]) return a[i] < b[i];
    }
    return a.len < b.len;
}

// *p 换成 v、返回原来的：从字段里拿走资源（拿走的归调用方放，原处留下 v；直接按值复制字段是 S112），
// 同 Rust 的 mem::replace。`var todo = mem.replace(&self.queue, .{}); defer todo.deinit(a);`
pub fn replace(p: *$T, v: T) T {
    const old = p.*;
    p.* = v;
    return old;
}

// 每个字节都设成 value
pub fn set(dest: []u8, value: u8) void {
    for (0..dest.len) |i| dest[i] = value;
}

// 第一个 c 的下标
pub fn index_of(s: []const u8, c: u8) ?usize {
    for (s, 0..) |b, i| {
        if (b == c) return i;
    }
    return null;
}

// s 以 prefix 开头
pub fn starts_with(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and s[0..prefix.len] == prefix;
}

// s 以 suffix 结尾
pub fn ends_with(s: []const u8, suffix: []const u8) bool {
    return s.len >= suffix.len and s[s.len - suffix.len ..] == suffix;
}

// 第一个 needle 的下标（needle 是空的给 0）：先找第一个字节再比整段
pub fn index_of_slice(s: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > s.len) return null;
    const last = s.len - needle.len;
    var i: usize = 0;
    while (i <= last) {
        i += index_of(s[i .. last + 1], needle[0]) orelse return null;
        if (s[i .. i + needle.len] == needle) return i;
        i += 1;
    }
    return null;
}

// 两头去掉 chars 里有的字节
pub fn trim(s: []const u8, chars: []const u8) []const u8 {
    var b: usize = 0;
    var e = s.len;
    while (b < e and index_of(chars, s[b]) != null) b += 1;
    while (e > b and index_of(chars, s[e - 1]) != null) e -= 1;
    return s[b..e];
}

// 把 n 往上取到 align 的整数倍（align 是 2 的幂）
pub fn align_forward(n: usize, align: usize) usize {
    return (n + align - 1) & ~(align - 1);
}

test "mem：starts_with、ends_with、index_of_slice、trim" {
    try #expect(starts_with("Content-Length", "Content"));
    try #expect(!starts_with("Con", "Content"));
    try #expect(ends_with("a.tar.gz", ".gz") and !ends_with("gz", ".gz"));
    try #expect(index_of_slice("GET / HTTP/1.1\r\n\r\nbody", "\r\n\r\n").? == 14);
    try #expect(index_of_slice("aaab", "ab").? == 2);
    try #expect(index_of_slice("abc", "") .? == 0);
    try #expect(index_of_slice("abc", "abcd") == null and index_of_slice("abc", "x") == null);
    try #expect(trim("  x y \t", " \t") == "x y");
    try #expect(trim(" \t ", " \t") == "");
}
